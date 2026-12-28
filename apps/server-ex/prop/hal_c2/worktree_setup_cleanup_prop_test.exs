defmodule HalC2.WorktreeSetupCleanupPropTest do
  @moduledoc """
  A worktree setup's cancel (`HalC2.WorktreeSetup.discard/1`) against a model of one
  setup and the other processes adding worktrees to the same repository. The setup checks
  that its folder and branch are free, claims them, adds its worktree locked with its own
  reason (`HalC2.Vcs.create_worktree/2`'s `:lock`), records it and unlocks it, the way the
  worker does. Somebody may commit in it before it is cancelled. Another process may register the setup's folder, its branch or neither at
  any point, between the check and the add included (hal-c2/hal-c2#2796). The setup's
  folder may also be there already, empty, which git's add goes ahead in. Whenever it is
  cancelled, the setup takes away the worktree and new branch it made and nothing else (a
  branch with a commit since stays, with the commit):
  every other process's worktree keeps its folder, its files and its branch, and an empty
  folder the setup did not use stays.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Vcs, WorktreeSetup}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @branch "setup-branch"

  property "a cancelled setup takes away only the worktree and branch it made",
    numtests: HalC2.Prop.numtests(30),
    max_size: 10 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            setup()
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

  defp setup do
    {home, repo} = HalC2.Prop.scratch_repo("worktree-setup-cleanup")
    Process.put(:repo, repo)
    Process.put(:home, home)
    Process.put(:setup, nil)
    HalC2.Prop.start_services([{Registry, keys: :unique, name: HalC2.Vcs.Registry}])
  end

  # --- model ------------------------------------------------------------------

  # phase: where the setup is. made: whether its add made the worktree and branch (nil
  # until it ran). folder/branch: who holds the setup's folder and its branch (nil, :setup,
  # or a competitor's number; the folder may also be :empty, there but nobody's). others:
  # the competitors that registered, `{n, at, branch}`. committed: whether the setup's
  # branch has a commit since.
  def initial_state,
    do: %{phase: :idle, made: nil, folder: nil, branch: nil, others: [], n: 0, committed: false}

  def command(%{phase: phase} = s) do
    oneof(
      [{:call, __MODULE__, :compete, [s.n, oneof([:setup_folder, :elsewhere]), boolean()]}] ++
        if(s.folder == nil, do: [{:call, __MODULE__, :make_folder, []}], else: []) ++
        if(commits?(s), do: [{:call, __MODULE__, :commit, []}], else: []) ++
        case phase do
          :idle -> [{:call, __MODULE__, :check, []}]
          :checked -> [{:call, __MODULE__, :add, []}, {:call, __MODULE__, :cancel, []}]
          :added -> [{:call, __MODULE__, :record, []}, {:call, __MODULE__, :cancel, []}]
          :recorded -> [{:call, __MODULE__, :cancel, []}]
          :cancelled -> []
        end
    )
  end

  # A competitor that fails leaves the branch it was to make (git makes it before it
  # looks at the folder), so only one that registers is tried.
  def precondition(s, {:call, _, :compete, [n, at, own_branch]}),
    do: n == s.n and competes?(s, at, own_branch)

  def precondition(s, {:call, _, :make_folder, []}), do: s.folder == nil
  def precondition(s, {:call, _, :commit, []}), do: commits?(s)
  def precondition(s, {:call, _, :check, []}), do: s.phase == :idle
  def precondition(s, {:call, _, :add, []}), do: s.phase == :checked
  def precondition(s, {:call, _, :record, []}), do: s.phase == :added and s.made == true

  def precondition(s, {:call, _, :cancel, []}),
    do: s.phase in [:checked, :added, :recorded]

  def next_state(s, _res, {:call, _, :compete, [n, at, own_branch]}) do
    %{
      s
      | n: n + 1,
        others: [{n, at, own_branch} | s.others],
        folder: if(at == :setup_folder, do: n, else: s.folder),
        branch: if(own_branch, do: s.branch, else: n)
    }
  end

  def next_state(s, _res, {:call, _, :make_folder, []}), do: %{s | folder: :empty}
  def next_state(s, _res, {:call, _, :commit, []}), do: %{s | committed: true}
  def next_state(s, _res, {:call, _, :check, []}), do: %{s | phase: :checked}

  def next_state(s, _res, {:call, _, :add, []}) do
    if free?(s.folder) and s.branch == nil,
      do: %{s | phase: :added, made: true, folder: :setup, branch: :setup},
      else: %{s | phase: :added, made: false}
  end

  def next_state(s, _res, {:call, _, :record, []}), do: %{s | phase: :recorded}

  def next_state(s, _res, {:call, _, :cancel, []}) do
    %{
      s
      | phase: :cancelled,
        folder: if(s.folder == :setup, do: nil, else: s.folder),
        branch: if(s.branch == :setup and not s.committed, do: nil, else: s.branch)
    }
  end

  defp commits?(s), do: s.phase in [:added, :recorded] and s.made == true and not s.committed

  # A competitor can register when the folder it wants is free and its branch is new: its
  # own branch always is, the setup's only while nobody has it.
  defp competes?(s, at, own_branch),
    do: (at == :elsewhere or free?(s.folder)) and (own_branch or s.branch == nil)

  # Git adds a worktree in a folder that is not there or is empty.
  defp free?(folder), do: folder in [nil, :empty]

  def postcondition(s, {:call, _, :compete, _} = call, res),
    do: res and others_intact(next_state(s, res, call))

  def postcondition(s, {:call, _, :add, []}, res),
    do: match?({:ok, _}, res) == (free?(s.folder) and s.branch == nil) and others_intact(s)

  def postcondition(s, {:call, _, :cancel, []}, paths) do
    after_cancel = next_state(s, paths, {:call, __MODULE__, :cancel, []})

    # Only the worktree it made is the setup's, and after the cancel nothing of it is left.
    paths == if(s.made, do: [folder()], else: []) and
      Vcs.locked_worktrees(repo(), setup!().lock) == [] and
      (after_cancel.folder != nil or not File.exists?(folder())) and
      (after_cancel.folder != :empty or File.ls(folder()) == {:ok, []}) and
      (after_cancel.branch != nil or not Vcs.branch?(repo(), @branch)) and
      (not s.committed or subject(@branch) == "mine") and
      others_intact(after_cancel)
  end

  def postcondition(s, _call, _res), do: others_intact(s)

  # Every competitor's worktree is registered where it was added, holds its file, and its
  # branch is there.
  defp others_intact(s) do
    listed = worktrees()

    Enum.all?(s.others, fn {n, at, own_branch} ->
      path = other_folder(n, at)
      branch = if own_branch, do: "other-#{n}", else: @branch

      Map.get(listed, path) == branch and
        File.read(Path.join(path, "theirs.txt")) == {:ok, "#{n}"} and
        Vcs.branch?(repo(), branch)
    end)
  end

  # --- commands ---------------------------------------------------------------

  @doc "Another process adds a worktree at the setup's folder or its own, on the setup's branch or its own."
  def compete(n, at, own_branch) do
    path = other_folder(n, at)
    branch = if own_branch, do: "other-#{n}", else: @branch

    case System.cmd("git", ["worktree", "add", "-b", branch, path, "main"],
           cd: repo(),
           stderr_to_stdout: true
         ) do
      {_, 0} ->
        File.write!(Path.join(path, "theirs.txt"), "#{n}")
        true

      _ ->
        false
    end
  end

  @doc "Someone makes the setup's folder and leaves it empty."
  def make_folder do
    File.mkdir_p!(folder())
    :ok
  end

  @doc "The setup checks its folder and branch and claims them, as `WorktreeSetup`'s worker does."
  def check do
    claim = WorktreeSetup.claim(repo(), folder(), @branch, main(), Vcs.worktree_lock())
    Process.put(:setup, Map.merge(%{snapshot: %{}, renaming: nil, root: repo()}, claim))
    :ok
  end

  @doc "The setup adds its worktree, locked with its reason."
  def add do
    Vcs.create_worktree(
      %{
        "cwd" => repo(),
        "refName" => "main",
        "newRefName" => @branch,
        "path" => folder(),
        "submodules" => false
      },
      lock: setup!().lock
    )
  end

  @doc "The setup records its worktree and unlocks it."
  def record do
    Process.put(:setup, %{setup!() | snapshot: %{"worktreePath" => folder()}})
    Vcs.release_worktree(repo(), setup!().lock)
    :ok
  end

  @doc "Somebody commits in the setup's worktree."
  def commit do
    {_, 0} =
      System.cmd(
        "git",
        ~w(-c user.email=t@t -c user.name=t commit -q --allow-empty -m mine),
        cd: folder()
      )

    :ok
  end

  @doc "The setup is cancelled."
  def cancel, do: WorktreeSetup.discard(setup!())

  # --- helpers ----------------------------------------------------------------

  defp main, do: git!(["rev-parse", "main"])
  defp subject(branch), do: git!(["log", "-1", "--format=%s", branch])

  defp git!(args) do
    {out, 0} = System.cmd("git", args, cd: repo())
    String.trim(out)
  end

  defp repo, do: Process.get(:repo)
  defp setup!, do: Process.get(:setup)
  defp folder, do: Path.join(Process.get(:home), "worktrees/setup")

  defp other_folder(_n, :setup_folder), do: folder()
  defp other_folder(n, :elsewhere), do: Path.join(Process.get(:home), "worktrees/other-#{n}")

  # Every registered worktree's path and its branch.
  defp worktrees do
    {out, 0} = System.cmd("git", ["worktree", "list", "--porcelain"], cd: repo())

    for entry <- String.split(out, "\n\n", trim: true),
        ["worktree " <> path | lines] <- [String.split(entry, "\n")],
        into: %{} do
      {path, Enum.find_value(lines, &branch_line/1)}
    end
  end

  defp branch_line("branch refs/heads/" <> branch), do: branch
  defp branch_line(_), do: nil
end
