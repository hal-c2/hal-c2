defmodule HalC2.StorageCleanupPropTest do
  @moduledoc """
  `HalC2.StorageCleanup` removing a deleted thread's worktree, against a model of what
  the worktree holds and what the deletion still has to do. Files of every kind
  appear in it (a tracked edit, untracked and ignored files, installed dependencies,
  repositories nested in an untracked, ignored or tracked folder, a bare one, a folder
  that cannot be read), the thread's effects come
  and go in every status, and sweeps run under each "Keep worktrees with local
  changes" choice, one of them unknown, sometimes with the agent writing a file just
  before removal, inside the worktree's lease, and every other case with the MC's
  home reached through a symbolic link. The thread's agent session opens and stops
  between them: released, crashing as it is released, or killed
  (hal-c2/hal-c2#2659), and the thread is released with no session open too. The
  sweeper restarts between them, forgetting what its last sweep kept. Each stop is
  checked exactly once, and sweeps on its own exactly when the last sweep kept the
  worktree, or no sweep has run since the sweeper started (hal-c2/hal-c2#2457). A
  sweep whose worktree step fails changes none of that.

  The worktree goes exactly when no session is open in it, no cleanup of the
  deletion waits or runs (a failed effect, or any other kind, holds nothing) and
  nothing the choice counts is in it; a worktree that stays has lost nothing, not
  even what the choice would let go.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity
  # The runtimes told to die as they are released say so in the log.
  @moduletag :capture_log

  @kinds [
    :hidden_edit,
    :tracked_edit,
    :untracked,
    :ignored,
    :dependency,
    :nested_untracked,
    :nested_ignored,
    :nested_tracked,
    :bare,
    :unreadable
  ]
  # What keeps the worktree whatever the choice.
  @always [
    :hidden_edit,
    :nested_untracked,
    :nested_ignored,
    :nested_tracked,
    :bare,
    :unreadable
  ]
  @choices ["any-local-files", "uncommitted-changes", "tracked-changes", "uncommited"]
  @types ["terminal.cleanup", "attachment.cleanup", "thread-title.generate"]
  @statuses ["pending", "running", "failed", "cancelled", :done]
  # What the agent may write while the sweep is about to remove the worktree.
  @late [
    nil,
    :hidden_edit,
    :tracked_edit,
    :untracked,
    :ignored,
    :nested_tracked,
    :bare,
    :unreadable
  ]

  # Where each kind lives, and what it holds.
  @files %{
    hidden_edit: {"local.txt", "hidden edit\n"},
    tracked_edit: {"a.txt", "edit\n"},
    untracked: {"notes.txt", "mine\n"},
    ignored: {".env", "SECRET=1\n"},
    dependency: {"node_modules/pkg/index.js", "dep\n"},
    nested_untracked: {"scratch/repo/work.txt", "unpushed\n"},
    nested_ignored: {"deps/repo/work.txt", "unpushed\n"},
    nested_tracked: {"lib/x.txt", "x\n"},
    bare: {"deps/mirror.git/HEAD", "ref: refs/heads/main\n"},
    unreadable: {"deps/locked/data.txt", "mine\n"}
  }

  property "a deleted thread's worktree goes only with nothing to lose and nothing pending",
    numtests: HalC2.Prop.numtests(60),
    max_size: 12 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()

            {history, state, result} =
              try do
                run_commands(__MODULE__, cmds)
              after
                end_case()
              end

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp start_case do
    home = HalC2.Prop.scratch_home("storage-cleanup")

    # Every other case reaches the MC's home through a link, as a data dir moved to
    # another drive is: its worktrees are the MC's all the same (hal-c2/hal-c2#2379).
    # Counted outside the case's process, which `trap_exit` makes anew each time.
    n = :persistent_term.get({__MODULE__, :cases}, 0)
    :persistent_term.put({__MODULE__, :cases}, n + 1)

    if rem(n, 2) == 1 do
      link = Path.join(home, "via-link")
      File.ln_s!(home, link)
      HalC2.Prop.put_env(:home, link)
    end

    Application.put_env(:hal_c2, :storage_cleanup_first_ms, nil)

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Settings,
      HalC2.WorkspaceLease,
      {Registry, keys: :unique, name: HalC2.Codex.Registry},
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Claude.Registry},
        id: :claude_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Acp.Registry},
        id: :acp_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Vcs.Registry},
        id: :vcs_registry
      ),
      HalC2.StorageCleanup
    ])

    case_pid = self()
    event = [:hal_c2, :storage_cleanup, :session_stopped]
    relay = fn _, _, receipt, _ -> send(case_pid, {:stopped, receipt}) end
    :ok = :telemetry.attach({__MODULE__, case_pid}, event, relay, nil)

    repo = Path.join(home, "repo")
    git(home, ~w(init -q -b main repo))
    File.write!(Path.join(repo, "a.txt"), "a\n")
    File.write!(Path.join(repo, ".gitignore"), ".env\nnode_modules/\ndeps/\n")
    File.write!(Path.join(repo, "local.txt"), "default\n")
    File.mkdir_p!(Path.join(repo, "lib"))
    File.write!(Path.join(repo, "lib/x.txt"), "x\n")
    git(repo, ~w(add .))
    git(repo, ~w(-c user.name=t -c user.email=t@t commit -q -m first))

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "title" => "Repo",
        "workspaceRoot" => repo
      })

    {:ok, %{"worktree" => %{"path" => path}}} =
      HalC2.Vcs.create_worktree(%{"cwd" => repo, "refName" => "main", "newRefName" => "hal-c2/t"})

    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Streams.commit("t", :thread, [
        {"thread", "t",
         %{
           "s" => %{
             "id" => "t",
             "projectId" => "p1",
             "title" => "t",
             "branch" => "hal-c2/t",
             "worktreePath" => path,
             "createdAt" => "2026-01-01T00:00:00.000Z",
             "deletedAt" => "2026-01-02T00:00:00.000Z"
           }
         }}
      ])

    receive do
      {:hal_c2_shell, {:rows, _, [{"t", _}]}} -> :ok
    after
      5_000 -> raise "the thread's row never reached the shell"
    end

    Process.put(:path, path)
    Process.put(:choice, nil)
  end

  defp end_case do
    :telemetry.detach({__MODULE__, self()})
    with pid when is_pid(pid) <- Process.get(:session), do: Process.exit(pid, :kill)
    Process.delete(:session)
    HalC2.Prop.stop_services()
    # So that the scratch home can be deleted.
    File.chmod(Path.join(Process.get(:path), "deps/locked"), 0o755)
    Application.delete_env(:hal_c2, :storage_cleanup_first_ms)
    Application.delete_env(:hal_c2, :storage_cleanup_hook)
  end

  defp git(cwd, args), do: {_, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)

  # --- model ------------------------------------------------------------------

  # files: the kinds in the worktree. effects: type => status of its one record.
  # session: the thread's agent session is open. choice: the "Keep worktrees with
  # local changes" choice set, nil before the rule is on. kept: the last sweep kept
  # the worktree. fresh: the sweeper has not swept since it (re)started.
  def initial_state,
    do: %{
      files: MapSet.new(),
      effects: %{},
      removed: false,
      session: false,
      choice: nil,
      kept: false,
      fresh: true
    }

  def command(state) do
    late = Enum.reject(@late, &(&1 in state.files))

    session =
      if state.session,
        do: [
          {4, {:call, __MODULE__, :stop_session, [oneof([:release, :crash_on_release, :kill])]}}
        ],
        else: [
          {3, {:call, __MODULE__, :open_session, []}},
          {1, {:call, __MODULE__, :release_idle, []}}
        ]

    frequency(
      [
        {3, {:call, __MODULE__, :put, [oneof(@kinds)]}},
        {3, {:call, __MODULE__, :effect, [oneof(@types), oneof(@statuses)]}},
        {4, {:call, __MODULE__, :sweep, [oneof(@choices), oneof(late)]}},
        {1, {:call, __MODULE__, :restart_sweeper, []}},
        {1, {:call, __MODULE__, :failed_sweep, []}}
      ] ++ session
    )
  end

  def precondition(state, {:call, _, :put, [kind]}),
    do: not state.removed and kind not in state.files

  def precondition(state, {:call, _, :sweep, [_choice, late]}), do: late not in state.files
  def precondition(state, {:call, _, :open_session, []}), do: not state.session
  def precondition(state, {:call, _, :stop_session, [_how]}), do: state.session
  def precondition(state, {:call, _, :release_idle, []}), do: not state.session
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :put, [kind]}),
    do: %{state | files: MapSet.put(state.files, kind)}

  def next_state(state, _result, {:call, _, :effect, [type, :done]}),
    do: %{state | effects: Map.delete(state.effects, type)}

  def next_state(state, _result, {:call, _, :effect, [type, status]}),
    do: %{state | effects: Map.put(state.effects, type, status)}

  def next_state(state, _result, {:call, _, :sweep, [choice, late]}),
    do: swept(%{state | choice: choice}, outcome(state, choice, late))

  def next_state(state, _result, {:call, _, :failed_sweep, []}), do: state
  def next_state(state, _result, {:call, _, :open_session, []}), do: %{state | session: true}

  def next_state(state, _result, {:call, _, :restart_sweeper, []}),
    do: %{state | kept: false, fresh: true}

  def next_state(state, _result, {:call, _, stop, _})
      when stop in [:stop_session, :release_idle] do
    state = %{state | session: false}
    if stop_sweeps?(state), do: swept(state, outcome(state, state.choice, nil)), else: state
  end

  def postcondition(state, {:call, _, :sweep, [choice, late]}, {exists, intact, wrote}) do
    holds?(outcome(state, choice, late), exists, intact) and
      wrote == (late != nil and not state.removed and not stays?(state, choice))
  end

  # A sweep whose worktree step failed changed nothing, not even what a stopped
  # session sweeps for.
  def postcondition(state, {:call, _, :failed_sweep, []}, {exists, intact}),
    do: exists == not state.removed and (state.removed or intact)

  # One receipt per stop, saying whether it swept.
  def postcondition(state, {:call, _, stop, _}, {receipts, exists, intact})
      when stop in [:stop_session, :release_idle] do
    state = %{state | session: false}
    sweeps? = stop_sweeps?(state)

    receipts == [sweeps?] and
      if sweeps?,
        do: holds?(outcome(state, state.choice, nil), exists, intact),
        else: exists == not state.removed and (state.removed or intact)
  end

  def postcondition(_state, _call, result), do: result == :ok

  defp swept(state, {:kept, files}), do: %{state | files: files, kept: true, fresh: false}
  defp swept(state, :removed), do: %{state | removed: true, kept: false, fresh: false}

  defp holds?({:kept, _files}, exists, intact), do: exists and intact
  defp holds?(:removed, exists, _intact), do: not exists

  # With the deletion rule on, the last sweep kept the worktree the session ran in, or
  # no sweep since the sweeper started has seen the thread's deletion (the thread
  # keeps its worktree's path once it is gone, so that sweeps even then).
  defp stop_sweeps?(state),
    do: state.choice != nil and ((state.kept and not state.removed) or state.fresh)

  # A sweep that reaches removal (nothing pending, nothing to lose that its first looks
  # see) is when the agent writes `late`, after every look but the last.
  defp outcome(state, choice, late) do
    late_files = if late, do: MapSet.put(state.files, late), else: state.files

    cond do
      state.removed -> :removed
      stays?(state, choice) -> {:kept, state.files}
      loses?(late_files, choice) -> {:kept, late_files}
      true -> :removed
    end
  end

  # Whether the sweep's first looks keep the worktree.
  defp stays?(state, choice),
    do: state.session or pending?(state) or Enum.any?(state.files, &(&1 in shown(choice)))

  # What Git tells of a worktree under `choice`, which is what the first looks go by.
  # The last look, right before removal, finds the rest of `@always`.
  defp shown("tracked-changes"), do: [:tracked_edit, :hidden_edit]

  defp shown("uncommitted-changes"),
    do: shown("tracked-changes") ++ [:untracked, :nested_untracked]

  defp shown(_any),
    do: shown("uncommitted-changes") ++ [:ignored, :nested_ignored, :bare, :unreadable]

  defp pending?(state) do
    Enum.any?(state.effects, fn {type, status} ->
      type in ["terminal.cleanup", "attachment.cleanup"] and status in ["pending", "running"]
    end)
  end

  # Whether the worktree holds something `choice` counts; an unknown choice counts
  # the most. `@always` counts under each; installed dependencies never do.
  defp loses?(files, choice) do
    counted =
      case choice do
        "tracked-changes" -> [:tracked_edit]
        "uncommitted-changes" -> [:tracked_edit, :untracked]
        _ -> [:tracked_edit, :untracked, :ignored]
      end

    Enum.any?(files, &(&1 in @always or &1 in counted))
  end

  # --- commands ---------------------------------------------------------------

  def put(kind) do
    path = Process.get(:path)
    if kind == :hidden_edit, do: git(path, ~w(update-index --assume-unchanged local.txt))
    place(kind, path)
  end

  defp place(kind, path) do
    {name, content} = @files[kind]
    file = Path.join(path, name)
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, content)

    if kind == :bare, do: git(Path.dirname(file), ~w(init -q --bare))
    if kind == :unreadable, do: File.chmod!(Path.dirname(file), 0o000)

    if kind in [:nested_untracked, :nested_ignored, :nested_tracked] do
      repo = Path.dirname(file)
      git(repo, ~w(init -q))
      git(repo, ~w(add .))
      git(repo, ~w(-c user.name=t -c user.email=t@t commit -q -m work))
    end

    :ok
  end

  def effect(type, status) do
    key = "effect:t:#{type}"

    case status do
      :done ->
        HalC2.Store.delete_meta(key)

      status ->
        record = %{"id" => type, "threadId" => "t", "type" => type, "status" => status}
        HalC2.Store.put_meta(key, JSON.encode!(record))
    end
  end

  # One sweep under `choice`, the agent writing `late` at removal.
  # A changed choice sweeps inside StorageCleanup on its own; a call queued behind that
  # returns once it is done. `{worktree still there, every file in it as it was, the
  # agent wrote}`.
  def sweep(choice, late) do
    path = Process.get(:path)
    before = snapshot(path)
    hook = if late, do: {__MODULE__, :write_at, [late]}
    Application.put_env(:hal_c2, :storage_cleanup_hook, hook)

    if Process.get(:choice) != choice do
      {_, version} = HalC2.Settings.get()
      cleanup = %{"worktreeOnDelete" => true, "worktreeKeepWhen" => choice}
      {:ok, _} = HalC2.Settings.put(%{"storageCleanup" => cleanup}, version)
      _ = :sys.get_state(HalC2.StorageCleanup, :infinity)
      Process.put(:choice, choice)
    end

    :ok = HalC2.StorageCleanup.sweep()
    wrote = Application.get_env(:hal_c2, :storage_cleanup_hook) != hook
    Application.delete_env(:hal_c2, :storage_cleanup_hook)
    exists = File.dir?(path)

    {exists, exists and Enum.all?(before, fn {file, read} -> File.read(file) == read end), wrote}
  end

  # A sweep under the current choice whose worktree step fails as it starts; the
  # others run on. `{worktree still there, every file in it as it was}`.
  def failed_sweep do
    path = Process.get(:path)
    before = snapshot(path)
    Application.put_env(:hal_c2, :storage_cleanup_hook, {__MODULE__, :fail_at, []})
    :ok = HalC2.StorageCleanup.sweep()
    Application.delete_env(:hal_c2, :storage_cleanup_hook)
    exists = File.dir?(path)

    {exists, exists and Enum.all?(before, fn {file, read} -> File.read(file) == read end)}
  end

  @doc false
  def fail_at(:sweeping, _root), do: raise("the disk said no")
  def fail_at(_stage, _path), do: :ok

  # A live session of the thread, a runtime as the built-in ones start.
  def open_session do
    {:ok, pid} =
      GenServer.start(__MODULE__.Runtime, "t",
        name: {:via, Registry, {HalC2.Codex.Registry, "t"}}
      )

    Process.put(:session, pid)
    :ok
  end

  # The session stops: released as an idle thread's is, dying as it is released,
  # or killed on its own. `{receipts, worktree still there, every file intact}`.
  def stop_session(how) do
    pid = Process.delete(:session)
    if how == :crash_on_release, do: :ok = GenServer.call(pid, :crash_on_release)

    stopped(fn ->
      if how == :kill,
        do: Process.exit(pid, :kill),
        else: :ok = HalC2.Orchestration.release_session("t")
    end)
  end

  # The thread is released with no session open, as deleting it does.
  def release_idle, do: stopped(fn -> :ok = HalC2.Orchestration.release_session("t") end)

  # The sweeper restarts, forgetting the last sweep; a live session is found again.
  def restart_sweeper, do: HalC2.Prop.restart_service(HalC2.StorageCleanup)

  # Runs `stop` and collects its receipts: the first, sent once the sweep it started
  # is done, and any more by the time a call queued behind them returns.
  defp stopped(stop) do
    path = Process.get(:path)
    before = snapshot(path)
    stop.()

    first =
      receive do
        {:stopped, %{thread_id: "t", swept: swept}} -> [swept]
      after
        30_000 -> []
      end

    _ = :sys.get_state(HalC2.StorageCleanup, :infinity)
    exists = File.dir?(path)

    {first ++ more(), exists,
     exists and Enum.all?(before, fn {file, read} -> File.read(file) == read end)}
  end

  defp more do
    receive do
      {:stopped, %{thread_id: "t", swept: swept}} -> [swept | more()]
    after
      0 -> []
    end
  end

  defmodule Runtime do
    @moduledoc false
    # A provider runtime as the built-in ones run: announced to the sweeper, leaving
    # its registry as it is released, or dying there once told to.
    use GenServer

    @impl true
    def init(thread_id) do
      HalC2.StorageCleanup.watch_session(thread_id)
      {:ok, {thread_id, :release}}
    end

    @impl true
    def handle_call(:crash_on_release, _from, {thread_id, _}),
      do: {:reply, :ok, {thread_id, :crash}}

    def handle_call(:release, _from, {_thread_id, :crash}), do: exit(:crashed)

    def handle_call(:release, _from, {thread_id, :release} = state) do
      Registry.unregister(HalC2.Codex.Registry, thread_id)
      {:stop, {:shutdown, :released}, :ok, state}
    end
  end

  @doc false
  # Once a sweep: with a changed choice the second of the two finds what it wrote.
  def write_at(kind, :removing, path) do
    Application.delete_env(:hal_c2, :storage_cleanup_hook)
    if kind == :hidden_edit, do: git(path, ~w(update-index --skip-worktree local.txt))
    place(kind, path)
  end

  def write_at(_kind, _stage, _path), do: :ok

  # The files the model put there, with what reading them gave as the sweep found them.
  defp snapshot(path) do
    for {_kind, {name, content}} <- @files,
        file = Path.join(path, name),
        read = File.read(file),
        read in [{:ok, content}, {:error, :eacces}],
        do: {file, read}
  end
end
