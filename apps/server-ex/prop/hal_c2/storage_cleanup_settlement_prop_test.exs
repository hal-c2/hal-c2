defmodule HalC2.StorageCleanupSettlementPropTest do
  @moduledoc """
  `HalC2.StorageCleanup` under "Remove worktrees with no commits beyond the default
  branch", against a model of when a live thread's unchanged worktree may go. The
  thread is a subagent of another thread; each of them settles and unsettles, the
  subagent is archived and unarchived and pinned and unpinned, its branch is renamed
  in the worktree behind the MC's back, and sweeps run in between.

  The worktree goes exactly when the thread the MC has on record names the branch
  checked out there and the subagent has settled, inherited its parent's settlement
  (unless pinned), or is archived (upstream #35941, #30026). A sweep that finds the
  branch renamed keeps the worktree and records the new name, so the next sweep
  judges it on its merits (upstream #34984).
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity

  @at "2026-01-02T00:00:00.000Z"
  @branches ["hal-c2/s", "hal-c2/renamed", "hal-c2/again"]

  property "an unchanged worktree goes once its thread settled or was archived, on the branch it records",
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
    home = HalC2.Prop.scratch_home("storage-cleanup-settlement")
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

    repo = Path.join(home, "repo")
    git(home, ~w(init -q -b main repo))
    File.write!(Path.join(repo, "a.txt"), "a\n")
    git(repo, ~w(add .))
    git(repo, ~w(-c user.name=t -c user.email=t@t commit -q -m first))

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "title" => "Repo",
        "workspaceRoot" => repo
      })

    :ok = HalC2.Streams.flush_shell("p1")

    {:ok, %{"worktree" => %{"path" => path}}} =
      HalC2.Vcs.create_worktree(%{"cwd" => repo, "refName" => "main", "newRefName" => "hal-c2/s"})

    put_thread("p", %{
      "id" => "p",
      "projectId" => "p1",
      "title" => "parent",
      "createdAt" => "2026-01-01T00:00:00.000Z"
    })

    put_thread("s", %{
      "id" => "s",
      "projectId" => "p1",
      "title" => "subagent",
      "branch" => "hal-c2/s",
      "worktreePath" => path,
      "createdAt" => "2026-01-01T00:00:00.000Z",
      "lineage" => %{
        "parentThreadId" => "p",
        "relationshipToParent" => "subagent",
        "rootThreadId" => "p"
      }
    })

    {_, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(%{"storageCleanup" => %{"worktreeUnchanged" => true}}, version)
    _ = :sys.get_state(HalC2.StorageCleanup, :infinity)
    Process.put(:path, path)
  end

  defp end_case do
    HalC2.Prop.stop_services()
    Application.delete_env(:hal_c2, :storage_cleanup_first_ms)
  end

  defp git(cwd, args), do: {_, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)

  # --- model ------------------------------------------------------------------

  # settled: the threads whose settlement is set. archived, pinned: the subagent is.
  # checked_out: the branch in the worktree. recorded: the branch on the thread.
  def initial_state,
    do: %{
      settled: MapSet.new(),
      archived: false,
      pinned: false,
      checked_out: "hal-c2/s",
      recorded: "hal-c2/s",
      removed: false
    }

  def command(state) do
    frequency([
      {3, {:call, __MODULE__, :settle, [oneof(["p", "s"]), boolean()]}},
      {1, {:call, __MODULE__, :archive, [not state.archived]}},
      {1, {:call, __MODULE__, :pin, [not state.pinned]}},
      {2, {:call, __MODULE__, :rename, [oneof(@branches -- [state.checked_out])]}},
      {4, {:call, __MODULE__, :sweep, []}}
    ])
  end

  # The worktree is gone, so its branch can no longer move there.
  def precondition(state, {:call, _, :rename, [branch]}),
    do: not state.removed and branch != state.checked_out

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :settle, [id, true]}),
    do: %{state | settled: MapSet.put(state.settled, id)}

  def next_state(state, _result, {:call, _, :settle, [id, false]}),
    do: %{state | settled: MapSet.delete(state.settled, id)}

  def next_state(state, _result, {:call, _, :archive, [on]}), do: %{state | archived: on}
  def next_state(state, _result, {:call, _, :pin, [on]}), do: %{state | pinned: on}

  def next_state(state, _result, {:call, _, :rename, [branch]}),
    do: %{state | checked_out: branch}

  def next_state(state, _result, {:call, _, :sweep, []}) do
    case outcome(state) do
      :removed -> %{state | removed: true}
      {:kept, _} -> %{state | recorded: state.checked_out}
    end
  end

  def postcondition(state, {:call, _, :sweep, []}, {exists, reason, recorded}) do
    case outcome(state) do
      :removed ->
        not exists

      {:kept, expected} ->
        exists and reason == expected and recorded == state.checked_out
    end
  end

  def postcondition(_state, _call, result), do: result == :ok

  defp outcome(%{removed: true}), do: :removed

  defp outcome(state) do
    settled =
      "s" in state.settled or (not state.pinned and "p" in state.settled)

    cond do
      state.recorded != state.checked_out -> {:kept, "Repository or branch changed"}
      settled or state.archived -> :removed
      true -> {:kept, "Not settled"}
    end
  end

  # --- commands ---------------------------------------------------------------

  def settle(id, true), do: patch(id, %{"s" => %{"settledAt" => @at}})
  def settle(id, false), do: patch(id, %{"u" => ["settledAt"]})

  def archive(true), do: patch("s", %{"s" => %{"archivedAt" => @at}})
  def archive(false), do: patch("s", %{"u" => ["archivedAt"]})

  def pin(true), do: patch("s", %{"s" => %{"pinnedAt" => @at}})
  def pin(false), do: patch("s", %{"u" => ["pinnedAt"]})

  def rename(branch) do
    path = Process.get(:path)
    {:ok, "refs/heads/" <> current} = HalC2.Git.ok(path, ~w(symbolic-ref --quiet HEAD))
    git(path, ["branch", "-m", String.trim(current), branch])
    :ok
  end

  # One sweep: `{worktree still there, why it was kept, the branch on the thread}`.
  # A branch the sweep records lands on the thread's stream before the sweep returns;
  # the shell row follows once flushed.
  def sweep do
    path = Process.get(:path)
    :ok = HalC2.StorageCleanup.sweep()
    :ok = HalC2.Streams.flush_shell("s")
    entry = Enum.find(HalC2.StorageCleanup.report() || [], &(&1["path"] == Path.expand(path)))
    {"thread", row} = HalC2.Shell.row(node(), "s")
    {File.dir?(path), entry && entry["reason"], row["branch"]}
  end

  defp put_thread(id, doc), do: patch(id, %{"s" => doc})

  defp patch(id, patch) do
    {:ok, _} = HalC2.Streams.commit(id, :thread, [{"thread", id, patch}])
    :ok = HalC2.Streams.flush_shell(id)
  end
end
