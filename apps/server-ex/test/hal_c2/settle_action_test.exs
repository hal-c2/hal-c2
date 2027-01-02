defmodule HalC2.SettleActionTest do
  # What a project's settle action does beyond the scenarios of
  # features/files/project-scripts-and-actions.feature: once, only for a thread that is
  # still settled, only in a worktree of its own, and never for good.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias HalC2.Orchestration
  alias HalC2.Orchestration.SettleAction
  alias HalC2.Terminal
  alias HalC2.Test.FakeServer
  alias HalC2.WorkspaceLease

  @moduletag :tmp_dir
  @id "thread-1"

  setup %{tmp_dir: dir} do
    for {key, value} <- [home: Path.join(dir, "home"), local_servers_stop_ms: 200] do
      previous = Application.fetch_env(:hal_c2, key)
      Application.put_env(:hal_c2, key, value)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end)
    end

    shell = System.get_env("SHELL")
    System.put_env("SHELL", "/bin/sh")

    on_exit(fn ->
      if shell, do: System.put_env("SHELL", shell), else: System.delete_env("SHELL")
    end)

    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.WorkspaceLease)
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)

    for name <- [
          HalC2.Codex.Registry,
          HalC2.Claude.Registry,
          HalC2.Acp.Registry,
          HalC2.Vcs.Registry,
          Terminal.Registry
        ],
        do: start_supervised!({Registry, keys: :unique, name: name}, id: name)

    start_supervised!({DynamicSupervisor, name: Terminal.Supervisor, strategy: :one_for_one})
    start_supervised!(Terminal.Hub)

    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    git(repo, ~w(init -q -b main))
    git(repo, ~w(-c user.email=t@t -c user.name=t commit -q --allow-empty -m init))
    worktree = Path.join(dir, "worktree")
    git(repo, ["worktree", "add", "-q", "-b", "work", worktree])
    %{repo: repo, worktree: worktree, ran: Path.join(dir, "ran")}
  end

  defp git(cwd, args), do: {_, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)

  defp project(repo, command, opts \\ [trusted: true]) do
    create = %{"type" => "project.create", "projectId" => "p1", "workspaceRoot" => repo}
    {:ok, _} = HalC2.Projects.mutate(create, opts)

    action = %{
      "id" => "teardown",
      "name" => "Teardown",
      "command" => command,
      "icon" => "play",
      "runOnWorktreeCreate" => false,
      "runOnSettle" => true
    }

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => "p1",
        "scripts" => [action]
      })

    :ok = HalC2.Streams.flush_shell("p1")
    :ok = GenServer.call(HalC2.Shell, :sync)
  end

  defp thread(path, id \\ @id, fields \\ %{}) do
    thread = %{
      "id" => id,
      "projectId" => "p1",
      "title" => id,
      "worktreePath" => path,
      "createdAt" => "2026-01-01T00:00:00.000Z"
    }

    {:ok, _} =
      HalC2.Streams.commit(id, :thread, [{"thread", id, %{"s" => Map.merge(thread, fields)}}])

    row(id)
  end

  defp row(id) do
    :ok = HalC2.Streams.flush_shell(id)
    :ok = GenServer.call(HalC2.Shell, :sync)
    {"thread", row} = HalC2.Shell.row(node(), id)
    row
  end

  defp organize(type, id \\ @id),
    do: {:ok, _} = Orchestration.dispatch(%{"type" => type, "threadId" => id})

  defp settle do
    organize("thread.settle")
    drain()
  end

  # What follows a settle runs under `HalC2.Streams.Tasks`, started as the settle answers.
  defp drain do
    case Task.Supervisor.children(HalC2.Streams.Tasks) do
      [] ->
        :ok

      tasks ->
        for ref <- Enum.map(tasks, &Process.monitor/1),
            do: assert_receive({:DOWN, ^ref, _, _, _}, HalC2.Test.Wait.ms())

        drain()
    end
  end

  defp runs(ran) do
    case File.read(ran) do
      {:ok, text} -> length(String.split(text, "\n", trim: true))
      {:error, :enoent} -> 0
    end
  end

  test "it runs once each time the thread settles, and its output can be read after",
       %{repo: repo, worktree: worktree, ran: ran} do
    project(repo, "echo tidying up; pwd >> '#{ran}'")
    thread(worktree)

    settle()
    assert String.trim(File.read!(ran)) == worktree
    assert [{"settle-" <> _ = first, output}] = Terminal.saved_scrollback(@id)
    assert output =~ "tidying up"
    # Its terminal is closed, so it does not keep the worktree from storage cleanup.
    assert Registry.count(Terminal.Registry) == 0

    # Settled already, whoever says so again.
    settle()
    :ok = Orchestration.thread_settled(@id)
    drain()
    assert runs(ran) == 1

    organize("thread.unsettle")
    settle()
    assert runs(ran) == 2
    assert [{second, _}] = Terminal.saved_scrollback(@id)
    assert second != first
  end

  test "a settle that is said twice at once runs it once",
       %{repo: repo, worktree: worktree, ran: ran} do
    project(repo, "echo ran >> '#{ran}'")
    thread(worktree, @id, %{"settledAt" => "2026-01-02T00:00:00.000Z"})
    for _ <- 1..4, do: SettleAction.run(@id, "2026-01-02T00:00:00.000Z", fn -> true end)
    drain()
    assert runs(ran) == 1
  end

  test "a thread settled again before its action started runs it once, for the last settle",
       %{repo: repo, worktree: worktree, ran: ran} do
    project(repo, "echo ran >> '#{ran}'")
    thread(worktree)

    WorkspaceLease.with_lease({:settle_action, @id}, fn ->
      organize("thread.settle")
      organize("thread.unsettle")
      organize("thread.settle")
    end)

    drain()
    assert runs(ran) == 1
  end

  test "it does not run in a worktree another thread took while it waited to start",
       %{repo: repo, worktree: worktree, ran: ran} do
    project(repo, "echo ran >> '#{ran}'")
    thread(worktree)

    # Its terminal waits for the folder, and then asks whether it is still the thread's own.
    WorkspaceLease.with_lease(worktree, fn ->
      :erlang.trace(Process.whereis(WorkspaceLease), true, [:receive])
      organize("thread.settle")

      assert_receive {:trace, _, :receive, {:"$gen_call", _, {:acquire, folder}}}
                     when is_binary(folder),
                     HalC2.Test.Wait.ms()

      thread(worktree, "other")
    end)

    drain()
    assert runs(ran) == 0
    assert Terminal.saved_scrollback(@id) == []
  end

  test "it does not run while what says that it ran cannot be saved",
       %{repo: repo, worktree: worktree, ran: ran} do
    project(repo, "echo ran >> '#{ran}'")
    thread(worktree)
    # Where the scrollback goes, there is a file.
    File.mkdir_p!(HalC2.Paths.state_dir())
    File.write!(Path.join(HalC2.Paths.state_dir(), "terminals"), "")

    assert capture_log(&settle/0) =~ "that it ran could not be saved"
    assert runs(ran) == 0
  end

  test "the next settle ends an action that still runs, unless the user took its terminal",
       %{repo: repo, worktree: worktree, ran: ran, tmp_dir: dir} do
    up = Path.join(dir, "up")
    {_, 0} = System.cmd("mkfifo", [up])
    project(repo, "echo ran >> '#{ran}'; echo > '#{up}'; read _")
    thread(worktree)

    # The terminal of the action a settle starts, once its script runs.
    settled = fn ->
      before = Terminal.running(@id)
      organize("thread.settle")
      {_, 0} = System.cmd("cat", [up])
      [id] = Terminal.running(@id) -- before
      organize("thread.unsettle")
      id
    end

    capture_log(fn ->
      first = settled.()
      second = settled.()
      assert Terminal.running(@id) == [second]
      refute second == first

      # The shell it is restarted with is the user's.
      taken = %{"threadId" => @id, "terminalId" => second, "cwd" => worktree}
      {:ok, _} = Terminal.restart(taken)
      drain()
      assert Terminal.running(@id) == [second]

      third = settled.()
      assert Enum.sort(Terminal.running(@id)) == Enum.sort([second, third])
      Terminal.close(%{"threadId" => @id})
      drain()
    end)

    assert runs(ran) == 3
  end

  test "a thread unsettled before its terminal started runs nothing",
       %{repo: repo, worktree: worktree, ran: ran} do
    project(repo, "echo ran >> '#{ran}'")
    thread(worktree)

    # The action waits for this lease, on its way to its terminal.
    WorkspaceLease.with_lease({:settle_action, @id}, fn ->
      organize("thread.settle")
      organize("thread.unsettle")
    end)

    drain()
    assert runs(ran) == 0
    assert Terminal.saved_scrollback(@id) == []
  end

  test "a worktree that is gone is not made again for it",
       %{repo: repo, worktree: worktree, ran: ran} do
    project(repo, "echo ran >> '#{ran}'")
    thread(worktree)
    git(repo, ["worktree", "remove", worktree])
    settle()
    assert runs(ran) == 0
    refute File.exists?(worktree)
  end

  test "it runs in a worktree of the thread's own only", %{repo: repo, worktree: worktree} do
    project(repo, "true")
    settled = %{"settledAt" => "2026-01-02T00:00:00.000Z"}
    child = &%{"lineage" => %{"parentThreadId" => &1, "relationshipToParent" => "subagent"}}

    assert {:run, %{"name" => "Teardown"}, ^repo} = SettleAction.script(thread(worktree))
    assert SettleAction.script(thread(repo, "main", settled)) == :none
    assert SettleAction.script(thread(nil, "none", settled)) == :none

    # A subagent leaves the worktree it was lent to the thread that started it.
    subagent = thread(worktree, "sub", Map.merge(child.(@id), settled))
    assert SettleAction.script(subagent) == :none
    thread(worktree, "sub", %{"settledAt" => nil})
    assert {:run, _, _} = SettleAction.script(row(@id))

    # So does a side chat, which goes on beside the settled thread.
    aside = %{"lineage" => %{"parentThreadId" => @id, "sideChat" => true}}
    assert SettleAction.script(thread(worktree, "aside", Map.merge(aside, settled))) == :none
    thread(worktree, "aside", %{"settledAt" => nil})
    assert {:run, _, _} = SettleAction.script(row(@id))

    # Another thread at work in it keeps it as it is, until that one is done too, by
    # whatever path it has the folder.
    link = Path.join(Path.dirname(worktree), "link")
    File.ln_s!(worktree, link)
    thread(link, "linked")
    assert SettleAction.script(row(@id)) == :none
    organize("thread.archive", "linked")
    row("linked")

    other = thread(worktree, "other")
    assert SettleAction.script(row(@id)) == :none
    assert SettleAction.script(other) == :none
    organize("thread.archive", "other")
    row("other")
    assert {:run, _, _} = SettleAction.script(row(@id))
  end

  test "an untrusted project's action does not run, and the log says why",
       %{repo: repo, worktree: worktree, ran: ran} do
    project(repo, "echo ran >> '#{ran}'", trusted: false)
    assert {:skip, reason} = SettleAction.script(thread(worktree))

    assert reason ==
             "the project is not trusted, so its settle action was not run; trust it under Settings › Project to allow repository commands"

    settle()
    assert runs(ran) == 0
  end

  test "an action only the checkout's hal-c2.json has waits for its import",
       %{repo: repo, worktree: worktree} do
    {:ok, _} =
      HalC2.Projects.mutate(
        %{"type" => "project.create", "projectId" => "p1", "workspaceRoot" => repo},
        trusted: true
      )

    File.write!(
      Path.join(worktree, "hal-c2.json"),
      ~s({"scripts": [{"name": "Teardown", "command": "true", "runOnSettle": true}]})
    )

    :ok = HalC2.Streams.flush_shell("p1")
    :ok = GenServer.call(HalC2.Shell, :sync)

    assert {:skip, "the checkout's settle action was not run; import" <> _} =
             SettleAction.script(thread(worktree))
  end

  test "an action that hangs is ended with what it started, and lets the worktree go",
       %{repo: repo, worktree: worktree} do
    server = FakeServer.open()
    project(repo, "nohup #{FakeServer.command(server)} >/dev/null 2>&1 & read _")
    thread(worktree)
    Application.put_env(:hal_c2, :settle_action_timeout, 3_000)
    on_exit(fn -> Application.delete_env(:hal_c2, :settle_action_timeout) end)

    log =
      capture_log(fn ->
        organize("thread.settle")
        assert [%{"event" => "term"}] = FakeServer.said(FakeServer.await(server))
        drain()
      end)

    assert log =~ ~s(its action "Teardown" failed: it was stopped after 3 seconds)
    assert Registry.count(Terminal.Registry) == 0
  end

  test "a failed action is in the log with its exit code", %{repo: repo, worktree: worktree} do
    project(repo, "exit 3")
    thread(worktree)
    assert capture_log(&settle/0) =~ ~s(its action "Teardown" failed: it exited with 3)
  end
end
