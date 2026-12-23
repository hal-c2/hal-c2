defmodule HalC2.Acp.OpenCodeWorkspace do
  @moduledoc """
  The commands and skills OpenCode offers in one folder, read from a throwaway session
  there when a client opens the composer's lists in it.

  OpenCode answers `session/new` once it has loaded the folder, its scan for skills
  included, and lists what it found right after. So the read waits for that list, and one
  that does not come in time is an error, never an empty list. OpenCode does not say which
  of the names are skills: they are all commands, and `/name` runs either.
  """

  alias HalC2.Acp.OpenCode
  alias HalC2.JsonRpc.Connection

  @timeout 20_000

  @doc "Instance `id`'s snapshots (`refresh/2`), each with its `cwd`."
  @spec all(String.t()) :: [map]
  def all(id) do
    for {cwd, snapshot} <- :persistent_term.get({HalC2.Acp, id, :workspaces}, %{}),
        do: Map.put(snapshot, "cwd", cwd)
  end

  @doc """
  Reads what OpenCode offers in `cwd` and keeps it as that folder's snapshot on instance
  `id`'s entry. A read that fails keeps the snapshot the folder had.
  """
  @spec refresh(String.t(), String.t()) :: :ok | {:error, String.t()}
  def refresh(id, cwd) do
    epoch = HalC2.Acp.workspaces_epoch(id)

    with {:ok, commands} <- listed(id, cwd),
         {slash, skills} = HalC2.Acp.commands_and_skills(commands),
         snapshot = %{
           "checkedAt" => HalC2.Orchestration.Entities.now(),
           "slashCommands" => slash,
           "skills" => skills
         },
         :ok <- HalC2.Acp.put_workspace(id, cwd, snapshot, epoch) do
      HalC2.Settings.notify_providers()
      :ok
    else
      :dropped -> {:error, "The instance was removed while its skills were read."}
      _ -> {:error, "Failed to read OpenCode's skills and commands for '#{cwd}'"}
    end
  end

  # In a process of its own: an agent that dies takes that one with it, and what the agent
  # still sends goes there. It answers before it removes its session. The alias drops an
  # answer that comes after the wait.
  defp listed(id, cwd) do
    timeout = Application.get_env(:hal_c2, :opencode_workspace_timeout_ms, @timeout)
    reply = Process.alias([:reply])

    {_pid, monitor} =
      spawn_monitor(fn ->
        Process.flag(:trap_exit, true)
        read(id, cwd, timeout, &send(reply, {reply, &1}))
      end)

    result =
      receive do
        {^reply, commands} -> {:ok, commands}
        {:DOWN, ^monitor, :process, _pid, _reason} -> :error
      after
        timeout + 1_000 -> :error
      end

    Process.unalias(reply)
    Process.demonitor(monitor, [:flush])
    result
  end

  defp read(id, cwd, timeout, answer) do
    deadline = now() + timeout
    # A server of its own, for `delete/4`.
    launch = fn command, env ->
      {command, env, server} = OpenCode.serve(command, env)
      Process.put(__MODULE__, server)
      {command, project_config(env, cwd)}
    end

    HalC2.Acp.with_agent(
      id,
      cwd,
      fn conn, init ->
        params = %{"cwd" => cwd, "mcpServers" => []}

        with {:ok, %{"sessionId" => session}} <-
               Connection.call(conn, "session/new", params, left(deadline)) do
          with {:ok, commands} <- commands(conn, session, deadline), do: answer.(commands)
          delete(conn, init, Process.get(__MODULE__), session)
        end
      end,
      nil,
      initialize_timeout: timeout,
      launch: launch
    )
  end

  # An untrusted project's own configuration is not loaded, as for a thread there.
  defp project_config(env, cwd) do
    if HalC2.Projects.trusted?(HalC2.Projects.at(cwd)),
      do: env,
      else: OpenCode.without_project_config(env)
  end

  defp commands(conn, session, deadline) do
    receive do
      {:json_rpc, ^conn,
       {:notification, "session/update",
        %{
          "sessionId" => ^session,
          "update" => %{
            "sessionUpdate" => "available_commands_update",
            "availableCommands" => commands
          }
        }}}
      when is_list(commands) ->
        {:ok, commands}

      {:EXIT, ^conn, reason} ->
        {:error, reason}
    after
      left(deadline) -> {:error, :timeout}
    end
  end

  # The session was only asked for its list, so it is not left among the project's own.
  # OpenCode 1 deletes one through its server only.
  defp delete(conn, init, server, session) do
    if is_map(get_in(init, ["agentCapabilities", "sessionCapabilities", "delete"])),
      do: Connection.call(conn, "session/delete", %{"sessionId" => session}, 5_000),
      else: OpenCode.delete(server, session)
  end

  defp left(deadline), do: max(deadline - now(), 0)
  defp now, do: System.monotonic_time(:millisecond)
end
