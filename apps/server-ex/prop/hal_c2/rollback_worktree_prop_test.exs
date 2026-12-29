defmodule HalC2.RollbackWorktreePropTest do
  @moduledoc """
  A state machine over rewinds (`checkpoint.rollback`, `HalC2.Orchestration.Rollback`) of a
  thread whose worktree comes and goes: turns that write a file, whose checkpoint git may
  fail to take, edits of the user's, the worktree's `.git` lost or its whole folder gone, its
  branch gone in a way git cannot make it again and that put right, rewinds of the
  conversation with or without the files, and forks, which the commands after go on in.

  The promise (upstream #18379, #35194, #35291): the conversation rewinds to the start and to
  every run still standing, whatever git can say of the folder, and to no run rolled back;
  exactly the runs after it go. The files come back only from a checkpoint that has them. The
  worktree gets its checkout again for that, on its branch, and what git ignores stays. A
  rewind that is refused, as when git cannot make the checkout, changes no file and no run,
  and leaves nothing of its own beside the folder. The checkpoints after the run rewound to
  go with their runs, one the next turn's baseline was recorded over too. A fork's start is
  where it was forked, and a rewind there drops the runs it was forked with too. It shares
  the worktree with its source, so its files never come back.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Checkpoint, Orchestration, StreamState}
  alias HalC2.Orchestration.Effects

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @wait_ms 15_000

  setup_all do
    HalC2.Prop.trap_real_clis(codex_command: ["python3", "-u", @fake_codex])
  end

  property "a rewind goes to a standing run, with its files wherever they were saved",
    numtests: HalC2.Prop.numtests(40),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ---------------------------------------------------------------------

  # n: the next run's ordinal; start: the place of the thread's start, which in a fork is
  #   the last run it was forked with; runs: the standing ones; files: what is in the worktree
  #   besides the repository's own; saved: the files of each checkpoint of the thread's own
  #   that has any;
  #   checkout: :there, :lost (the folder is, its `.git` is not) or :gone;
  #   branch: whether git can check the worktree's branch out.
  def initial_state,
    do: %{n: 1, start: 0, runs: [], files: %{}, saved: %{}, checkout: :there, branch: true}

  def command(state) do
    ordinals = Enum.uniq([0 | Enum.to_list(state.start..(state.n - 1))])

    frequency(
      if(state.checkout == :there or state.branch,
        do: [{5, {:call, __MODULE__, :turn, [state.n, name(), saves()]}}],
        else: []
      ) ++
        if(state.checkout == :gone,
          do: [],
          else: [{2, {:call, __MODULE__, :edit, [oneof([name(), "kept.log"]), state.n]}}]
        ) ++
        if(state.checkout == :there,
          do: [{2, {:call, __MODULE__, :lose, []}}, {1, {:call, __MODULE__, :remove, []}}],
          else: [{2, {:call, __MODULE__, :branch, [not state.branch]}}]
        ) ++
        if(ran?(state),
          do: [{6, {:call, __MODULE__, :rewind, [oneof(ordinals), boolean()]}}],
          else: []
        ) ++
        if(state.runs == [], do: [], else: [{1, {:call, __MODULE__, :fork, [state.n]}}])
    )
  end

  # Whether a run of the thread's own ended, which records where the thread started.
  defp ran?(state), do: state.n > state.start + 1

  # Whether git takes the checkpoint of a turn.
  defp saves, do: weighted_union([{3, true}, {1, false}])

  defp name, do: oneof(~w(a.txt b.txt src/c.txt))

  def precondition(state, {:call, _, :turn, [n, _, _]}),
    do: n == state.n and (state.checkout == :there or state.branch)

  def precondition(state, {:call, _, :edit, _}), do: state.checkout != :gone

  def precondition(state, {:call, _, :rewind, [n, _]}),
    do: ran?(state) and (n == 0 or n in state.start..(state.n - 1))

  def precondition(state, {:call, _, :fork, [n]}), do: state.runs != [] and n == state.n

  def precondition(state, {:call, _, :branch, [there]}),
    do: state.checkout != :there and there != state.branch

  def precondition(state, {:call, _, _, []}), do: state.checkout == :there

  # The baseline before a turn is the checkpoint of the run before it, when that has no files
  # yet. A turn makes a folder that is gone again, as the branch has it, and gives one that
  # lost its checkout that again first, around the files in it (#4369): it works on the
  # thread's branch, and its files can be rewound.
  def next_state(state, _seen, {:call, _, :turn, [n, name, saves?]}) do
    state = if state.checkout == :gone, do: %{state | files: %{}}, else: state
    state = %{state | checkout: :there}
    state = if state.saved[n - 1] == nil, do: save(state, n - 1), else: state
    state = put_in(state.files[name], written(n, name))
    state = %{state | n: n + 1, runs: state.runs ++ [n]}
    if saves?, do: save(state, n), else: state
  end

  def next_state(state, _seen, {:call, _, :edit, [name, n]}),
    do: put_in(state.files[name], edited(n))

  def next_state(state, _seen, {:call, _, :lose, []}), do: %{state | checkout: :lost}

  def next_state(state, _seen, {:call, _, :remove, []}),
    do: %{state | checkout: :gone, files: %{}}

  def next_state(state, _seen, {:call, _, :branch, [there]}), do: %{state | branch: there}

  # The fork has the runs still standing, and numbers its own after the last of them. It
  # takes checkpoints of its own.
  def next_state(state, _seen, {:call, _, :fork, _}) do
    last = List.last(state.runs)
    %{state | start: last, n: last + 1, saved: %{}}
  end

  def next_state(state, _seen, {:call, _, :rewind, [n, files?]}) do
    n = target(state, n)

    cond do
      not rewinds?(state, n, files?) ->
        state

      files? ->
        ignored = Map.filter(state.files, fn {name, _} -> ignored?(name) end)
        back = Map.reject(state.saved[n], fn {name, _} -> ignored?(name) end)
        rewound(%{state | checkout: :there, files: Map.merge(back, ignored)}, n)

      true ->
        rewound(state, n)
    end
  end

  defp save(state, n), do: put_in(state.saved[n], state.files)

  defp rewound(state, n) do
    dropped = Enum.filter(state.runs, &(&1 > n))
    saved = Map.filter(state.saved, fn {place, _} -> place <= max(n, state.start) end)
    %{state | runs: state.runs -- dropped, saved: saved}
  end

  defp rewinds?(state, n, files?) do
    (n == 0 or n in state.runs) and
      (not files? or
         (state.start == 0 and state.saved[n] != nil and
            (state.checkout == :there or state.branch)))
  end

  defp target(%{start: start}, start), do: 0
  defp target(_state, n), do: n

  defp ignored?(name), do: String.ends_with?(name, ".log")

  def postcondition(state, {:call, _, kind, args} = call, seen) do
    next = next_state(state, seen, call)

    answered? =
      case {kind, args} do
        {:rewind, [n, files?]} ->
          if rewinds?(state, target(state, n), files?),
            do: match?({:ok, _}, seen.reply),
            else: match?({:error, _}, seen.reply)

        _ ->
          true
      end

    answered? and
      seen.now == %{
        runs: next.runs,
        files: next.files,
        checkout: next.checkout,
        saved: next.saved |> Map.keys() |> Enum.sort(),
        beside: []
      }
  end

  # --- commands ------------------------------------------------------------------

  def turn(n, name, saves?) do
    lock = Path.join([Process.get(:root), ".git", ref(n) <> ".lock"])

    unless saves? do
      File.mkdir_p!(Path.dirname(lock))
      File.write!(lock, "")
    end

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => tid(),
        "messageId" => "message:#{n}",
        "text" => String.trim(written(n, name)),
        "attachments" => [],
        "dispatchMode" => %{"type" => "queue_after_active"}
      })

    await_run("message:#{n}")
    # Its checkpoint is taken.
    :ok = Effects.drain(tid())
    unless saves?, do: File.rm!(lock)
    seen(nil)
  end

  def fork(n) do
    [source, fork] = [tid(), "rollback-worktree-fork-#{n}-#{System.unique_integer([:positive])}"]
    :ok = HalC2.Streams.subscribe(fork, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.fork",
        "sourceThreadId" => source,
        "targetThreadId" => fork
      })

    Process.put(:tid, fork)
    seen(nil)
  end

  def edit(name, n) do
    path = Path.join(Process.get(:work), name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, edited(n))
    seen(nil)
  end

  def lose do
    File.rm!(Path.join(Process.get(:work), ".git"))
    seen(nil)
  end

  def remove do
    File.rm_rf!(Process.get(:work))
    seen(nil)
  end

  # A branch that is only gone is made again: another where git would make it is in its way.
  def branch(false) do
    git(~w(worktree prune))
    if git(~w(branch --list work)) != "", do: git(~w(branch -q -D work))
    git(~w(branch work/next))
    seen(nil)
  end

  def branch(true) do
    git(~w(branch -q -D work/next))
    seen(nil)
  end

  def rewind(n, files?) do
    scope = Checkpoint.scope_id(tid())

    seen(
      Orchestration.dispatch(%{
        "type" => "checkpoint.rollback",
        "threadId" => tid(),
        "scopeId" => scope,
        "checkpointId" => Checkpoint.checkpoint_id(scope, n),
        "restoreFiles" => files?
      })
    )
  end

  defp ref(n), do: Checkpoint.ref(Checkpoint.scope_id(tid()), n)

  # What the fake Codex writes for this text.
  defp written(n, name), do: "write #{name} in turn #{n}\n"
  defp edited(n), do: "the user's, before turn #{n}\n"

  # --- the real side ---------------------------------------------------------------

  # `reply` with how things stand once the command is done.
  defp seen(reply) do
    work = Process.get(:work)

    runs =
      for run <- StreamState.list(current_state(), "run"),
          run["status"] == "completed",
          do: run["ordinal"]

    files =
      for path <- Path.wildcard(Path.join(work, "**"), match_dot: true),
          File.regular?(path),
          name = Path.relative_to(path, work),
          name not in ~w(.git README.md),
          into: %{},
          do: {name, File.read!(path)}

    checkout =
      cond do
        not File.exists?(work) -> :gone
        not File.exists?(Path.join(work, ".git")) -> :lost
        git(work, ~w(symbolic-ref --short HEAD)) == "work\n" -> :there
      end

    saved =
      for checkpoint <- StreamState.list(current_state(), "checkpoint"),
          checkpoint["status"] == "ready",
          checkpoint["scopeId"] == Checkpoint.scope_id(tid()),
          do: checkpoint["ordinalWithinScope"]

    now = %{
      runs: Enum.sort(runs),
      saved: Enum.sort(saved),
      files: files,
      checkout: checkout,
      beside: Path.wildcard(work <> ".*")
    }

    %{reply: reply, now: now}
  end

  defp start do
    home = HalC2.Prop.scratch_home("rollback-worktree")
    [root, work] = for name <- ~w(repo worktrees/work), do: Path.join(home, name)
    File.mkdir_p!(root)
    Process.put(:root, root)
    Process.put(:tid, "rollback-worktree-thread")
    Process.put(:work, work)
    git(~w(init -q -b main))
    File.write!(Path.join(root, "README.md"), "read me\n")
    File.write!(Path.join(root, ".git/info/exclude"), "*.log\n")
    git(~w(add README.md))
    git(~w(-c user.email=t@t -c user.name=t commit -q -m init))
    git(["worktree", "add", "-q", "-b", "work", work])
    HalC2.Prop.put_env(:effect_retry_ms, 0)

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      Effects,
      HalC2.Orchestration.TurnWatch,
      HalC2.Mcp,
      {Registry, keys: :unique, name: HalC2.Codex.Registry},
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Claude.Registry},
        id: :claude_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Acp.Registry},
        id: :acp_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Pi.Registry},
        id: :pi_registry
      ),
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
      HalC2.Settings
    ])

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "project-1",
        "workspaceRoot" => root
      })

    HalC2.Streams.flush_shell("project-1")
    :ok = HalC2.Streams.subscribe(tid(), self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => tid(),
        "projectId" => "project-1",
        "title" => "Rewinds",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work,
        "branch" => "work"
      })
  end

  # Returns once the run of message `id` ended and the runtime has settled after it.
  defp await_run(id) do
    run = Enum.find(StreamState.list(current_state(), "run"), &(&1["userMessageId"] == id))

    if run != nil and run["status"] in ~w(completed failed interrupted cancelled) do
      for {pid, _} <- Registry.lookup(HalC2.Codex.Registry, tid()),
          do: GenServer.call(pid, :settle)
    else
      receive do: ({:hal_c2_stream, _, _} -> await_run(id)),
              after: (@wait_ms -> raise("the run of #{id} did not end"))
    end
  end

  # The thread the commands go to: the latest fork.
  defp tid, do: Process.get(:tid)

  defp current_state, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(tid()))

  defp git(args), do: git(Process.get(:root), args)

  defp git(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end
end
