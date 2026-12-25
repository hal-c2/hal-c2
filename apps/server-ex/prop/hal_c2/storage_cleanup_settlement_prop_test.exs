defmodule HalC2.StorageCleanupSettlementPropTest do
  @moduledoc """
  `HalC2.StorageCleanup` under "Remove worktrees with no commits beyond the default
  branch" and "Remove worktrees of threads settled for N days", against a model of when a
  live thread's unchanged worktree may go. The thread is a subagent of another subagent,
  of the user's thread. The user settles, archives and pins them, `HalC2.Orchestration.Settlement`
  settles the subagents of a thread that ended, a message takes a settled one up again, the
  worktree's branch is renamed behind the MC's back, and sweeps run in between.

  The worktree goes exactly when the thread the MC has on record names the branch
  checked out there and

  - the subagent counts as settled, for the chosen days when that is the rule: every
    thread above it is settled, or idle and never settled under one that is, and neither it
    nor any of them is pinned, kept active or taken up again since. It counts from the last
    of their settlements, so one that settled with a parent that is active again keeps its
    worktree, and starts anew once the parent settles again;
  - or, by the first rule, it is archived (upstream #35941, #30026).

  A sweep that finds the branch renamed keeps the worktree and records the new name, so
  the next sweep judges it on its merits (upstream #34984).
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity

  alias HalC2.Orchestration.Settlement

  @day 86_400_000
  @days 5
  @branches ["hal-c2/s", "hal-c2/renamed", "hal-c2/again"]

  # The user's thread, the subagent it started, and that one's own, in the worktree.
  @parents %{"p" => nil, "m" => "p", "s" => "m"}
  @threads Map.keys(@parents)

  property "an unchanged worktree goes once its thread counts as settled or was archived, on the branch it records",
    numtests: HalC2.Prop.numtests(100),
    max_size: 24 do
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

    for {id, parent} <- @parents do
      lineage = %{
        "parentThreadId" => parent,
        "relationshipToParent" => parent && "subagent",
        "rootThreadId" => "p"
      }

      patch(id, %{
        "id" => id,
        "projectId" => "p1",
        "title" => id,
        "createdAt" => "2026-01-01T00:00:00.000Z",
        "lineage" => lineage
      })
    end

    patch("s", %{"branch" => "hal-c2/s", "worktreePath" => path})

    put_rule(:unchanged)
    Process.put(:path, path)
    Process.put(:now, System.system_time(:millisecond))
  end

  defp end_case do
    HalC2.Prop.stop_services()
    Application.delete_env(:hal_c2, :storage_cleanup_first_ms)
  end

  defp git(cwd, args), do: {_, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)

  # --- model ------------------------------------------------------------------

  # threads: each one's own settlement, as days ago (`age`, nil for none), whether it was
  # taken up again since (`woken`) or kept active by hand (`kept`), pinned, and, as days ago,
  # archived. rule: what the settings remove. checked_out: the branch in the worktree.
  # recorded: the branch on the thread.
  def initial_state do
    thread = %{age: nil, woken: false, kept: false, pinned: false, archived: nil}

    %{
      threads: Map.new(@threads, &{&1, thread}),
      rule: :unchanged,
      checked_out: "hal-c2/s",
      recorded: "hal-c2/s",
      removed: false
    }
  end

  def command(state) do
    follows = if followers(state) == [], do: 1, else: 8

    frequency([
      {3, {:call, __MODULE__, :settle, [oneof(["p" | @threads]), age()]}},
      {5, {:call, __MODULE__, :message, [oneof(["p" | @threads])]}},
      {follows, {:call, __MODULE__, :follow, []}},
      {1, {:call, __MODULE__, :archive, [oneof(@threads), age()]}},
      {1, {:call, __MODULE__, :unarchive, [oneof(@threads)]}},
      {1, {:call, __MODULE__, :pin, [oneof(@threads)]}},
      {1, {:call, __MODULE__, :unpin, [oneof(@threads)]}},
      {1, {:call, __MODULE__, :rename, [oneof(@branches -- [state.checked_out])]}},
      {1, {:call, __MODULE__, :rule, [oneof([:unchanged, :settled])]}},
      {4, {:call, __MODULE__, :sweep, []}}
    ])
  end

  defp age, do: oneof([1, 3, 6, 8])

  # The worktree is gone, so its branch can no longer move there.
  def precondition(state, {:call, _, :rename, [branch]}),
    do: not state.removed and branch != state.checked_out

  def precondition(state, {:call, _, :rule, [rule]}), do: rule != state.rule
  def precondition(state, {:call, _, :settle, [id, _]}), do: open?(state, id, &(&1.age == nil))
  def precondition(state, {:call, _, :message, [id]}), do: open?(state, id, &(&1.age != nil))
  def precondition(state, {:call, _, :archive, [id, _]}), do: open?(state, id, fn _ -> true end)
  def precondition(state, {:call, _, :unarchive, [id]}), do: state.threads[id].archived != nil
  def precondition(state, {:call, _, :pin, [id]}), do: open?(state, id, &(not &1.pinned))
  def precondition(state, {:call, _, :unpin, [id]}), do: open?(state, id, & &1.pinned)
  def precondition(_state, _call), do: true

  defp open?(state, id, fun),
    do: state.threads[id].archived == nil and fun.(state.threads[id])

  def next_state(state, _result, {:call, _, :settle, [id, age]}),
    do: change(state, id, %{age: age, woken: false, kept: false, pinned: false})

  def next_state(state, _result, {:call, _, :message, [id]}),
    do: change(state, id, %{age: nil, woken: true})

  # One pass: what settles is judged on the threads as they were before it.
  def next_state(state, _result, {:call, _, :follow, []}) do
    Enum.reduce(followers(state), state, fn id, next ->
      parent = state.threads[@parents[id]]
      change(next, id, %{age: parent.archived || parent.age, woken: false})
    end)
  end

  def next_state(state, _result, {:call, _, :archive, [id, age]}),
    do: change(state, id, %{archived: age})

  def next_state(state, _result, {:call, _, :unarchive, [id]}),
    do: change(state, id, %{archived: nil})

  # Pinning a settled thread keeps it active, and unpinning it leaves it so.
  def next_state(state, _result, {:call, _, :pin, [id]}) do
    thread = state.threads[id]
    change(state, id, %{pinned: true, kept: thread.kept or thread.age != nil, age: nil})
  end

  def next_state(state, _result, {:call, _, :unpin, [id]}),
    do: change(state, id, %{pinned: false})

  def next_state(state, _result, {:call, _, :rename, [branch]}),
    do: %{state | checked_out: branch}

  # Changed cleanup settings sweep on their own.
  def next_state(state, _result, {:call, _, :rule, [rule]}), do: swept(%{state | rule: rule})
  def next_state(state, _result, {:call, _, :sweep, []}), do: swept(state)

  defp change(state, id, fields),
    do: %{state | threads: Map.update!(state.threads, id, &Map.merge(&1, fields))}

  defp swept(state) do
    case outcome(state) do
      :removed -> %{state | removed: true}
      {:kept, _} -> %{state | recorded: state.checked_out}
    end
  end

  def postcondition(state, {:call, _, :rule, [rule]}, seen),
    do: judged?(%{state | rule: rule}, seen)

  def postcondition(state, {:call, _, :sweep, []}, seen), do: judged?(state, seen)
  def postcondition(_state, _call, result), do: result == :ok

  defp judged?(state, {exists, reason, recorded}) do
    case outcome(state) do
      :removed ->
        not exists

      {:kept, expected} ->
        exists and reason == expected and recorded == state.checked_out
    end
  end

  # The subagents a settlement sweep settles: their parent ended and nothing holds them.
  defp followers(state) do
    for {id, thread} <- state.threads,
        parent = state.threads[@parents[id]],
        parent.archived != nil or parent.age != nil,
        thread.archived == nil and thread.age == nil and not thread.kept and not thread.pinned,
        do: id
  end

  defp outcome(%{removed: true}), do: :removed

  defp outcome(state) do
    age = settled_for(state, "s")

    cond do
      state.recorded != state.checked_out -> {:kept, "Repository or branch changed"}
      state.rule == :unchanged and (age != nil or state.threads["s"].archived != nil) -> :removed
      age == nil -> {:kept, "Not settled"}
      age >= @days -> :removed
      true -> {:kept, "Settled for #{age} of #{@days} days"}
    end
  end

  # For how many days `id` has counted as settled, or nil.
  defp settled_for(state, "p"), do: state.threads["p"].age

  defp settled_for(state, id) do
    thread = state.threads[id]
    above = settled_for(state, @parents[id])

    if above != nil and not (thread.pinned or thread.kept or thread.woken),
      do: min(above, thread.age || above)
  end

  # --- commands ---------------------------------------------------------------

  # As `thread.settle` writes it, for the user.
  def settle(id, age),
    do:
      patch(id, %{
        "settledOverride" => "settled",
        "settledAt" => ago(age),
        "unsettledAt" => nil,
        "pinnedAt" => nil
      })

  # What a message leaves of a settlement; its run is over.
  def message(id),
    do: patch(id, %{"settledOverride" => nil, "settledAt" => nil, "unsettledAt" => ago(0)})

  # One sweep of the service that settles subagents. It runs for this alone: left running,
  # it would settle them whenever it saw a thread change.
  def follow do
    {:ok, service} = Settlement.start_link(interval: nil)
    :ok = Settlement.sweep()
    :ok = GenServer.stop(service)
    Enum.each(@threads, &sync/1)
  end

  def archive(id, age), do: patch(id, %{"archivedAt" => ago(age)})
  def unarchive(id), do: patch(id, %{"archivedAt" => nil})

  def pin(id) do
    {"thread", row} = HalC2.Shell.row(node(), id)

    kept =
      if row["settledAt"],
        do: %{"settledOverride" => "active", "settledAt" => nil, "unsettledAt" => ago(0)},
        else: %{}

    patch(id, Map.put(kept, "pinnedAt", ago(0)))
  end

  def unpin(id), do: patch(id, %{"pinnedAt" => nil})

  def rename(branch) do
    path = Process.get(:path)
    {:ok, "refs/heads/" <> current} = HalC2.Git.ok(path, ~w(symbolic-ref --quiet HEAD))
    git(path, ["branch", "-m", String.trim(current), branch])
    :ok
  end

  def rule(rule) do
    put_rule(rule)
    sweep()
  end

  # One sweep: `{worktree still there, why it was kept, the branch on the thread}`.
  # A branch the sweep records lands on the thread's stream before the sweep returns;
  # the shell row follows once flushed.
  def sweep do
    path = Process.get(:path)
    :ok = HalC2.StorageCleanup.sweep()
    sync("s")
    entry = Enum.find(HalC2.StorageCleanup.report() || [], &(&1["path"] == Path.expand(path)))
    {"thread", row} = HalC2.Shell.row(node(), "s")
    {File.dir?(path), entry && entry["reason"], row["branch"]}
  end

  # Threads settle by hand and with their parent alone, never by age or a merge.
  defp put_rule(rule) do
    {_, version} = HalC2.Settings.get()

    settings = %{
      "sidebarAutoSettleOnMerge" => false,
      "sidebarAutoSettleAfterDays" => nil,
      "storageCleanup" => %{
        "worktreeUnchanged" => rule == :unchanged,
        "worktreeSettledAfterDays" => if(rule == :settled, do: @days)
      }
    }

    {:ok, _} = HalC2.Settings.put(settings, version)
    _ = :sys.get_state(HalC2.StorageCleanup, :infinity)
  end

  defp ago(days), do: HalC2.Projection.JS.iso(Process.get(:now) - days * @day)

  defp patch(id, fields) do
    {:ok, _} = HalC2.Streams.commit(id, :thread, [{"thread", id, %{"s" => fields}}])
    sync(id)
  end

  defp sync(id) do
    :ok = HalC2.Streams.flush_shell(id)
    :ok = GenServer.call(HalC2.Shell, :sync)
  end
end
