defmodule HalC2.Orchestration.SettleAction do
  @moduledoc """
  What a project's actions do when a thread settles, by the user or by itself
  (`HalC2.Orchestration.thread_settled/2`): terminals opened for an action with
  `stopOnSettle` are stopped with what they started, then the action with `runOnSettle`
  runs in the thread's worktree, once each time the thread settles.

  The action runs under the setup script's rules (`HalC2.WorktreeSetup.project_script/3`),
  and only in a linked worktree no unsettled thread shares: never in a main checkout.
  Its terminal's id is made from when the thread settled, so the terminal, or its
  scrollback on disk, says the action already ran, after an MC restart too. While it is
  open storage cleanup keeps the worktree (`HalC2.StorageCleanup`), so it is closed as the
  action ends, or `:settle_action_timeout` after it started.
  """

  require Logger

  alias HalC2.LocalServers
  alias HalC2.StreamState
  alias HalC2.Terminal
  alias HalC2.WorktreeSetup

  @timeout_ms 30 * 60_000
  @start_timeout_ms 60_000
  @terminal ~r/\Asettle-[0-9a-f]{12}\z/

  @doc "Starts it for a thread that settled. `settled?` says whether it still is."
  @spec run(String.t(), (-> boolean)) :: :ok
  def run(thread_id, settled?) do
    HalC2.Streams.Tasks.start(fn ->
      if settled?.() do
        for {id, shell} <- Terminal.stopping_on_settle(thread_id),
            settled?.(),
            do: stop(thread_id, id, &Terminal.close_shell(&1, shell))

        act(thread_id, settled?)
      end
    end)

    :ok
  end

  @doc """
  The action a settled `thread` runs in its worktree, with its project's folder: `{:run,
  script, root}`, `{:skip, reason}` when the project may not run it, or `:none`.
  """
  def script(%{"worktreePath" => path} = thread) when is_binary(path) do
    with {"project", project} <- HalC2.Shell.row(node(), thread["projectId"]),
         true <- own_worktree?(thread, path, project["workspaceRoot"]) do
      case WorktreeSetup.project_script(project, path, "runOnSettle") do
        {:run, script} -> {:run, script, project["workspaceRoot"]}
        other -> other
      end
    else
      _ -> :none
    end
  end

  def script(_thread), do: :none

  # A linked checkout has a file where a main one has its `.git` folder.
  defp own_worktree?(thread, path, root) do
    File.regular?(Path.join(path, ".git")) and real(path) != real(root) and
      not parents?(thread, path) and not in_use?(thread["id"], path)
  end

  # A subagent works in the worktree of the thread that started it, which settles too.
  defp parents?(%{"lineage" => %{"relationshipToParent" => "subagent"} = line}, path) do
    case HalC2.Shell.row(node(), line["parentThreadId"]) do
      {"thread", %{"worktreePath" => ^path}} -> true
      _ -> false
    end
  end

  defp parents?(_thread, _path), do: false

  defp in_use?(thread_id, path) do
    [mc: :local, kind: "thread", where: %{"worktreePath" => path}]
    |> HalC2.Shell.query()
    |> Enum.any?(fn {{_mc, id}, {_kind, row}} ->
      id != thread_id and row["settledAt"] == nil and row["deletedAt"] == nil and
        row["archivedAt"] == nil and
        get_in(row, ["lineage", "relationshipToParent"]) != "subagent"
    end)
  end

  defp real(path), do: with({:ok, real} <- HalC2.Paths.real(path), do: real, else: (_ -> path))

  defp act(thread_id, settled?) do
    thread = StreamState.get(HalC2.Streams.state(thread_id), "thread")[thread_id]

    case script(thread) do
      {:run, script, root} ->
        # Settled twice at once, the second finds the first one's terminal.
        {:settle_action, thread_id}
        |> HalC2.WorkspaceLease.with_lease(fn -> start(thread, script, root, settled?) end)
        |> await(script)

      {:skip, reason} ->
        Logger.info("thread #{thread_id} settled: #{reason}")

      :none ->
        :ok
    end
  end

  defp start(%{"id" => thread_id, "worktreePath" => path} = thread, script, root, settled?) do
    id = terminal_id(thread["settledAt"])
    {:ok, %{"terminalIds" => ids}} = Terminal.list(%{"threadId" => thread_id})
    [shell | _] = Terminal.shell() || [nil]

    cond do
      id in ids ->
        :ran

      shell == nil or Terminal.shell_name(shell) == "cmd" ->
        {:failed, thread_id, "there is no shell that can run it"}

      true ->
        # One tab for the action, not one for each time the thread settled.
        for old <- ids, old =~ @terminal, do: stop(thread_id, old, &delete/1)

        sentinel = "__hal_c2_settle_#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}_"

        input = %{
          "threadId" => thread_id,
          "terminalId" => id,
          "cwd" => path,
          "command" => WorktreeSetup.wrap_script(script["command"], shell, sentinel),
          "env" =>
            Map.merge(
              %{"NO_COLOR" => "1", "FORCE_COLOR" => "0"},
              WorktreeSetup.script_env(root, path)
            )
        }

        # Asked holding the worktree's lease: unsettled or removed by then, nothing runs.
        case Terminal.attach_if(input, self(), settled?) do
          {:ok, %{"status" => "running"}} -> {:started, {thread_id, id}, sentinel}
          :unwanted -> :ran
          _ -> {:failed, thread_id, "its terminal did not start"}
        end
    end
  end

  defp terminal_id(settled_at) do
    <<hash::binary-size(6), _::binary>> = :crypto.hash(:sha256, to_string(settled_at))
    "settle-" <> Base.encode16(hash, case: :lower)
  end

  defp await({:started, {thread_id, id} = key, sentinel}, script) do
    timeout = Application.get_env(:hal_c2, :settle_action_timeout, @timeout_ms)
    started = System.monotonic_time(:millisecond)
    # Apart from this process, so a hanging action ends even if this one does not see it.
    {:ok, timer} = :timer.apply_after(timeout, __MODULE__, :stop, [thread_id, id])

    read = %{
      start: sentinel <> "start",
      exit: ~r/^#{sentinel}(\d+)$/,
      deadline: started + min(timeout, @start_timeout_ms)
    }

    result = WorktreeSetup.read_script(key, read, fn _change -> :ok end)
    :timer.cancel(timer)
    late? = System.monotonic_time(:millisecond) - started >= timeout

    case result do
      {0, _tail} ->
        Terminal.close(%{"threadId" => thread_id, "terminalId" => id})

      # The shell may still say how the action ended as it is stopped.
      {code, _tail} when is_integer(code) and not late? ->
        Terminal.close(%{"threadId" => thread_id, "terminalId" => id})
        failed(thread_id, script, "it exited with #{code}")

      :not_started ->
        stop(thread_id, id)
        failed(thread_id, script, "it did not start")

      _ ->
        stop(thread_id, id)
        ended = if late?, do: "after #{div(timeout, 1000)} seconds", else: "before it ended"
        failed(thread_id, script, "it was stopped #{ended}")
    end
  end

  defp await({:failed, thread_id, reason}, script), do: failed(thread_id, script, reason)
  defp await(:ran, _script), do: :ok

  defp failed(thread_id, script, reason) do
    Logger.warning(
      "thread #{thread_id} settled, but its action #{inspect(script["name"])} failed: #{reason}"
    )
  end

  @doc "Ends a terminal and everything it started; its output can still be read."
  def stop(thread_id, id, close \\ &Terminal.close/1) do
    LocalServers.Stop.started_in(thread_id, id)
    close.(%{"threadId" => thread_id, "terminalId" => id})
    # What its shell started again meanwhile.
    LocalServers.Stop.left_by(thread_id, id)
    :ok
  end

  defp delete(terminal), do: Terminal.close(Map.put(terminal, "deleteHistory", true))
end
