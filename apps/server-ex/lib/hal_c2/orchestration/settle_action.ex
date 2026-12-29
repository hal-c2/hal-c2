defmodule HalC2.Orchestration.SettleAction do
  @moduledoc """
  What a project's actions do when a thread settles, by the user or by itself
  (`HalC2.Orchestration.thread_settled/2`): terminals opened for an action with
  `stopOnSettle` are stopped with what they started, then the action with `runOnSettle`
  runs in the thread's worktree, once each time the thread settles.

  The action runs under the setup script's rules (`HalC2.WorktreeSetup.project_script/3`),
  and only in a linked worktree no unsettled thread shares: never in a main checkout.
  Both are asked again by its terminal, right before the shell starts.

  Its terminal's id is made from when the thread settled, and its scrollback is on disk
  before the shell starts, so that file says the action already ran, after an MC restart
  too: one cut off by a crash does not run again. Storage cleanup keeps the worktree while
  the action is about to start (`pending?/1`) and while its terminal is open, so that is
  closed as the action ends, or `:settle_action_timeout` after it started.
  """

  require Logger

  alias HalC2.Orchestration.SideChat
  alias HalC2.StreamState
  alias HalC2.Terminal
  alias HalC2.WorkspaceLease
  alias HalC2.WorktreeSetup

  @timeout_ms 30 * 60_000
  @start_timeout_ms 60_000
  @terminal ~r/\Asettle-[0-9a-f]{12}\z/

  @doc """
  Starts it for a thread that settled at `at`. `settled?` says whether that settlement
  still stands: not once the thread was unsettled, settled again since or not.
  """
  @spec run(String.t(), String.t(), (-> boolean)) :: :ok
  def run(thread_id, at, settled?) do
    HalC2.Streams.Tasks.start(fn ->
      # Settled twice at once, the second finds the first one's terminal.
      {:settle_action, thread_id}
      |> WorkspaceLease.with_lease(fn ->
        own = terminal_id(at)

        # An earlier settlement's action is one of them, unless the user took its terminal.
        for {id, launch} <- Terminal.stopping_on_settle(thread_id),
            id != own and settled?.(),
            do: Terminal.close_launch(terminal(thread_id, id), launch, :all)

        if settled?.(), do: act(thread_id, own, settled?), else: :none
      end)
      |> await()
    end)

    :ok
  end

  @doc "Whether the action of a thread that settled may be about to start."
  @spec pending?(String.t()) :: boolean
  def pending?(thread_id), do: WorkspaceLease.held?({:settle_action, thread_id})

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

  # A subagent works in the worktree of the thread that started it, which settles too, and
  # a side chat in its parent's.
  defp parents?(thread, path) do
    with true <- beside?(thread),
         {"thread", %{"worktreePath" => parents}} when is_binary(parents) <-
           HalC2.Shell.row(node(), thread["lineage"]["parentThreadId"]) do
      real(parents) == real(path)
    else
      _ -> false
    end
  end

  defp beside?(thread),
    do:
      get_in(thread, ["lineage", "relationshipToParent"]) == "subagent" or
        SideChat.side_chat?(thread)

  # Another thread may have the folder by another path, through a link.
  defp in_use?(thread_id, path) do
    path = real(path)

    [mc: :local, kind: "thread", present: "worktreePath"]
    |> HalC2.Shell.query()
    |> Enum.any?(fn {{_mc, id}, {_kind, row}} ->
      id != thread_id and row["settledAt"] == nil and row["deletedAt"] == nil and
        row["archivedAt"] == nil and
        not beside?(row) and
        real(row["worktreePath"]) == path
    end)
  end

  defp real(path), do: with({:ok, real} <- HalC2.Paths.real(path), do: real, else: (_ -> path))

  defp act(thread_id, own, settled?) do
    thread = StreamState.get(HalC2.Streams.state(thread_id), "thread")[thread_id]

    case script(thread) do
      {:run, script, root} ->
        start(thread, own, script, root, settled?)

      {:skip, reason} ->
        Logger.info("thread #{thread_id} settled: #{reason}")
        :none

      :none ->
        :none
    end
  end

  defp start(%{"id" => thread_id, "worktreePath" => path} = thread, own, script, root, settled?) do
    {:ok, %{"terminalIds" => ids}} = Terminal.list(%{"threadId" => thread_id})
    [shell | _] = Terminal.shell() || [nil]

    cond do
      # It already ran for this settlement.
      own in ids ->
        :none

      shell == nil or Terminal.shell_name(shell) == "cmd" ->
        {:failed, thread_id, script, "there is no shell that can run it"}

      true ->
        # One tab for the action, not one for each time the thread settled.
        for old <- ids -- Terminal.running(thread_id),
            old =~ @terminal,
            do: Terminal.delete_scrollback(thread_id, old)

        sentinel = "__hal_c2_settle_#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}_"

        input =
          Map.merge(terminal(thread_id, own), %{
            "cwd" => path,
            "command" => WorktreeSetup.wrap_script(script["command"], shell, sentinel),
            "env" =>
              Map.merge(
                %{"NO_COLOR" => "1", "FORCE_COLOR" => "0"},
                WorktreeSetup.script_env(root, path)
              ),
            # The next settlement stops it, if it still runs then.
            "stopOnSettle" => true
          })

        wanted? = fn ->
          settled?.() and script(thread) == {:run, script, root} and
            recorded?(thread_id, own, script)
        end

        case Terminal.attach_if(input, self(), wanted?) do
          {:ok, %{"status" => "running"}, launch} ->
            {:started, terminal(thread_id, own), launch, sentinel, script}

          :unwanted ->
            :none

          _ ->
            {:failed, thread_id, script, "its terminal did not start"}
        end
    end
  end

  # Without the record it could run again for the same settlement, so it does not run.
  defp recorded?(thread_id, id, script) do
    Terminal.put_scrollback(thread_id, id, "")
    true
  rescue
    error ->
      failed(thread_id, script, "that it ran could not be saved: #{Exception.message(error)}")
      false
  end

  defp terminal(thread_id, id), do: %{"threadId" => thread_id, "terminalId" => id}

  defp terminal_id(settled_at) do
    <<hash::binary-size(6), _::binary>> = :crypto.hash(:sha256, to_string(settled_at))
    "settle-" <> Base.encode16(hash, case: :lower)
  end

  # Each close is of the shell that ran the action: one the user started in its terminal
  # since is theirs.
  defp await({:started, %{"threadId" => thread_id} = terminal, launch, sentinel, script}) do
    timeout = Application.get_env(:hal_c2, :settle_action_timeout, @timeout_ms)
    started = System.monotonic_time(:millisecond)
    # Apart from this process, so a hanging action ends even if this one does not see it.
    {:ok, timer} = :timer.apply_after(timeout, Terminal, :close_launch, [terminal, launch, :all])

    read = %{
      start: sentinel <> "start",
      exit: ~r/^#{sentinel}(\d+)$/,
      deadline: started + min(timeout, @start_timeout_ms)
    }

    result = WorktreeSetup.read_script({thread_id, terminal["terminalId"]}, read, fn _ -> :ok end)
    :timer.cancel(timer)
    late? = System.monotonic_time(:millisecond) - started >= timeout

    case result do
      {0, _tail} ->
        Terminal.close_launch(terminal, launch)

      # The shell may still say how the action ended as it is stopped.
      {code, _tail} when is_integer(code) and not late? ->
        Terminal.close_launch(terminal, launch)
        failed(thread_id, script, "it exited with #{code}")

      :not_started ->
        Terminal.close_launch(terminal, launch, :all)
        failed(thread_id, script, "it did not start")

      _ ->
        Terminal.close_launch(terminal, launch, :all)
        ended = if late?, do: "after #{div(timeout, 1000)} seconds", else: "before it ended"
        failed(thread_id, script, "it was stopped #{ended}")
    end
  end

  defp await({:failed, thread_id, script, reason}), do: failed(thread_id, script, reason)
  defp await(:none), do: :ok

  defp failed(thread_id, script, reason) do
    Logger.warning(
      "thread #{thread_id} settled, but its action #{inspect(script["name"])} failed: #{reason}"
    )
  end
end
