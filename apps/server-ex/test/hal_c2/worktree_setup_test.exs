defmodule HalC2.WorktreeSetupTest do
  import HalC2.Test.Shell, only: [sh: 1]
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}

  @moduletag :tmp_dir
  @fake_codex Path.expand("../support/fake_codex.py", __DIR__)

  setup %{tmp_dir: dir} do
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    git = &System.cmd("git", &1, cd: repo, stderr_to_stdout: true)
    {_, 0} = git.(~w(init -q -b main))
    {_, 0} = git.(~w(-c user.email=t@t -c user.name=t commit -q --allow-empty -m init))

    Application.put_env(:hal_c2, :home, Path.join(dir, "home"))
    Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])
    on_exit(fn -> Application.delete_env(:hal_c2, :codex_command) end)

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

    :ok = HalC2.Shell.subscribe(self())
    %{repo: repo}
  end

  defp project(repo, scripts, trusted \\ true) do
    {:ok, _} =
      HalC2.Projects.mutate(
        %{
          "type" => "project.create",
          "projectId" => "p1",
          "workspaceRoot" => repo
        },
        trusted: trusted
      )

    assert_receive {:hal_c2_shell, {:rows, _, [{"p1", _}]}}, HalC2.Test.Wait.ms()

    if scripts != [] do
      {:ok, _} =
        HalC2.Projects.mutate(%{
          "type" => "project.update",
          "projectId" => "p1",
          "scripts" => scripts
        })

      assert_receive {:hal_c2_shell, {:rows, _, [{"p1", {"project", %{"scripts" => [_ | _]}}}]}},
                     1_000
    end
  end

  defp launch(text, strategy \\ %{}) do
    thread_id = "thread-#{System.unique_integer([:positive])}"
    :ok = HalC2.WorktreeSetup.subscribe(thread_id, self()) |> then(fn _ -> :ok end)
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)

    {:ok, %{"threadId" => ^thread_id}} =
      Orchestration.launch_thread(launch_input(thread_id, text, strategy))

    thread_id
  end

  defp launch_input(thread_id, text, strategy) do
    %{
      "commandId" => "c",
      "threadId" => thread_id,
      "projectId" => "p1",
      "title" => "Work",
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "runtimeMode" => "full-access",
      "interactionMode" => "default",
      "workspaceStrategy" => Map.merge(%{"type" => "worktree", "baseRef" => "main"}, strategy),
      "initialMessage" => %{"messageId" => "m1", "text" => text, "attachments" => []}
    }
  end

  defp await_phase(thread_id, phase) do
    receive do
      {:hal_c2_worktree_setup, ^thread_id, %{"phase" => ^phase} = snapshot} -> snapshot
      {:hal_c2_worktree_setup, ^thread_id, _} -> await_phase(thread_id, phase)
    after
      15_000 -> flunk("setup never reached #{phase}")
    end
  end

  defp current(thread_id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id))

  test "a thread in a new worktree runs its first turn there", %{repo: repo} do
    project(repo, [])
    thread_id = launch("list the files")
    snapshot = await_phase(thread_id, "done")

    assert %{"worktreePath" => path, "branch" => "hal-c2/" <> _} = snapshot
    assert File.dir?(path)

    assert Enum.map(snapshot["stages"], &{&1["id"], &1["status"]}) ==
             [
               {"fetch", "skipped"},
               {"checkout", "done"},
               {"setup-script", "skipped"},
               {"agent", "done"}
             ]

    state = await_completed(thread_id)
    assert %{"worktreePath" => ^path} = StreamState.get(state, "thread")[thread_id]
    assert [%{"status" => "completed"}] = StreamState.list(state, "run")
    assert [%{"cwd" => ^path}] = StreamState.list(state, "checkpoint-scope")
  end

  # Exile stops its process with `:kill_timeout` when git is gone but its exit status
  # never arrives; the fetch is tried again rather than starting from the old ref.
  test "a fetch whose git never reports its exit is tried again", %{repo: repo, tmp_dir: dir} do
    %{newer: newer, fetched: fetched, git: git} = hanging_fetches(repo, dir, 1)

    project(repo, [])
    thread_id = launch("list the files", %{"startFromOrigin" => true})
    stop_hanging_fetch(dir)

    %{"worktreePath" => path} = await_phase(thread_id, "done")
    assert File.read!(fetched) == "fetch\nfetch\n"
    assert {^newer, 0} = git.(~w(rev-parse HEAD), path)
  end

  test "fetches origin when startFromOrigin is set on a remote-tracking baseRef (hal-c2#2168)",
       %{repo: repo, tmp_dir: dir} do
    upstream = Path.join(dir, "upstream")
    git = &System.cmd("git", &1, cd: &2, stderr_to_stdout: true)
    commit = ~w(-c user.email=t@t -c user.name=t commit -q --allow-empty -m)

    {_, 0} = git.(["clone", "-q", repo, upstream], dir)
    {_, 0} = git.(~w(remote add origin) ++ [upstream], repo)
    {_, 0} = git.(~w(fetch -q origin), repo)
    {_, 0} = git.(commit ++ ["newer upstream"], upstream)
    {newer, 0} = git.(~w(rev-parse HEAD), upstream)

    project(repo, [])

    thread_id =
      launch("list the files", %{"baseRef" => "origin/main", "startFromOrigin" => true})

    snapshot = await_phase(thread_id, "done")
    assert {"fetch", "done"} in Enum.map(snapshot["stages"], &{&1["id"], &1["status"]})
    assert {^newer, 0} = git.(~w(rev-parse HEAD), snapshot["worktreePath"])
  end

  # git would read either as its own option: `git fetch origin --upload-pack=...` runs
  # a command for a local remote.
  # Upstream #34279, #29328.
  test "a launch git could make no worktree for is refused before its thread is made",
       %{repo: repo, tmp_dir: dir} do
    {_, 0} = System.cmd("git", ~w(branch werkstatt), cd: repo)
    {_, 0} = System.cmd("git", ~w(branch foo/bar), cd: repo)
    notes = Path.join(dir, "notes")
    File.mkdir_p!(notes)

    check = fn root, branch ->
      HalC2.WorktreeSetup.check_launch(
        %{"title" => "shop", "workspaceRoot" => root},
        %{"type" => "worktree", "branch" => branch}
      )
    end

    assert {:error, message} = check.(notes, nil)
    assert message =~ "is not a git repository"
    assert {:error, message} = check.(repo, "werkstatt/baseline")
    assert message =~ ~s(beside its branch "werkstatt")
    assert {:error, message} = check.(repo, "foo")
    assert message =~ ~s(beside its branch "foo/bar")

    for free <- [nil, "", "werkstatt-2", "foo/baz"], do: assert(check.(repo, free) == :ok)

    # A folder that is gone is left to the setup, which says so.
    assert check.(Path.join(dir, "gone"), nil) == :ok

    assert HalC2.WorktreeSetup.check_launch(%{"workspaceRoot" => notes}, %{"type" => "root"}) ==
             :ok
  end

  test "a base or branch named like an option fails the setup before git sees it",
       %{repo: repo, tmp_dir: dir} do
    upstream = Path.join(dir, "upstream")
    {_, 0} = System.cmd("git", ["clone", "-q", repo, upstream], cd: dir)
    {_, 0} = System.cmd("git", ~w(remote add origin) ++ [upstream], cd: repo)
    pwned = Path.join(dir, "pwned")
    project(repo, [])

    for strategy <- [
          %{"baseRef" => "--upload-pack=touch #{pwned}", "startFromOrigin" => true},
          %{"branch" => "--orphan=x"}
        ] do
      thread_id = launch("list the files", strategy)

      assert %{"error" => error, "worktreePath" => nil} = await_phase(thread_id, "failed")
      assert error =~ "is not a valid branch name"
    end

    refute File.exists?(pwned)
    refute File.exists?(Path.join(repo, ".git/FETCH_HEAD"))
  end

  test "a fetch whose git twice never reports its exit fails the setup",
       %{repo: repo, tmp_dir: dir} do
    %{fetched: fetched} = hanging_fetches(repo, dir, 2)

    project(repo, [])
    thread_id = launch("list the files", %{"startFromOrigin" => true})
    stop_hanging_fetch(dir)
    stop_hanging_fetch(dir)

    assert %{"error" => "Could not fetch \"main\" from \"origin\"" <> _} =
             await_phase(thread_id, "failed")

    assert File.read!(fetched) == "fetch\nfetch\n"
  end

  # A repository whose origin has a commit it has not fetched, and a git whose first
  # `hangs` fetches hang until `stop_hanging_fetch/1` stops their Exile process.
  defp hanging_fetches(repo, dir, hangs) do
    upstream = Path.join(dir, "upstream")
    git = &System.cmd("git", &1, cd: &2, stderr_to_stdout: true)
    commit = ~w(-c user.email=t@t -c user.name=t commit -q --allow-empty -m)
    {_, 0} = git.(["clone", "-q", repo, upstream], dir)
    {_, 0} = git.(~w(remote add origin) ++ [upstream], repo)
    {_, 0} = git.(~w(fetch -q origin), repo)
    {_, 0} = git.(commit ++ ["newer"], upstream)
    {newer, 0} = git.(~w(rev-parse HEAD), upstream)

    [started, fetched] = for name <- ~w(started fetched), do: Path.join(dir, name)
    {_, 0} = System.cmd("mkfifo", [started])
    stub = Path.join(dir, "git-hangs")

    File.write!(stub, """
    #!/bin/sh
    case "$*" in *" fetch "*)
      echo fetch >> #{sh(fetched)}
      if [ "$(wc -l < #{sh(fetched)})" -le #{hangs} ]; then echo > #{sh(started)}; exec sleep 60; fi;;
    esac
    exec git "$@"
    """)

    File.chmod!(stub, 0o755)
    Application.put_env(:hal_c2, :git_command, stub)
    on_exit(fn -> Application.delete_env(:hal_c2, :git_command) end)
    %{newer: newer, fetched: fetched, git: &git.(&1, &2)}
  end

  # What `:kill_timeout` does to the fetch: its Exile process stops.
  defp stop_hanging_fetch(dir) do
    HalC2.Test.Fifo.read!(Path.join(dir, "started"))

    for pid <- Process.list(),
        match?({:dictionary, %{"$initial_call": {Exile.Process, _, _}}}, dictionary(pid)),
        "fetch" in Enum.map(:sys.get_state(pid).args.cmd_with_args, &to_string/1),
        do: Process.exit(pid, :kill)
  end

  defp dictionary(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} -> {:dictionary, Map.new(dictionary)}
      nil -> nil
    end
  end

  test "a launch retried after a reconnect while its worktree is prepared sends one message",
       %{repo: repo} do
    project(repo, [])
    thread_id = launch("list the files")

    # The client lost the answer and sends the same launch again, before the worktree
    # is ready.
    assert {:ok, %{"threadId" => ^thread_id, "resumed" => true}} =
             Orchestration.launch_thread(launch_input(thread_id, "list the files", %{}))

    await_phase(thread_id, "done")
    state = await_completed(thread_id)
    assert [%{"status" => "completed"}] = StreamState.list(state, "run")

    assert [%{"id" => "m1"}] =
             state |> StreamState.list("message") |> Enum.filter(&(&1["role"] == "user"))
  end

  test "a launch while the setup server is down fails its run rather than leave it waiting",
       %{repo: repo} do
    project(repo, [])
    thread_id = "thread-down"
    :ok = stop_supervised(HalC2.WorktreeSetup)

    # The thread is recorded by then, so the launch is answered with it.
    assert {:ok, %{"threadId" => ^thread_id}} =
             Orchestration.launch_thread(launch_input(thread_id, "list the files", %{}))

    assert_setup_lost(thread_id)
  end

  test "a crash of the setup server fails the runs it was preparing",
       %{repo: repo, tmp_dir: dir} do
    hanging_fetches(repo, dir, 1)
    project(repo, [])
    thread_id = launch("list the files", %{"startFromOrigin" => true})
    HalC2.Test.Fifo.read!(Path.join(dir, "started"))
    assert [%{"status" => "preparing"}] = StreamState.list(current(thread_id), "run")

    ExUnit.CaptureLog.capture_log(fn ->
      assert catch_exit(GenServer.call(HalC2.WorktreeSetup, :no_such_call))
    end)

    assert_setup_lost(thread_id)
  end

  defp assert_setup_lost(thread_id) do
    state = current(thread_id)
    assert [%{"id" => run_id, "status" => "failed"}] = StreamState.list(state, "run")
    items = StreamState.get(state, "turn-item")

    assert %{"status" => "failed"} = items["turn-item:workspace-preparation:#{run_id}"]

    assert %{"failure" => %{"message" => "The worktree setup stopped" <> _}} =
             items["turn-item:workspace-preparation-failure:#{run_id}"]
  end

  test "a branch named hal-c2 does not stop a new worktree", %{repo: repo} do
    {_, 0} = System.cmd("git", ~w(branch hal-c2), cd: repo)
    project(repo, [])

    snapshot = launch("list the files") |> await_phase("done")
    assert snapshot["branch"] =~ ~r/^hal-c2-[0-9a-f]{8}$/
    assert HalC2.WorktreeSetup.temporary?(snapshot["branch"])

    # A client that names the temporary branch itself gets a free one instead.
    snapshot = launch("list the files", %{"branch" => "hal-c2/42a5d641"}) |> await_phase("done")
    assert snapshot["branch"] =~ ~r/^hal-c2-[0-9a-f]{8}$/
  end

  test "a client's temporary branch is kept when git can create it", %{repo: repo} do
    project(repo, [])
    snapshot = launch("list the files", %{"branch" => "hal-c2/42a5d641"}) |> await_phase("done")
    assert snapshot["branch"] == "hal-c2/42a5d641"
  end

  test "which branches sit on another's path" do
    assert HalC2.Git.branch_path_taken_by?(["hal-c2"], "hal-c2/42a5d641")
    assert HalC2.Git.branch_path_taken_by?(["hal-c2/pr-1/x"], "hal-c2")
    refute HalC2.Git.branch_path_taken_by?(["hal-c2"], "hal-c2")
    refute HalC2.Git.branch_path_taken_by?(["hal-c2-old", "hal-c2x/y"], "hal-c2/42a5d641")
    refute HalC2.Git.branch_path_taken_by?(["hal-c2/other"], "hal-c2/42a5d641")
  end

  # A thread's watchers went with their last pid, and kept the thread for no one.
  test "a thread's last watcher exiting leaves nothing kept for the thread" do
    server = Process.whereis(HalC2.WorktreeSetup)
    watcher = spawn(fn -> receive(do: (:never -> :ok)) end)
    HalC2.WorktreeSetup.subscribe("thread-gone", watcher, make_ref())

    # The trace of the server taking the `:DOWN` orders the read after it.
    :erlang.trace(server, true, [:receive])
    Process.exit(watcher, :kill)
    assert_receive {:trace, ^server, :receive, {:DOWN, _, :process, ^watcher, _}}, 5_000
    :erlang.trace(server, false, [:receive])

    refute Map.has_key?(:sys.get_state(server).watchers, "thread-gone")
  end

  test "a blocking setup script runs in the worktree before the agent", %{repo: repo} do
    project(repo, [
      %{
        "id" => "setup",
        "name" => "Setup",
        "command" => ~s(echo "$HAL_C2_PROJECT_ROOT $HAL_C2_WORKTREE_PATH" > setup.txt),
        "icon" => "configure",
        "runOnWorktreeCreate" => true,
        "async" => false
      }
    ])

    thread_id = launch("list the files")
    snapshot = await_phase(thread_id, "done")

    assert %{"status" => "done", "detail" => "exited with 0"} =
             Enum.find(snapshot["stages"], &(&1["id"] == "setup-script"))

    path = snapshot["worktreePath"]
    assert File.read!(Path.join(path, "setup.txt")) == "#{repo} #{path}\n"
  end

  test "an untrusted project defers even a saved setup script", %{repo: repo} do
    project(
      repo,
      [
        %{
          "id" => "setup",
          "name" => "Setup",
          "command" => "echo ran > setup.txt",
          "icon" => "configure",
          "runOnWorktreeCreate" => true,
          "async" => false
        }
      ],
      false
    )

    snapshot = launch("list the files") |> await_phase("done")

    assert %{"status" => "skipped", "detail" => detail} =
             Enum.find(snapshot["stages"], &(&1["id"] == "setup-script"))

    assert detail =~ "project is not trusted"
    refute File.exists?(Path.join(snapshot["worktreePath"], "setup.txt"))
  end

  # Regression (#1922 merge queue, WorktreeSetupScriptPropTest): a trusted record with
  # an id was skipped. Its id is looked up first: a record not stored yet goes by its
  # own flag, and only a store that cannot be read defers it.
  test "a trusted record's saved setup script runs unless its store cannot be read",
       %{repo: repo} do
    script = %{"command" => "echo a", "name" => "a", "runOnWorktreeCreate" => true}
    record = %{"id" => "not-stored", "scripts" => [script], "trusted" => true}

    assert HalC2.WorktreeSetup.setup_script(record, repo, repo) == {:run, script}

    stop_supervised!(HalC2.Store)
    assert {:skip, detail} = HalC2.WorktreeSetup.setup_script(record, repo, repo)
    assert detail =~ "project is not trusted"
  end

  # The repository's own hal-c2.json lists a PowerShell variant after the POSIX one.
  @project_file JSON.encode!(%{
                  "scripts" => [
                    %{"name" => "Dev", "command" => "echo dev"},
                    %{
                      "name" => " Setup Worktree ",
                      "command" => "echo file > setup.txt",
                      "runOnWorktreeCreate" => true,
                      "async" => false
                    },
                    %{
                      "name" => "Setup Worktree (Windows)",
                      "command" => "New-Item -ItemType File -Path setup.txt",
                      "runOnWorktreeCreate" => true
                    }
                  ]
                })

  test "a cloned repository's setup script waits until imported", %{repo: repo} do
    commit(repo, "hal-c2.json", @project_file)
    project(repo, [])

    snapshot = launch("list the files") |> await_phase("done")

    assert_untrusted(snapshot)
    assert snapshot["setupScript"] == nil
  end

  test "a saved setup script wins over hal-c2.json", %{repo: repo} do
    commit(repo, "hal-c2.json", @project_file)

    project(repo, [
      %{
        "id" => "setup",
        "name" => "Setup",
        "command" => "echo saved > setup.txt",
        "icon" => "configure",
        "runOnWorktreeCreate" => true,
        "async" => false
      }
    ])

    snapshot = launch("list the files") |> await_phase("done")
    assert File.read!(Path.join(snapshot["worktreePath"], "setup.txt")) == "saved\n"
  end

  test "hal-c2.json is read from the new worktree, not the project folder", %{repo: repo} do
    File.write!(Path.join(repo, "hal-c2.json"), @project_file)
    project(repo, [])

    snapshot = launch("list the files") |> await_phase("done")
    assert %{"status" => "skipped"} = Enum.find(snapshot["stages"], &(&1["id"] == "setup-script"))
  end

  test "a malformed hal-c2.json runs no setup script", %{repo: repo} do
    commit(
      repo,
      "hal-c2.json",
      ~s({"scripts": [{"name": "Setup", "command": "echo file > setup.txt", "runOnWorktreeCreate": true})
    )

    project(repo, [])

    snapshot = launch("list the files") |> await_phase("done")
    assert %{"status" => "skipped"} = Enum.find(snapshot["stages"], &(&1["id"] == "setup-script"))
    refute File.exists?(Path.join(snapshot["worktreePath"], "setup.txt"))

    assert [%{"status" => "completed"}] =
             await_completed(snapshot["threadId"]) |> StreamState.list("run")
  end

  test "a branch's changed setup script is not run", %{repo: repo} do
    commit(repo, "hal-c2.json", @project_file)

    changed =
      String.replace(@project_file, "echo file > setup.txt", "echo branch > setup.txt")

    commit_on(repo, "contrib", "hal-c2.json", changed)
    project(repo, [])

    snapshot = launch("list the files", %{"baseRef" => "contrib"}) |> await_phase("done")
    assert_untrusted(snapshot)
  end

  test "a setup script only a branch's hal-c2.json has is not run", %{repo: repo} do
    commit_on(repo, "contrib", "hal-c2.json", @project_file)
    project(repo, [])

    snapshot = launch("list the files", %{"baseRef" => "contrib"}) |> await_phase("done")
    assert_untrusted(snapshot)
  end

  defp assert_untrusted(snapshot) do
    assert %{
             "status" => "skipped",
             "detail" =>
               "the checkout's setup script was not run; import or save the setup action under Settings › Project › Actions first"
           } = Enum.find(snapshot["stages"], &(&1["id"] == "setup-script"))

    refute File.exists?(Path.join(snapshot["worktreePath"], "setup.txt"))

    assert [%{"status" => "completed"}] =
             await_completed(snapshot["threadId"]) |> StreamState.list("run")
  end

  test "which setup script a new worktree runs", %{tmp_dir: dir} do
    [root, worktree] = for name <- ~w(root checkout), do: Path.join(dir, name)
    File.mkdir_p!(root)
    File.mkdir_p!(worktree)
    setup = &HalC2.WorktreeSetup.setup_script(%{"id" => "p1", "scripts" => &1}, root, worktree)
    marked = &%{"name" => &1, "command" => "echo #{&1}", "runOnWorktreeCreate" => true}
    both = &for(dir <- [root, worktree], do: File.write!(Path.join(dir, &1), &2))

    assert setup.([]) == :none

    # The legacy t3.json, with comments and a trailing comma as the clients allow.
    both.("t3.json", """
    // shared with the team
    {"scripts": [{"name": "Old", "command": "echo old", "runOnWorktreeCreate": true},]}
    """)

    assert {:skip, _} = setup.([])

    both.("hal-c2.json", @project_file)
    assert {:skip, _} = setup.([])

    # Saved actions without a setup script leave the file's script waiting for import.
    assert {:skip, _} = setup.([%{"name" => "Dev", "command" => "echo dev"}])
    assert {:run, %{"name" => "Saved"}} = setup.([marked.("Saved")])

    # The same file in the main checkout is not the user's approval.
    assert {:skip, "the checkout's" <> _} = setup.([])

    File.rm!(Path.join(root, "hal-c2.json"))
    File.rm!(Path.join(root, "t3.json"))
    assert {:skip, _} = setup.([])
    assert {:run, %{"name" => "Saved"}} = setup.([marked.("Saved")])
    File.rm!(Path.join(worktree, "hal-c2.json"))
    File.rm!(Path.join(worktree, "t3.json"))

    # A project's own list in settings, then the environment's defaults, count as saved.
    {_, version} = HalC2.Settings.get()

    {:ok, version} =
      HalC2.Settings.put(%{"defaultProjectScripts" => [marked.("Default")]}, version)

    assert {:run, %{"name" => "Default"}} = setup.([])
    assert {:run, %{"name" => "Saved"}} = setup.([marked.("Saved")])

    # Until the legacy fields are folded, the old map comes before the row's scripts;
    # null there meant the defaults.
    {:ok, version} =
      HalC2.Settings.put(
        %{
          "defaultProjectScripts" => [marked.("Default")],
          "projectScriptOverrides" => %{"p1" => [marked.("Legacy")]}
        },
        version
      )

    assert {:run, %{"name" => "Legacy"}} = setup.([marked.("Saved")])

    {:ok, version} =
      HalC2.Settings.put(
        %{
          "defaultProjectScripts" => [marked.("Default")],
          "projectScriptOverrides" => %{"p1" => nil}
        },
        version
      )

    assert {:run, %{"name" => "Default"}} = setup.([marked.("Saved")])

    {:ok, version} =
      HalC2.Settings.put(
        %{
          "defaultProjectScripts" => [marked.("Default")],
          "projectScriptOverrides" => %{"p1" => [marked.("Legacy")]},
          "projectSettingsFolded" => true
        },
        version
      )

    assert {:run, %{"name" => "Default"}} = setup.([marked.("Saved")])

    {:ok, _} =
      HalC2.Settings.put(
        %{
          "defaultProjectScripts" => [marked.("Default")],
          "projectScriptOverrides" => %{"p1" => [marked.("Legacy")]},
          "projectSettingsOverrides" => %{"p1" => %{"defaultProjectScripts" => [marked.("Own")]}}
        },
        version
      )

    assert {:run, %{"name" => "Own"}} = setup.([marked.("Saved")])

    # A file that does not match the format declares nothing, scripts included.
    for bad <- [
          ~s({"scripts": [{"name": "Setup", "command": "  ", "runOnWorktreeCreate": true}]}),
          ~s({"iconPath": 3, "scripts": [{"name": "Setup", "command": "x", "runOnWorktreeCreate": true}]}),
          ~s({"scripts": [{"name": "Setup", "command": "x", "icon": "rocket", "runOnWorktreeCreate": true}]}),
          ~s({"scripts": [{"name": "Setup", "command": "x", "runOnWorktreeCreate": "yes"}]}),
          ~s([])
        ] do
      assert HalC2.ProjectFile.parse(bad) == :error
    end
  end

  test "cancelling setup removes the worktree and cancels the run", %{repo: repo} do
    project(repo, [
      %{
        "id" => "slow",
        "name" => "Slow",
        "command" => "sleep 30",
        "icon" => "configure",
        "runOnWorktreeCreate" => true,
        "async" => false
      }
    ])

    thread_id = launch("list the files")
    %{"worktreePath" => path} = await_running_script(thread_id)

    assert {:ok, %{"cancelled" => true}} = HalC2.WorktreeSetup.cancel(%{"threadId" => thread_id})
    await_phase(thread_id, "cancelled")
    refute File.exists?(path)

    state = current(thread_id)
    assert [%{"status" => "cancelled"}] = StreamState.list(state, "run")
    assert %{"worktreePath" => nil} = StreamState.get(state, "thread")[thread_id]
  end

  test "a setup script whose terminal the user restarts has ended", %{repo: repo} do
    blocking_setup(repo, "sleep 30")
    thread_id = launch("list the files")
    %{"worktreePath" => path, "setupScript" => script} = await_running_script(thread_id)

    {:ok, _} =
      HalC2.Terminal.restart(%{
        "threadId" => thread_id,
        "terminalId" => script["terminalId"],
        "cwd" => path,
        "cols" => 80,
        "rows" => 24
      })

    assert %{"stages" => stages} = await_phase(thread_id, "failed")
    assert %{"status" => "failed"} = Enum.find(stages, &(&1["id"] == "setup-script"))
    {:ok, nil} = HalC2.Terminal.close(%{"threadId" => thread_id, "deleteHistory" => true})
  end

  # hal-c2/hal-c2#2796: the folder was free when the setup claimed it, and another process
  # registered a worktree there before the setup's own add.
  test "a cancel leaves a worktree another process registered in the claimed folder", %{
    repo: repo,
    tmp_dir: dir
  } do
    path = Path.join(dir, "worktrees/claimed")
    lock = HalC2.Vcs.worktree_lock()

    claim = HalC2.WorktreeSetup.claim(repo, path, "setup-branch", commit_of(repo, "main"), lock)
    setup = Map.merge(%{snapshot: %{}, renaming: nil, root: repo}, claim)

    {_, 0} = System.cmd("git", ["worktree", "add", "-b", "theirs", path, "main"], cd: repo)
    File.write!(Path.join(path, "theirs.txt"), "kept")
    assert {:error, _} = HalC2.Vcs.create_worktree(add_input(repo, path), lock: lock)

    assert HalC2.WorktreeSetup.discard(setup) == []
    assert File.read!(Path.join(path, "theirs.txt")) == "kept"
    assert HalC2.Vcs.branch?(repo, "theirs")
    refute HalC2.Vcs.branch?(repo, "setup-branch")
  end

  test "a cancel takes away the worktree and new branch the setup's add made", %{
    repo: repo,
    tmp_dir: dir
  } do
    path = Path.join(dir, "worktrees/claimed")
    lock = HalC2.Vcs.worktree_lock()

    claim = HalC2.WorktreeSetup.claim(repo, path, "setup-branch", commit_of(repo, "main"), lock)
    setup = Map.merge(%{snapshot: %{}, renaming: nil, root: repo}, claim)
    assert {:ok, _} = HalC2.Vcs.create_worktree(add_input(repo, path), lock: lock)

    assert HalC2.WorktreeSetup.discard(setup) == [path]
    refute File.exists?(path)
    refute HalC2.Vcs.branch?(repo, "setup-branch")
  end

  # The worktree's folder was there, empty, so git's add went ahead in it and made the
  # branch; the cancel came while its post-checkout hook ran.
  test "a cancel in a folder that was there takes away the branch the setup's add made", %{
    repo: repo,
    tmp_dir: dir
  } do
    project(repo, [])
    {:ok, path} = HalC2.Vcs.worktree_path(repo, "setup-branch")
    File.mkdir_p!(path)

    [started, hold] = for name <- ~w(started hold), do: Path.join(dir, name)
    for pipe <- [started, hold], do: {_, 0} = System.cmd("mkfifo", [pipe])
    hook = Path.join(repo, ".git/hooks/post-checkout")

    File.write!(hook, """
    #!/bin/sh
    echo > #{sh(started)}
    cat #{sh(hold)} > /dev/null
    """)

    File.chmod!(hook, 0o755)

    thread_id = launch("list the files", %{"branch" => "setup-branch"})
    HalC2.Test.Fifo.read!(started)
    assert HalC2.Vcs.branch?(repo, "setup-branch")

    assert {:ok, %{"cancelled" => true}} = HalC2.WorktreeSetup.cancel(%{"threadId" => thread_id})
    await_phase(thread_id, "cancelled")
    refute HalC2.Vcs.branch?(repo, "setup-branch")
    refute File.exists?(path)
  end

  # hal-c2/hal-c2#4371: git makes the branch, then registers the worktree.
  test "a cancel before git registered the worktree takes away the branch it made", %{
    repo: repo,
    tmp_dir: dir
  } do
    project(repo, [])
    started = hold_worktree_add(dir)

    thread_id = launch("list the files", %{"branch" => "setup-branch"})
    HalC2.Test.Fifo.read!(started)
    assert HalC2.Vcs.branch?(repo, "setup-branch")

    assert {:ok, %{"cancelled" => true}} = HalC2.WorktreeSetup.cancel(%{"threadId" => thread_id})
    await_phase(thread_id, "cancelled")
    refute HalC2.Vcs.branch?(repo, "setup-branch")
  end

  for {what, made} <- [
        {"a branch with a commit of its own", :committed},
        {"a branch that was there before", :before}
      ] do
    test "a cancel before git registered the worktree leaves #{what}", %{
      repo: repo,
      tmp_dir: dir
    } do
      path = Path.join(dir, "worktrees/claimed")
      lock = HalC2.Vcs.worktree_lock()
      branch = fn -> {_, 0} = System.cmd("git", ~w(branch setup-branch main), cd: repo) end
      if unquote(made) == :before, do: branch.()
      claim = HalC2.WorktreeSetup.claim(repo, path, "setup-branch", commit_of(repo, "main"), lock)

      if unquote(made) == :committed do
        branch.()
        {_, 0} = System.cmd("git", ~w(checkout -q setup-branch), cd: repo)
        commit(repo, "mine.txt", "kept")
        {_, 0} = System.cmd("git", ~w(checkout -q main), cd: repo)
      end

      setup = Map.merge(%{snapshot: %{}, renaming: nil, root: repo}, claim)
      assert HalC2.WorktreeSetup.discard(setup) == []
      assert HalC2.Vcs.branch?(repo, "setup-branch")
    end
  end

  test "a setup leaves the branch another process made before its add", %{
    repo: repo,
    tmp_dir: dir
  } do
    project(repo, [])
    git_stub(dir, ~s(git branch setup-branch main))

    thread_id = launch("list the files", %{"branch" => "setup-branch"})
    assert await_phase(thread_id, "failed")["error"] =~ "already exists"
    assert HalC2.Vcs.branch?(repo, "setup-branch")
  end

  # hal-c2/hal-c2#4371. The MC went while git checked out: what it left is locked, and
  # nothing but the claim it stored says whose it is.
  describe "a setup cut short by the MC's end" do
    setup %{repo: repo, tmp_dir: dir} do
      project(repo, [])
      [started, hold] = for name <- ~w(started hold), do: Path.join(dir, name)
      for pipe <- [started, hold], do: {_, 0} = System.cmd("mkfifo", [pipe])
      hook = Path.join(repo, ".git/hooks/post-checkout")
      File.mkdir_p!(Path.dirname(hook))
      File.write!(hook, "#!/bin/sh\necho > #{sh(started)}\ncat #{sh(hold)} > /dev/null\n")
      File.chmod!(hook, 0o755)

      thread_id = launch("list the files", %{"branch" => "setup-branch"})
      HalC2.Test.Fifo.read!(started)
      :ok = stop_supervised(HalC2.WorktreeSetup)
      File.rm!(hook)
      assert HalC2.Vcs.branch?(repo, "setup-branch")
      assert [_main, _left] = worktrees(repo)
      %{thread_id: thread_id}
    end

    test "is cleared by its retry after the restart", %{thread_id: thread_id} do
      %{"id" => run_id} = message_run(thread_id, "m1")
      reason = %{"class" => "validation_error", "message" => "stopped", "retryable" => false}
      Orchestration.fail_prepared(thread_id, run_id, "failed", reason, hold_queue: true)
      send_message(thread_id, "m2", "list them again")
      start_supervised!(HalC2.WorktreeSetup)
      HalC2.Streams.flush_shell(thread_id)
      assert %{"phase" => "failed"} = HalC2.WorktreeSetup.subscribe(thread_id, self())

      assert {:ok, %{"retried" => true}} = HalC2.WorktreeSetup.retry(%{"threadId" => thread_id})

      assert %{"worktreePath" => path, "branch" => "setup-branch"} =
               await_phase(thread_id, "done")

      await_message_run(thread_id, "m2", "completed")
      assert_ran_in(thread_id, path, [{"m1", "completed"}, {"m2", "completed"}])
    end

    test "makes way for another thread's setup of the same branch", %{repo: repo} do
      start_supervised!(HalC2.WorktreeSetup)
      thread_id = launch("list the files", %{"branch" => "setup-branch"})
      assert %{"branch" => "setup-branch"} = await_phase(thread_id, "done")
      assert [_main, _new] = worktrees(repo)
      assert HalC2.Store.metas(HalC2.Store.path(), "worktree_setup:") == %{}
    end
  end

  defp worktrees(repo) do
    {listed, 0} = System.cmd("git", ~w(worktree list), cd: repo)
    String.split(listed, "\n", trim: true)
  end

  # A git that has made the branch of its `worktree add` and gets no further. Returns the
  # fifo it writes to once it is there.
  defp hold_worktree_add(dir) do
    [started, hold] = for name <- ~w(started hold), do: Path.join(dir, name)
    for pipe <- [started, hold], do: {_, 0} = System.cmd("mkfifo", [pipe])

    git_stub(
      dir,
      "git branch setup-branch main; echo > #{sh(started)}; cat #{sh(hold)} > /dev/null"
    )

    started
  end

  # A git that runs `script` before each `worktree add`.
  defp git_stub(dir, script) do
    git = Path.join(dir, "git-stub")

    File.write!(git, """
    #!/bin/sh
    case "$*" in *"worktree add"*) #{script};; esac
    exec git "$@"
    """)

    File.chmod!(git, 0o755)
    Application.put_env(:hal_c2, :git_command, git)
    on_exit(fn -> Application.delete_env(:hal_c2, :git_command) end)
  end

  # Upstream #29781. Someone may have worked in the worktree while its setup ran.
  test "a cancel keeps the setup's branch once it has a commit of its own", %{
    repo: repo,
    tmp_dir: dir
  } do
    path = Path.join(dir, "worktrees/claimed")
    lock = HalC2.Vcs.worktree_lock()
    claim = HalC2.WorktreeSetup.claim(repo, path, "setup-branch", commit_of(repo, "main"), lock)
    setup = Map.merge(%{snapshot: %{}, renaming: nil, root: repo}, claim)
    assert {:ok, _} = HalC2.Vcs.create_worktree(add_input(repo, path), lock: lock)
    commit(path, "mine.txt", "kept")
    mine = commit_of(path, "HEAD")

    assert HalC2.WorktreeSetup.discard(setup) == [path]
    refute File.exists?(path)
    assert commit_of(repo, "setup-branch") == mine
  end

  # The rename had picked its name and git had not taken it: whoever made a branch of that
  # name meanwhile keeps it, though it points where the setup's does.
  test "a cancel during the rename leaves a branch another process gave the new name", %{
    repo: repo,
    tmp_dir: dir
  } do
    path = Path.join(dir, "worktrees/claimed")
    lock = HalC2.Vcs.worktree_lock()
    claim = HalC2.WorktreeSetup.claim(repo, path, "setup-branch", commit_of(repo, "main"), lock)
    setup = Map.merge(%{snapshot: %{}, renaming: "fix/cart", root: repo}, claim)
    assert {:ok, _} = HalC2.Vcs.create_worktree(add_input(repo, path), lock: lock)
    {_, 0} = System.cmd("git", ~w(branch fix/cart main), cd: repo)

    assert HalC2.WorktreeSetup.discard(setup) == [path]
    refute HalC2.Vcs.branch?(repo, "setup-branch")
    assert HalC2.Vcs.branch?(repo, "fix/cart")
  end

  # Git keeps the worktree and the branch it made when its post-checkout hook fails, and a
  # retry would find both in its way.
  test "a checkout whose hook fails leaves nothing, so its retry goes ahead", %{repo: repo} do
    project(repo, [])
    hook = Path.join(repo, ".git/hooks/post-checkout")
    File.mkdir_p!(Path.dirname(hook))
    File.write!(hook, "#!/bin/sh\nexit 1\n")
    File.chmod!(hook, 0o755)

    thread_id = launch("list the files", %{"branch" => "setup-branch"})
    assert %{"worktreePath" => nil, "error" => error} = await_phase(thread_id, "failed")
    assert error =~ "Could not create the worktree"
    refute HalC2.Vcs.branch?(repo, "setup-branch")
    {listed, 0} = System.cmd("git", ~w(worktree list), cd: repo)
    assert [_main] = String.split(listed, "\n", trim: true)

    File.rm!(hook)
    assert {:ok, %{"retried" => true}} = HalC2.WorktreeSetup.retry(%{"threadId" => thread_id})
    assert %{"worktreePath" => path} = await_phase(thread_id, "done")
    assert File.dir?(path)
    assert HalC2.Vcs.branch?(repo, "setup-branch")
  end

  # Upstream #34452.
  test "a base branch that is not there is named", %{repo: repo} do
    project(repo, [])
    thread_id = launch("list the files", %{"baseRef" => "release-old"})

    assert await_phase(thread_id, "failed")["error"] ==
             "Could not create the worktree: the base branch \"release-old\" was not found."
  end

  # Upstream #34781.
  describe "a worktree whose branch is still being named" do
    setup %{repo: repo, tmp_dir: dir} do
      previous = Application.get_env(:hal_c2, :text_claude_command)
      fake = Path.expand("../support/fake_text_cli.py", __DIR__)
      Application.put_env(:hal_c2, :text_claude_command, fake)
      [started, hold] = for name <- ~w(naming held), do: Path.join(dir, name)
      for pipe <- [started, hold], do: {_, 0} = System.cmd("mkfifo", [pipe])
      System.put_env("FAKE_TEXT_STARTED", started)
      System.put_env("FAKE_TEXT_HOLD", hold)
      System.put_env("FAKE_TEXT_ANSWER", ~s({"branch": "fix/cart-rounding"}))

      on_exit(fn ->
        Application.put_env(:hal_c2, :text_claude_command, previous)

        for name <- ~w(STARTED HOLD ANSWER FAIL), do: System.delete_env("FAKE_TEXT_" <> name)
      end)

      project(repo, [])
      %{started: started, hold: hold}
    end

    test "starts its agent once that failed, on the temporary branch",
         %{started: started, hold: hold} do
      System.put_env("FAKE_TEXT_FAIL", "no name today")
      thread_id = launch("list the files")
      HalC2.Test.Fifo.read!(started)
      naming = :sys.get_state(HalC2.WorktreeSetup).setups[thread_id].naming
      assert is_pid(naming)
      assert %{"status" => "preparing"} = message_run(thread_id, "m1")
      {_, 0} = System.cmd("sh", ["-c", "echo go > \"$0\"", hold])

      assert %{"branch" => branch} = await_phase(thread_id, "done")
      refute Process.alive?(naming)
      assert HalC2.WorktreeSetup.temporary?(branch)
      assert %{"status" => "completed"} = await_message_run(thread_id, "m1", "completed")
    end

    test "can still be cancelled", %{repo: repo, started: started} do
      thread_id = launch("list the files")
      HalC2.Test.Fifo.read!(started)

      assert {:ok, %{"cancelled" => true}} =
               HalC2.WorktreeSetup.cancel(%{"threadId" => thread_id})

      assert %{"worktreePath" => path} = await_phase(thread_id, "cancelled")
      refute is_binary(path) and File.exists?(path)
      {branches, 0} = System.cmd("git", ["branch", "--format=%(refname:short)"], cd: repo)
      assert branches == "main\n"
      assert %{"status" => "cancelled"} = message_run(thread_id, "m1")
    end
  end

  defp commit_of(repo, ref) do
    {sha, 0} = System.cmd("git", ["rev-parse", ref], cd: repo)
    String.trim(sha)
  end

  defp add_input(repo, path) do
    %{
      "cwd" => repo,
      "refName" => "main",
      "newRefName" => "setup-branch",
      "path" => path,
      "submodules" => false
    }
  end

  test "the server answers others while a cancel removes the worktree", %{
    repo: repo,
    tmp_dir: dir
  } do
    project(repo, [
      %{
        "id" => "slow",
        "name" => "Slow",
        "command" => "sleep 30",
        "icon" => "configure",
        "runOnWorktreeCreate" => true,
        "async" => false
      }
    ])

    thread_id = launch("list the files")
    await_running_script(thread_id)

    [started, hold] = for name <- ~w(started hold), do: Path.join(dir, name)
    for pipe <- [started, hold], do: {_, 0} = System.cmd("mkfifo", [pipe])
    git = Path.join(dir, "git-holds")

    File.write!(git, """
    #!/bin/sh
    case "$*" in *"worktree remove"*) echo > #{sh(started)}; cat #{sh(hold)} > /dev/null;; esac
    exec git "$@"
    """)

    File.chmod!(git, 0o755)
    Application.put_env(:hal_c2, :git_command, git)
    on_exit(fn -> Application.delete_env(:hal_c2, :git_command) end)

    cancel = Task.async(fn -> HalC2.WorktreeSetup.cancel(%{"threadId" => thread_id}) end)
    HalC2.Test.Fifo.read!(started)
    assert %{setups: _} = :sys.get_state(HalC2.WorktreeSetup, 2_000)

    # A second click while it goes ahead is not told the cancel failed.
    assert {:ok, %{"cancelled" => true}} = HalC2.WorktreeSetup.cancel(%{"threadId" => thread_id})

    {_, 0} = System.cmd("sh", ["-c", "echo go > \"$0\"", hold])
    assert {:ok, %{"cancelled" => true}} = Task.await(cancel, 30_000)
  end

  # Regression (#2940): the cleanup's catch took the stop the server's end sent it in
  # the middle of `git worktree remove` for git's failure, and went on to cancel the run
  # after the MC had stopped.
  test "a cleanup stopped during its git ends with the stop", %{repo: repo, tmp_dir: dir} do
    project(repo, [
      %{
        "id" => "slow",
        "name" => "Slow",
        "command" => "sleep 30",
        "icon" => "configure",
        "runOnWorktreeCreate" => true,
        "async" => false
      }
    ])

    thread_id = launch("list the files")
    await_running_script(thread_id)

    [started, hold] = for name <- ~w(started hold), do: Path.join(dir, name)
    for pipe <- [started, hold], do: {_, 0} = System.cmd("mkfifo", [pipe])
    git = Path.join(dir, "git-holds")

    File.write!(git, """
    #!/bin/sh
    case "$*" in *"worktree remove"*) echo > #{sh(started)}; cat #{sh(hold)} > /dev/null;; esac
    exec git "$@"
    """)

    File.chmod!(git, 0o755)
    Application.put_env(:hal_c2, :git_command, git)

    on_exit(fn ->
      Application.delete_env(:hal_c2, :git_command)
      # Lets go of a `cat` left holding; opening the fifo read-write never blocks.
      System.cmd("sh", ["-c", "exec 3<>\"$0\"; echo go >&3", hold])
    end)

    spawn(fn -> HalC2.WorktreeSetup.cancel(%{"threadId" => thread_id}) end)
    HalC2.Test.Fifo.read!(started)

    server = Process.whereis(HalC2.WorktreeSetup)
    {:links, links} = Process.info(server, :links)
    [cleanup] = Enum.filter(links, &(is_pid(&1) and cleaning_up?(&1)))
    ref = Process.monitor(cleanup)

    stop_supervised!(HalC2.WorktreeSetup)

    assert_receive {:DOWN, ^ref, :process, _, :shutdown}, 15_000
    refute match?([%{"status" => "cancelled"}], StreamState.list(current(thread_id), "run"))
  end

  defp cleaning_up?(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, stack} ->
        Enum.any?(stack, &match?({HalC2.WorktreeSetup, _, _, _}, &1))

      nil ->
        false
    end
  end

  test "a terminal that will not close does not stop the cleanup", %{repo: repo} do
    project(repo, [
      %{
        "id" => "slow",
        "name" => "Slow",
        "command" => "sleep 30",
        "icon" => "configure",
        "runOnWorktreeCreate" => true,
        "async" => false
      }
    ])

    thread_id = launch("list the files")
    %{"worktreePath" => path} = await_running_script(thread_id)

    # A terminal that does not answer makes closing it exit.
    [{terminal, _}] = Registry.lookup(HalC2.Terminal.Registry, {thread_id, "setup"})
    :sys.suspend(terminal)
    HalC2.Test.Env.put_app(:terminal_call_ms, 100)
    assert {:ok, %{"cancelled" => true}} = HalC2.WorktreeSetup.cancel(%{"threadId" => thread_id})
    await_phase(thread_id, "cancelled")
    assert Process.alive?(terminal)
    refute File.exists?(path)

    state = current(thread_id)
    assert [%{"status" => "cancelled"}] = StreamState.list(state, "run")
    assert %{"worktreePath" => nil} = StreamState.get(state, "thread")[thread_id]
  end

  # Commits `file` on a new `branch` off main, leaving the checkout on main.
  defp commit_on(repo, branch, file, contents) do
    {_, 0} = System.cmd("git", ~w(checkout -q -b) ++ [branch], cd: repo)
    commit(repo, file, contents)
    {_, 0} = System.cmd("git", ~w(checkout -q main), cd: repo)
  end

  defp commit(repo, file, contents) do
    File.write!(Path.join(repo, file), contents)
    {_, 0} = System.cmd("git", ["add", file], cd: repo)

    {_, 0} =
      System.cmd("git", ~w(-c user.email=t@t -c user.name=t commit -q -m) ++ [file], cd: repo)
  end

  defp await_running_script(thread_id) do
    receive do
      {:hal_c2_worktree_setup, ^thread_id, %{"setupScript" => %{}} = snapshot} -> snapshot
      {:hal_c2_worktree_setup, ^thread_id, _} -> await_running_script(thread_id)
    after
      15_000 -> flunk("the setup script never started")
    end
  end

  defp await_completed(thread_id) do
    state = current(thread_id)

    if match?([%{"status" => "completed"}], StreamState.list(state, "run")) do
      state
    else
      receive do
        {:hal_c2_stream, ^thread_id, _} -> await_completed(thread_id)
      after
        15_000 -> flunk("the run never completed")
      end
    end
  end

  test "a finished setup is gone once its half minute is up" do
    alias HalC2.WorktreeSetup

    Application.put_env(:hal_c2, :worktree_setup_retention, 10)
    on_exit(fn -> Application.delete_env(:hal_c2, :worktree_setup_retention) end)

    :sys.replace_state(WorktreeSetup, fn state ->
      snapshot = %{"phase" => "running", "sequence" => 3, "stages" => []}
      put_in(state.setups["t"], %{snapshot: snapshot, cancellable: true, superseded: false})
    end)

    assert %{"phase" => "running"} = WorktreeSetup.subscribe("t", self())
    :ok = GenServer.call(WorktreeSetup, {:update, "t", &WorktreeSetup.finish(&1, "done", nil)})
    assert_receive {:hal_c2_worktree_setup, "t", %{"phase" => "done"}}
    assert_receive {:hal_c2_worktree_setup, "t", nil}, 1_000
    assert WorktreeSetup.subscribe("t", self()) == nil
  end

  test "a real shell runs a multi-line script given as its argument" do
    for shell <- ~w(/bin/sh /bin/bash /bin/zsh), File.exists?(shell) do
      line = HalC2.WorktreeSetup.wrap_script("echo one\r\n# two\necho three", shell, "END_")
      refute line =~ "\r"
      {out, _} = System.cmd(shell, ["-c", line])
      assert out =~ "one\nthree\n"
      assert out =~ "END_0\n"
    end
  end

  # cmd.exe cannot say when a script ends (upstream #23576).
  test "a background setup script cmd.exe cannot run leaves the agent to start",
       %{repo: repo, tmp_dir: dir} do
    script = %{
      "id" => "setup",
      "name" => "Setup",
      "command" => "echo hi",
      "icon" => "configure",
      "runOnWorktreeCreate" => true,
      "async" => true
    }

    project(repo, [script])
    cmd = Path.join(dir, "cmd.exe")
    File.ln_s!("/bin/sh", cmd)
    shell = System.get_env("SHELL")
    System.put_env("SHELL", cmd)

    on_exit(fn ->
      if shell, do: System.put_env("SHELL", shell), else: System.delete_env("SHELL")
    end)

    thread_id = launch("list the files")
    assert %{"error" => nil, "stages" => stages} = await_phase(thread_id, "done")

    assert %{"status" => "failed", "detail" => "cmd.exe is not supported" <> _} =
             Enum.find(stages, &(&1["id"] == "setup-script"))

    assert HalC2.Terminal.running(thread_id) == []
  end

  defp blocking_setup(repo, command) do
    project(repo, [
      %{
        "id" => "setup",
        "name" => "Setup",
        "command" => command,
        "icon" => "configure",
        "runOnWorktreeCreate" => true,
        "async" => false
      }
    ])
  end

  test "a retry that fails again can be retried, and keeps no expiry", %{repo: repo} do
    blocking_setup(repo, ~S(test -e "$HAL_C2_PROJECT_ROOT/.pass"))
    Application.put_env(:hal_c2, :worktree_setup_retention, 50)
    on_exit(fn -> Application.delete_env(:hal_c2, :worktree_setup_retention) end)

    thread_id = launch("list the files")
    %{"worktreePath" => path} = await_phase(thread_id, "failed")

    assert {:ok, %{"retried" => true}} = HalC2.WorktreeSetup.retry(%{"threadId" => thread_id})
    assert %{"worktreePath" => ^path} = await_phase(thread_id, "failed")
    refute Map.has_key?(:sys.get_state(HalC2.WorktreeSetup).setups[thread_id], :expiry)

    File.write!(Path.join(repo, ".pass"), "")
    assert {:ok, %{"retried" => true}} = HalC2.WorktreeSetup.retry(%{"threadId" => thread_id})
    assert %{"worktreePath" => ^path} = await_phase(thread_id, "done")
  end

  test "a retry runs the script as it is saved now", %{repo: repo} do
    script = %{
      "id" => "setup",
      "name" => "Setup",
      "icon" => "configure",
      "runOnWorktreeCreate" => true,
      "async" => false
    }

    project(repo, [Map.put(script, "command", "exit 3")])
    thread_id = launch("list the files")
    await_phase(thread_id, "failed")

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => "p1",
        "scripts" => [Map.put(script, "command", "echo fixed > corrected.txt")]
      })

    assert_receive {:hal_c2_shell,
                    {:rows, _,
                     [
                       {"p1",
                        {"project",
                         %{"scripts" => [%{"command" => "echo fixed > corrected.txt"}]}}}
                     ]}},
                   1_000

    assert {:ok, %{"retried" => true}} = HalC2.WorktreeSetup.retry(%{"threadId" => thread_id})
    %{"worktreePath" => path} = await_phase(thread_id, "done")
    assert File.read!(Path.join(path, "corrected.txt")) == "fixed\n"
  end

  test "a retry for a script since removed runs none", %{repo: repo} do
    blocking_setup(repo, "exit 3")
    thread_id = launch("list the files")
    await_phase(thread_id, "failed")

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => "p1",
        "scripts" => []
      })

    assert_receive {:hal_c2_shell, {:rows, _, [{"p1", {"project", %{"scripts" => []}}}]}},
                   HalC2.Test.Wait.ms()

    assert {:ok, %{"retried" => true}} = HalC2.WorktreeSetup.retry(%{"threadId" => thread_id})
    assert %{"setupScript" => nil} = await_phase(thread_id, "done")
  end

  test "a retry can be cancelled, which removes the worktree", %{repo: repo} do
    blocking_setup(repo, ~S(test -e "$HAL_C2_PROJECT_ROOT/.pass" && sleep 30))
    thread_id = launch("list the files")
    %{"worktreePath" => path} = await_phase(thread_id, "failed")

    File.write!(Path.join(repo, ".pass"), "")
    assert {:ok, %{"retried" => true}} = HalC2.WorktreeSetup.retry(%{"threadId" => thread_id})
    assert {:ok, %{"cancelled" => true}} = HalC2.WorktreeSetup.cancel(%{"threadId" => thread_id})
    await_phase(thread_id, "cancelled")

    refute File.exists?(path)
    assert [%{"status" => "cancelled"}] = StreamState.list(current(thread_id), "run")
  end

  test "retrying a failed checkout makes the worktree", %{repo: repo} do
    project(repo, [])
    thread_id = launch("list the files", %{"baseRef" => "later"})
    assert %{"worktreePath" => nil} = await_phase(thread_id, "failed")

    {_, 0} = System.cmd("git", ~w(branch later), cd: repo)
    assert {:ok, %{"retried" => true}} = HalC2.WorktreeSetup.retry(%{"threadId" => thread_id})
    assert %{"worktreePath" => path} = await_phase(thread_id, "done")
    assert File.dir?(path)
  end

  describe "a launch that fetches first from a branch its remote may lack" do
    setup %{repo: repo, tmp_dir: dir} do
      git = &System.cmd("git", &1, cd: &2, stderr_to_stdout: true)
      remote = Path.join(dir, "origin.git")
      {_, 0} = git.(["init", "-q", "--bare", "-b", "main", remote], dir)
      {_, 0} = git.(["remote", "add", "origin", remote], repo)
      {_, 0} = git.(~w(push -q origin main main:feature/old main:feature/kept), repo)
      {_, 0} = git.(~w(fetch -q origin), repo)
      # Deleted in the remote itself, so the checkout's copy of it stays.
      {_, 0} = git.(~w(branch -q -D feature/old), remote)
      project(repo, [])

      # Counts what the launches ask the remote; `answer` stands in for its reply.
      asked = Path.join(dir, "asked")
      File.write!(asked, "")

      stub = fn answer ->
        path = Path.join(dir, "git-asks")

        File.write!(path, """
        #!/bin/sh
        case "$*" in *"ls-remote "*) echo "$GIT_TERMINAL_PROMPT $GIT_ASKPASS" >> #{sh(asked)}; #{answer};; esac
        exec git "$@"
        """)

        File.chmod!(path, 0o755)
        Application.put_env(:hal_c2, :git_command, path)
      end

      stub.(":")
      on_exit(fn -> Application.delete_env(:hal_c2, :git_command) end)

      %{
        git: git,
        remote: remote,
        stub: stub,
        asked: fn -> asked |> File.read!() |> String.split("\n", trim: true) end
      }
    end

    defp fetch_first(base, strategy \\ %{}, input \\ %{}) do
      id = "thread-#{System.unique_integer([:positive])}"
      :ok = HalC2.WorktreeSetup.subscribe(id, self()) |> then(fn _ -> :ok end)
      strategy = Map.merge(%{"baseRef" => base, "startFromOrigin" => true}, strategy)
      input = Map.merge(launch_input(id, "list the files", strategy), input)
      {input["threadId"], Orchestration.handle("orchestration.launchThread", input)}
    end

    defp made?(id), do: StreamState.get(HalC2.Streams.state(id), "thread")[id] != nil

    test "is refused before the thread exists once the remote deleted it",
         %{repo: repo, asked: asked} do
      for base <- ["feature/old", "origin/feature/old", "refs/remotes/origin/feature/old"] do
        assert {id, {:error, message}} = fetch_first(base)

        assert message =~
                 ~s(The base ref "#{base}" names "origin/feature/old", a branch the remote "origin" has deleted.)

        refute made?(id)
      end

      assert asked.() == List.duplicate("0 false", 3)
      assert {out, 0} = System.cmd("git", ~w(worktree list --porcelain), cd: repo)
      assert [_] = Regex.scan(~r/^worktree /m, out)
    end

    test "is refused when a prune already dropped the checkout's copy", %{repo: repo, git: git} do
      {_, 0} = git.(~w(fetch -q --prune origin), repo)

      for base <- ["feature/old", "origin/feature/old"] do
        assert {id, {:error, message}} = fetch_first(base)

        assert message =~
                 ~s(The base ref "#{base}" names "origin/feature/old", a branch the remote "origin" does not have.)

        refute made?(id)
      end
    end

    test "is refused through the remote's HEAD, saying how to move it",
         %{repo: repo, git: git} do
      {_, 0} = git.(~w(remote set-head origin feature/old), repo)
      assert {id, {:error, message}} = fetch_first("origin/HEAD")
      assert message =~ ~s("origin/feature/old", a branch the remote "origin" has deleted.)
      assert message =~ "git remote set-head origin --auto"
      refute made?(id)
    end

    test "goes ahead when the remote has it", %{asked: asked} do
      for base <- ["feature/kept", "origin/feature/kept"] do
        assert {id, {:ok, _}} = fetch_first(base)
        assert %{"worktreePath" => _} = await_phase(id, "done")
      end

      assert length(asked.()) == 2
    end

    test "goes ahead when the remote gives no clear answer",
         %{repo: repo, git: git, remote: remote, stub: stub} do
      # A refused sign-in, and one that never answers.
      stub.("exit 128")
      assert {id, {:ok, _}} = fetch_first("feature/old")
      assert %{"error" => error} = await_phase(id, "failed")
      assert error =~ ~s(the base branch "feature/old" was not found)

      Application.put_env(:hal_c2, :vcs_status_fetch_wait, 100)
      on_exit(fn -> Application.delete_env(:hal_c2, :vcs_status_fetch_wait) end)
      stub.("exec sleep 60")
      assert {id, {:ok, _}} = fetch_first("feature/old")
      assert %{"error" => _} = await_phase(id, "failed")
      Application.delete_env(:hal_c2, :vcs_status_fetch_wait)

      stub.(":")
      {_, 0} = git.(["remote", "set-url", "origin", remote <> "-gone"], repo)
      assert {id, {:ok, _}} = fetch_first("feature/old")
      assert %{"error" => _} = await_phase(id, "failed")
    end

    test "asks nothing when the remote's answer would change nothing",
         %{repo: repo, git: git, asked: asked} do
      # A local branch, tag or commit stands in for what the remote lacks.
      {_, 0} = git.(~w(branch --track feature/old origin/feature/old), repo)
      {_, 0} = git.(~w(tag v1), repo)
      {sha, 0} = git.(~w(rev-parse HEAD), repo)

      for base <- ["main", "feature/old", "v1", String.trim(sha)] do
        assert {id, {:ok, _}} = fetch_first(base)
        assert %{"worktreePath" => _} = await_phase(id, "done")
      end

      # Nothing is fetched, or a saved base gives way.
      {_, 0} = git.(~w(branch -q -D feature/old), repo)
      assert {_, {:ok, _}} = fetch_first("origin/feature/old", %{"startFromOrigin" => false})
      assert {_, {:ok, _}} = fetch_first("feature/old", %{"fallbackBase" => true})
      assert asked.() == []
    end

    # Its local branch stands in for it; the copy the checkout kept of it is not what the
    # remote has.
    test "fetches the rest of a remote that no longer has the branch",
         %{repo: repo, git: git, remote: remote} do
      {_, 0} = git.(~w(branch --track feature/old origin/feature/old), repo)
      {main, 0} = git.(~w(rev-parse main), repo)
      identity = ~w(-c user.email=t@t -c user.name=t)
      {_, 0} = git.(~w(switch -q feature/old), repo)
      {_, 0} = git.(identity ++ ~w(commit -q --allow-empty -m local), repo)
      {local, 0} = git.(~w(rev-parse HEAD), repo)
      {_, 0} = git.(~w(switch -q main), repo)
      {_, 0} = git.(~w(branch feature/new main), remote)

      assert {id, {:ok, _}} = fetch_first("feature/old")
      assert %{"worktreePath" => path} = await_phase(id, "done")
      assert {^local, 0} = git.(~w(rev-parse HEAD), path)
      assert {^main, 0} = git.(~w(rev-parse origin/feature/new), repo)
    end

    test "answers a repeat with its thread though the branch is gone since",
         %{git: git, remote: remote, asked: asked} do
      assert {id, {:ok, _}} = fetch_first("feature/kept")
      await_phase(id, "done")
      {_, 0} = git.(~w(branch -q -D feature/kept), remote)
      before = length(asked.())
      repeat = %{"threadId" => id}
      assert {^id, {:ok, %{"resumed" => true}}} = fetch_first("feature/kept", %{}, repeat)
      assert length(asked.()) == before
    end

    # `git fetch` maps these to `refs/remotes/origin/pr/*`, which are no branches of
    # the remote's but are there.
    test "goes ahead from a remote ref that is no branch", %{repo: repo, git: git, remote: remote} do
      {_, 0} = git.(~w(update-ref refs/pull/7/head main), remote)

      {_, 0} =
        git.(
          ~w(config --add remote.origin.fetch +refs/pull/*/head:refs/remotes/origin/pr/*),
          repo
        )

      {_, 0} = git.(~w(fetch -q origin), repo)
      assert {id, {:ok, _}} = fetch_first("origin/pr/7")
      assert %{"worktreePath" => _} = await_phase(id, "done")
    end

    # The rule a pull request's checkout adds for its head
    # (`HalC2.PullRequests.Checkout`), in a clone of one other branch.
    test "asks the remote for a branch only a pull request's rule fetches",
         %{repo: repo, git: git, remote: remote, asked: asked} do
      {_, 0} = git.(~w(branch feature/tax main), remote)

      {_, 0} =
        git.(~w(config remote.origin.fetch +refs/heads/main:refs/remotes/origin/main), repo)

      rule = "+refs/h*eads/feature/tax:refs/remotes/origin/featur*e/tax"
      {_, 0} = git.(["config", "--add", "remote.origin.fetch", rule], repo)
      {_, 0} = git.(~w(fetch -q origin), repo)
      {_, 0} = git.(~w(branch -q -D feature/tax), remote)

      assert {_, {:error, _}} = fetch_first("origin/feature/tax")
      assert asked.() != []
    end
  end

  # Only a saved base (a scheduled task's or a flow's) gives way; an asked-for one
  # still fails, as "retrying a failed checkout makes the worktree" shows.
  test "a saved base that is gone starts from the remote's default branch",
       %{repo: repo, tmp_dir: dir} do
    upstream = Path.join(dir, "upstream")
    git = &System.cmd("git", &1, cd: &2, stderr_to_stdout: true)

    {_, 0} = git.(["clone", "-q", repo, upstream], dir)
    {_, 0} = git.(~w(checkout -q -b trunk), upstream)
    {_, 0} = git.(~w(-c user.email=t@t -c user.name=t commit -q --allow-empty -m trunk), upstream)
    {trunk, 0} = git.(~w(rev-parse HEAD), upstream)
    {_, 0} = git.(~w(remote add origin) ++ [upstream], repo)
    {_, 0} = git.(~w(fetch -q origin), repo)
    {_, 0} = git.(~w(remote set-head origin --auto), repo)
    project(repo, [])

    thread_id =
      launch("list the files", %{"baseRef" => "origin/release/old", "fallbackBase" => true})

    assert %{"worktreePath" => path, "baseRef" => "origin/trunk"} =
             await_phase(thread_id, "done")

    assert {^trunk, 0} = git.(~w(rev-parse HEAD), path)
  end

  test "a saved base that is gone, with no remote default, starts from the checkout",
       %{repo: repo} do
    commit(repo, "local.txt", "local")
    {head, 0} = System.cmd("git", ~w(rev-parse HEAD), cd: repo)
    project(repo, [])

    thread_id = launch("list the files", %{"baseRef" => "later", "fallbackBase" => true})

    assert %{"worktreePath" => path, "baseRef" => base} = await_phase(thread_id, "done")
    assert base == String.trim(head)
    assert {^head, 0} = System.cmd("git", ~w(rev-parse HEAD), cd: path)
  end

  # A base nobody chose is read as the run starts, from local refs only.
  test "the project's default branch is the remote's, else a main or master there is",
       %{repo: repo, tmp_dir: dir} do
    git = &System.cmd("git", &1, cd: repo, stderr_to_stdout: true)
    default = fn -> HalC2.WorktreeSetup.default_base(repo) end

    assert default.() == "main"
    {_, 0} = git.(~w(branch -q -m master))
    assert default.() == "master"
    # Neither: the name `usable_base/3` replaces by the checkout's commit.
    {_, 0} = git.(~w(branch -q -m work))
    assert default.() == "main"

    {_, 0} = git.(["remote", "add", "upstream", Path.join(dir, "gone")])
    {_, 0} = git.(~w(branch -q main))
    {_, 0} = git.(~w(update-ref refs/remotes/upstream/master HEAD))
    assert default.() == "upstream/master"
    {_, 0} = git.(~w(update-ref refs/remotes/upstream/main HEAD))
    assert default.() == "upstream/main"

    head = "refs/remotes/upstream/HEAD"
    {_, 0} = git.(["update-ref", "refs/remotes/upstream/team/trunk", "HEAD"])
    {_, 0} = git.(["symbolic-ref", head, "refs/remotes/upstream/team/trunk"])
    assert default.() == "upstream/team/trunk"
    # The remote's HEAD still names a branch it has deleted.
    {_, 0} = git.(["symbolic-ref", head, "refs/remotes/upstream/old"])
    assert default.() == "upstream/main"
  end

  test "a project with no commit yet says why its default branch starts no worktree",
       %{repo: repo} do
    File.rm_rf!(Path.join(repo, ".git"))
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: repo)
    project(repo, [])
    base = HalC2.WorktreeSetup.default_base(repo)
    assert base == "main"

    thread_id = launch("list the files", %{"baseRef" => base, "fallbackBase" => true})
    assert %{"error" => error} = await_phase(thread_id, "failed")
    assert error =~ "Could not create the worktree"
  end

  test "deleting a thread forgets its failed setup", %{repo: repo} do
    blocking_setup(repo, "exit 3")
    thread_id = launch("list the files")
    await_phase(thread_id, "failed")

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.delete",
        "commandId" => "delete",
        "threadId" => thread_id
      })

    assert_receive {:hal_c2_worktree_setup, ^thread_id, nil}, 5_000
  end

  test "a hot reload keeps a setup running through it working, not retryable" do
    setup = %{snapshot: %{"phase" => "running"}}

    {:ok, %{setups: %{"t" => %{superseded: true}}}} =
      HalC2.WorktreeSetup.code_change(nil, %{setups: %{"t" => setup}, watchers: %{}}, nil)
  end

  test "a setup whose thread was deleted while it ran is not kept for a retry", %{repo: repo} do
    blocking_setup(
      repo,
      ~S(until test -e "$HAL_C2_PROJECT_ROOT/.fail"; do sleep 0.05; done; exit 3)
    )

    Application.put_env(:hal_c2, :worktree_setup_retention, 3_600_000)
    on_exit(fn -> Application.delete_env(:hal_c2, :worktree_setup_retention) end)
    thread_id = launch("list the files")

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.delete",
        "commandId" => "delete",
        "threadId" => thread_id
      })

    assert %{superseded: true} = :sys.get_state(HalC2.WorktreeSetup).setups[thread_id]
    File.write!(Path.join(repo, ".fail"), "")
    await_phase(thread_id, "failed")

    assert %{expiry: _} = :sys.get_state(HalC2.WorktreeSetup).setups[thread_id]
    assert {:ok, %{"retried" => false}} = HalC2.WorktreeSetup.retry(%{"threadId" => thread_id})
  end

  test "a retry goes ahead past a message held for the worktree", %{repo: repo} do
    project(repo, [])
    thread_id = launch("list the files", %{"baseRef" => "later"})
    assert %{"worktreePath" => nil} = await_phase(thread_id, "failed")

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => thread_id,
        "messageId" => "m2",
        "text" => "and then the tests",
        "attachments" => [],
        "dispatchMode" => %{"type" => "queue_after_active"}
      })

    held = fn ->
      Enum.find(StreamState.list(current(thread_id), "run"), &(&1["userMessageId"] == "m2"))
    end

    assert %{"status" => "queued", "queueHeld" => true} = held.()

    {_, 0} = System.cmd("git", ~w(branch later), cd: repo)
    assert {:ok, %{"retried" => true}} = HalC2.WorktreeSetup.retry(%{"threadId" => thread_id})
    # Retrying lets what was held for the worktree follow the first turn again.
    refute held.()["queueHeld"]
    assert %{"worktreePath" => path} = await_phase(thread_id, "done")
    assert File.dir?(path)
    assert %{"status" => "completed"} = await_message_run(thread_id, "m2", "completed")
  end

  # A thread an MC from before let go on in the project checkout after its worktree
  # failed: from then on a Stop holds and the user's next message resumes, as on any thread.
  test "a thread that went on in the checkout resumes its held queue", %{repo: repo} do
    project(repo, [])
    thread_id = launch("list the files", %{"baseRef" => "later"})
    assert %{"worktreePath" => nil} = await_phase(thread_id, "failed")

    {:ok, _} =
      HalC2.Streams.transact(thread_id, :thread, fn state ->
        run =
          state
          |> StreamState.list("run")
          |> hd()
          |> Map.delete("workspacePreparation")
          |> Map.merge(%{"id" => "in-checkout", "ordinal" => 2, "status" => "completed"})
          |> Map.put("startedAt", "2026-12-01T10:00:00.000Z")

        {[{"run", "in-checkout", %{"s" => run}}], {:ok, nil}}
      end)

    send_message(thread_id, "m3", "wait for me")
    _ = await_message_run(thread_id, "m3", "running")
    send_message(thread_id, "m4", "and then the tests", "queue_after_active")
    refute await_message_run(thread_id, "m4", "queued")["queueHeld"]

    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => thread_id})
    _ = await_message_run(thread_id, "m3", "interrupted")
    assert %{"status" => "queued", "queueHeld" => true} = message_run(thread_id, "m4")

    send_message(thread_id, "m5", "go on")
    refute message_run(thread_id, "m4")["queueHeld"]
  end

  # Upstream #23618: the message ran in the project's own checkout.
  test "a message sent after a failed setup waits for the retry, and runs once in the worktree",
       %{repo: repo} do
    project(repo, [])
    thread_id = launch("list the files", %{"baseRef" => "later"})
    assert %{"worktreePath" => nil} = await_phase(thread_id, "failed")

    send_message(thread_id, "m2", "list them again")
    assert_waits(thread_id, "m2")

    {_, 0} = System.cmd("git", ~w(branch later), cd: repo)
    assert {:ok, %{"retried" => true}} = HalC2.WorktreeSetup.retry(%{"threadId" => thread_id})
    assert %{"worktreePath" => path} = await_phase(thread_id, "done")
    assert %{"status" => "completed"} = await_message_run(thread_id, "m2", "completed")
    assert_ran_in(thread_id, path, [{"m1", "completed"}, {"m2", "completed"}])
    assert {:ok, %{"retried" => false}} = HalC2.WorktreeSetup.retry(%{"threadId" => thread_id})
  end

  # The user stopped the first message, so the one after it goes ahead, not both.
  test "a message sent after a stopped setup waits, shown as a setup to retry", %{repo: repo} do
    blocking_setup(repo, ~S(test -e "$HAL_C2_PROJECT_ROOT/.pass" || sleep 60))
    thread_id = launch("list the files")
    await_running_script(thread_id)
    assert {:ok, %{"cancelled" => true}} = HalC2.WorktreeSetup.cancel(%{"threadId" => thread_id})
    assert %{"worktreePath" => nil} = StreamState.get(current(thread_id), "thread")[thread_id]

    send_message(thread_id, "m2", "list them again")
    assert_waits(thread_id, "m2")
    assert %{"error" => "This thread has no worktree yet" <> _} = await_phase(thread_id, "failed")

    File.write!(Path.join(repo, ".pass"), "")
    assert {:ok, %{"retried" => true}} = HalC2.WorktreeSetup.retry(%{"threadId" => thread_id})
    assert %{"worktreePath" => path} = await_phase(thread_id, "done")
    assert %{"status" => "completed"} = await_message_run(thread_id, "m2", "completed")
    assert_ran_in(thread_id, path, [{"m1", "cancelled"}, {"m2", "completed"}])
  end

  # The setup server keeps nothing: what waits is read from the thread's stream.
  test "a message waiting for the worktree is retried after a restart, from the same base",
       %{repo: repo} do
    project(repo, [])
    thread_id = launch("list the files", %{"baseRef" => "later", "branch" => "cart-totals"})
    assert %{"worktreePath" => nil} = await_phase(thread_id, "failed")
    send_message(thread_id, "m2", "list them again")

    :ok = stop_supervised(HalC2.WorktreeSetup)
    :ok = stop_supervised(HalC2.Streams)
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.WorktreeSetup)
    :ok = HalC2.Streams.subscribe(thread_id, self(), nil)

    assert %{"phase" => "failed", "baseRef" => "later", "branch" => "cart-totals"} =
             HalC2.WorktreeSetup.subscribe(thread_id, self())

    assert_waits(thread_id, "m2")
    commit_on(repo, "later", "later.txt", "later")
    assert {:ok, %{"retried" => true}} = HalC2.WorktreeSetup.retry(%{"threadId" => thread_id})
    assert %{"worktreePath" => path, "branch" => "cart-totals"} = await_phase(thread_id, "done")
    assert File.exists?(Path.join(path, "later.txt"))
    assert %{"status" => "completed"} = await_message_run(thread_id, "m2", "completed")
    assert_ran_in(thread_id, path, [{"m1", "completed"}, {"m2", "completed"}])
  end

  defp send_message(thread_id, id, text, mode \\ "start_immediately") do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => thread_id,
        "messageId" => id,
        "text" => text,
        "attachments" => [],
        "dispatchMode" => %{"type" => mode}
      })
  end

  # Held, and none of the ways to start a queue starts it.
  defp assert_waits(thread_id, message_id) do
    assert %{"status" => "queued", "queueHeld" => true, "id" => run_id} =
             message_run(thread_id, message_id)

    :ok = Orchestration.start_next(thread_id)

    for command <- [
          %{"type" => "queue.resume"},
          %{"type" => "queued-run.start", "runId" => run_id}
        ] do
      assert {:error, reason} = Orchestration.dispatch(Map.put(command, "threadId", thread_id))
      assert inspect(reason) =~ "Retry the setup"
    end

    assert %{"status" => "queued", "queueHeld" => true} = message_run(thread_id, message_id)
  end

  defp assert_ran_in(thread_id, path, runs) do
    state = current(thread_id)
    listed = StreamState.list(state, "run")
    assert Enum.map(listed, &{&1["userMessageId"], &1["status"]}) |> Enum.sort() == runs
    assert %{"worktreePath" => ^path} = StreamState.get(state, "thread")[thread_id]
    assert File.dir?(path)
    assert [%{"cwd" => ^path}] = StreamState.list(state, "provider-session")
  end

  defp message_run(thread_id, message_id),
    do:
      Enum.find(StreamState.list(current(thread_id), "run"), &(&1["userMessageId"] == message_id))

  defp await_message_run(thread_id, message_id, status) do
    case message_run(thread_id, message_id) do
      %{"status" => ^status} = run ->
        run

      _ ->
        receive do
          {:hal_c2_stream, ^thread_id, _} -> await_message_run(thread_id, message_id, status)
        after
          15_000 -> flunk("#{message_id}'s run never became #{status}")
        end
    end
  end

  test "a retry after a follow-up is refused and leaves the worktree alone", %{repo: repo} do
    project(repo, [
      %{
        "id" => "setup",
        "name" => "Setup",
        "command" => "exit 3",
        "icon" => "configure",
        "runOnWorktreeCreate" => true,
        "async" => false
      }
    ])

    thread_id = launch("list the files")
    %{"worktreePath" => path} = await_phase(thread_id, "failed")

    # The second run alone is enough to refuse, however the setup came to be still tracked.
    {:ok, _} =
      HalC2.Streams.transact(thread_id, :thread, fn state ->
        run = hd(StreamState.list(state, "run"))
        {[{"run", "later", %{"s" => %{run | "id" => "later"}}}], {:ok, nil}}
      end)

    assert {:ok, %{"retried" => false}} = HalC2.WorktreeSetup.retry(%{"threadId" => thread_id})
    assert File.dir?(path)
  end

  # An interactive zsh runs `#` as a command unless told otherwise before it reads the line.
  test "a script's lines come without any escape sequence" do
    lines = fn data -> elem(HalC2.WorktreeSetup.script_lines("", data), 0) end

    # DEC's cursor save and restore, a curly underline and its colour with colons.
    assert lines.("\e7Installing\e8\n") == ["Installing"]
    assert lines.("\e[4:3m\e[58:2::255:0:0m40%\e[59m\e[4:0m\n") == ["40%"]

    # Private parameters, intermediate bytes, a character set, a title and a DCS string.
    assert lines.("\e[>4;2m\e[2 q\e#8\e(B\e]0;npm\aone\eP1$r0m\e\\ two\n") == ["one two"]

    # What only looks like one stays.
    assert lines.("[4:3m 7 of 8\n") == ["[4:3m 7 of 8"]
  end

  test "a script may end in a comment in every shell" do
    for shell <- ~w(/bin/sh /bin/bash /bin/zsh), File.exists?(shell) do
      line = HalC2.WorktreeSetup.wrap_script("(exit 4)\n# done", shell, "END_")
      {out, _} = System.cmd(shell, ["-c", String.replace(line, "\r", "\n")])
      assert out =~ "END_start\n"
      assert out =~ "END_4\n"
    end
  end

  test "a script's syntax error is its exit status, and the end still comes" do
    for shell <- ~w(/bin/sh /bin/bash /bin/zsh), File.exists?(shell) do
      line =
        HalC2.WorktreeSetup.wrap_script("echo a\nif true; then echo b; fi; fi", shell, "END_")

      {out, _} =
        System.cmd(shell, ["-c", String.replace(line, "\r", "\n")], stderr_to_stdout: true)

      assert out =~ "END_start\n"
      assert [_, status] = Regex.run(~r/END_(\d+)\n/, out)
      assert status != "0"
    end
  end

  test "a script's quotes and exit stay its own" do
    for shell <- ~w(/bin/sh /bin/bash /bin/zsh), File.exists?(shell) do
      line = HalC2.WorktreeSetup.wrap_script(~S(echo 'it'"'"'s' "a\\b"; exit 6), shell, "END_")
      {out, _} = System.cmd(shell, ["-c", String.replace(line, "\r", "\n")])
      assert out =~ "it's"
      assert out =~ "END_6\n"
    end
  end

  test "fish runs the script in a new fish, its quotes kept" do
    line = HalC2.WorktreeSetup.wrap_script(~S(echo 'a\b'; exit 6), "/usr/bin/fish", "END_")
    assert line =~ ~S(/usr/bin/fish -c 'echo \'a\\b\'; exit 6'; printf)
  end

  test "Nushell runs the script in a new Nushell, its quotes and lines kept" do
    script = ~S(print "a\b") <> "\nexit 6"

    for shell <- ["/usr/bin/nu", "/opt/nu/nu.exe"] do
      line = HalC2.WorktreeSetup.wrap_script(script, shell, "END_")
      assert line =~ ~S(--login --commands "print \"a\\b\"\u{A}exit 6" })
      assert line =~ ~S(print "\nEND_start"; $env.LAST_EXIT_CODE = 0; try { )
      assert String.ends_with?(line, ~S[print $"\nEND_($hal_c2_status)"])
      # A line break would end the line Nushell is given.
      refute line =~ "\n"
    end
  end
end
