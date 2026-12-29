defmodule HalC2.Orchestration.AwaitedWorktree do
  @moduledoc """
  A thread that was to work in a worktree of its own and still has none, because the
  setup failed, was stopped, or ended with the MC. What it is sent waits for a retry
  (`HalC2.WorktreeSetup.retry/1`): started, it would work in the project's own checkout.

  Read from the thread's stream alone, so it holds across a restart, and a commit on the
  thread can ask it.
  """

  alias HalC2.StreamState

  # What a launch's `worktree` strategy says that making the worktree again needs.
  @strategy ~w(baseRef branch startFromOrigin fallbackBase)

  @doc "A run's `workspacePreparation` for a launch's worktree `strategy`."
  def preparation(strategy),
    do: strategy |> Map.take(@strategy) |> Map.put("type", "worktree")

  @doc """
  Whether `thread` waits for its worktree. Only since the last run that started: a thread
  the user went on with in the project checkout works there.
  """
  def missing?(state, thread), do: waiting(state, thread) != []

  @doc """
  Whether nothing the thread is sent starts until someone retries its setup: it waits for
  its worktree, and none is being made.
  """
  def stuck?(state, thread) do
    missing?(state, thread) and
      not Enum.any?(StreamState.list(state, "run"), &(&1["status"] == "preparing"))
  end

  @doc """
  The run a retry prepares the worktree for, or nil when none waits for it. A run whose
  setup failed or ended with the MC runs then. One the user stopped or cancelled does
  not: the first message held since goes ahead, which hands the agent what the stopped
  one said (`HalC2.Orchestration.Handoff`). Nor does a delegated child's, whose caller
  heard it fail and may have given the task to another agent.
  """
  def run(state, thread) do
    with [_ | _] = waiting <- waiting(state, thread),
         newest = Enum.max_by(waiting, & &1["ordinal"]),
         true <- newest["status"] != "preparing" and here?(thread) do
      if goes_again?(thread, newest) do
        newest
      else
        state
        |> StreamState.list("run")
        |> Enum.filter(&(&1["status"] == "queued"))
        |> Enum.min_by(&{&1["queuePosition"] || 0, &1["ordinal"] || 0}, fn -> nil end)
      end
    else
      _ -> nil
    end
  end

  @doc """
  The `workspacePreparation` the thread's worktree is made from, as its newest attempt
  had it. One from before it named a base starts from the project's default branch.
  """
  def strategy(state, thread) do
    case waiting(state, thread) do
      [] ->
        nil

      waiting ->
        case Enum.max_by(waiting, & &1["ordinal"])["workspacePreparation"] do
          %{"baseRef" => base} = strategy when is_binary(base) -> strategy
          strategy -> Map.put(strategy, "fallbackBase", true)
        end
    end
  end

  defp goes_again?(thread, run) do
    (run["status"] == "failed" or run["cutOffBy"] != nil) and
      get_in(thread, ["lineage", "relationshipToParent"]) != "subagent"
  end

  defp here?(thread),
    do: Enum.all?(~w(deletedAt archivedAt moving movedTo), &(thread[&1] == nil))

  defp waiting(_state, nil), do: []
  defp waiting(_state, %{"worktreePath" => path}) when is_binary(path), do: []

  defp waiting(state, _thread) do
    {waiting, others} =
      state
      |> StreamState.list("run")
      |> Enum.split_with(
        &(get_in(&1, ["workspacePreparation", "type"]) == "worktree" and
            &1["status"] in ~w(preparing failed cancelled interrupted))
      )

    last_started =
      others
      |> Enum.filter(& &1["startedAt"])
      |> Enum.map(& &1["ordinal"])
      |> Enum.max(fn -> 0 end)

    Enum.filter(waiting, &(&1["ordinal"] > last_started))
  end
end
