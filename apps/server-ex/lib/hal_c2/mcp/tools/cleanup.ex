defmodule HalC2.Mcp.Tools.Cleanup do
  @moduledoc """
  MCP tools that read and run the storage cleanup of the calling thread's project
  (`HalC2.StorageCleanup`), by the rules the user chose. No tool changes a rule: an agent
  that could turn one on could remove what the user meant to keep.
  """

  import HalC2.Mcp.Tools, only: [live: 1, project_row: 1, unrestricted: 2, wait_limit: 2]

  alias HalC2.StorageCleanup

  @page 20
  # A run's report lists failures and removals first, and this many worktrees at most.
  @report 100

  # The rules by the names Settings gives them.
  @rules [
    "Delete worktrees with deleted threads",
    "Delete inactive worktrees",
    "Delete worktrees of settled threads",
    "Delete merged worktrees",
    "Delete unchanged worktrees",
    "Delete merged branches"
  ]

  def tools, do: ~w(hal_c2_worktree_cleanup_preview hal_c2_worktree_cleanup_run)

  def run("hal_c2_worktree_cleanup_preview", args, %{row: me}) do
    with {:ok, id} <- project(me) do
      offset = args["cursor"] || 0
      {entries, total} = StorageCleanup.preview(id, offset, args["limit"] || @page)
      next = offset + length(entries)

      {:ok,
       id
       |> in_force()
       |> Map.merge(%{
         "entries" => entries,
         "total" => total,
         "nextCursor" => if(entries != [] and next < total, do: next)
       })}
    end
  end

  def run("hal_c2_worktree_cleanup_run", _args, %{row: me} = caller) do
    with :ok <- live(caller),
         :ok <-
           unrestricted(
             caller,
             "Worktree cleanup requires a live full-access/default calling thread."
           ),
         {:ok, id} <- project(me) do
      case in_force(id) do
        %{"off" => _} = off -> {:ok, Map.merge(off, report([]))}
        rules -> clean(id, rules, wait_limit(nil, caller))
      end
    end
  end

  defp clean(id, rules, timeout) do
    {:ok, Map.merge(rules, id |> StorageCleanup.clean_project(timeout) |> report())}
  catch
    :exit, {:timeout, _} ->
      {:error, "still_running",
       "The cleanup is still running and goes on by itself. " <>
         "hal_c2_worktree_cleanup_preview shows what is left."}

    :exit, _ ->
      {:error, "unavailable", "Storage cleanup is not running on this machine."}
  end

  defp report(entries) do
    removed = Enum.filter(entries, &(&1["outcome"] == "removed"))

    %{
      "entries" => Enum.take(entries, @report),
      "total" => length(entries),
      "removed" => length(removed),
      "bytesRecovered" => removed |> Enum.map(&(&1["bytes"] || 0)) |> Enum.sum()
    }
  end

  defp project(me) do
    case project_row(me["projectId"]) do
      %{"id" => id} -> {:ok, id}
      _ -> {:error, "project_not_found", "The calling thread's project was not found."}
    end
  end

  # The project's rules and, when none of them removes anything, which settings are off.
  defp in_force(id) do
    settings = HalC2.Settings.settings()
    rules = StorageCleanup.rules(settings, id)
    answer = %{"projectId" => id, "rules" => rules}

    if StorageCleanup.any_rule?(rules),
      do: answer,
      else: Map.put(answer, "off", off(HalC2.Settings.resolve(settings, id)["worktreeCleanup"]))
  end

  defp off(%{"mode" => "off"}) do
    "Automatic worktree cleanup is Off for this project, so nothing is removed. " <>
      "Only the user can change that, in Settings > Storage."
  end

  defp off(_rules) do
    "Every cleanup rule is off for this project, so nothing is removed: " <>
      "#{Enum.join(@rules, ", ")}. " <>
      "Only the user can turn one on, in Settings > Storage."
  end
end
