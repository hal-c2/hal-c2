defmodule HalC2.Acp.OpenCodeWorkspace do
  @moduledoc """
  The commands and skills OpenCode offers in one folder, read from a throwaway session
  there when a client opens the composer's lists in it.

  OpenCode answers `session/new` once it has loaded the folder, its scan for skills
  included, and lists what it found right after. So the read waits for that list, and one
  that does not come in time is an error, never an empty list. OpenCode does not say which
  of the names are skills: they are all commands, and `/name` runs either.

  Loading a folder runs the project's plugins and MCP servers, so it happens in the
  project's agent sandbox when it has one, and without the project's configuration when it
  is not trusted.
  """

  require Logger

  alias HalC2.Acp.OpenCode
  alias HalC2.JsonRpc.Connection

  @timeout 20_000

  # OpenCode 1's switch for keeping its sessions in memory. In a sandbox its server, the
  # only way to delete one, is out of the MC's reach.
  @unstored {"OPENCODE_DB", ":memory:"}

  @doc "Instance `id`'s snapshots (`refresh/2`), each with its `cwd`."
  @spec all(String.t()) :: [map]
  def all(id) do
    for {cwd, snapshot} <- :persistent_term.get({HalC2.Acp, id, :workspaces}, %{}),
        do: Map.put(snapshot, "cwd", cwd)
  end

  @doc """
  Reads what OpenCode offers in `cwd` and keeps it as that folder's snapshot on instance
  `id`'s entry. A read that fails keeps the snapshot the folder had, and so does one that
  a later read has overtaken.
  """
  @spec refresh(String.t(), String.t()) :: :ok | {:error, String.t()}
  def refresh(id, cwd) do
    read = HalC2.Acp.workspace_read(id)

    with {:ok, commands, trusted} <- listed(id, cwd),
         :ok <- if(trusted and not trusted?(cwd), do: :distrusted, else: :ok),
         {slash, skills} = HalC2.Acp.commands_and_skills(commands),
         snapshot = %{
           "checkedAt" => HalC2.Orchestration.Entities.now(),
           "slashCommands" => slash,
           "skills" => skills
         },
         :ok <- HalC2.Acp.put_workspace(id, cwd, snapshot, read) do
      HalC2.Settings.notify_providers()
      :ok
    else
      :superseded ->
        :ok

      :dropped ->
        {:error, "The instance was removed while its skills were read."}

      :distrusted ->
        {:error, "The project is no longer trusted: its skills and commands were not kept."}

      {:uncontained, reason} ->
        {:error, reason}

      :error ->
        {:error, "Failed to read OpenCode's skills and commands for '#{cwd}'"}
    end
  end

  # In a process of its own: an agent that dies takes that one with it, and what the agent
  # still sends goes there. It answers before it removes its session, with whether it read
  # the project as a trusted one. The alias drops an answer that comes after the wait.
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
        {^reply, answer} -> answer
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

    # Outside a turn, so the read asks for the project's sandbox itself.
    case HalC2.AgentSandbox.for_turn(%{
           project_id: HalC2.Projects.at(cwd),
           cwd: cwd,
           ids: %{instance: id, thread: nil}
         }) do
      nil -> read(id, cwd, nil, deadline, timeout, answer)
      {:ok, spec} -> read(id, cwd, spec, deadline, timeout, answer)
      {:error, reason} -> answer.({:uncontained, reason})
    end
  end

  defp read(id, cwd, contain, deadline, timeout, answer) do
    # What the start that worked was like, for the answer and `delete/4`.
    launch = fn command, env ->
      {command, env, server} = OpenCode.serve(command, env)
      trusted = trusted?(cwd)
      stored = contain == nil or server == nil
      Process.put(__MODULE__, %{server: server, trusted: trusted, stored: stored})
      env = if trusted, do: env, else: OpenCode.without_project_config(env)
      {command, if(stored, do: env, else: env ++ [@unstored])}
    end

    HalC2.Acp.with_agent(
      id,
      cwd,
      fn conn, init ->
        params = %{"cwd" => cwd, "mcpServers" => []}

        with {:ok, %{"sessionId" => session}} <-
               Connection.call(conn, "session/new", params, left(deadline)) do
          %{trusted: trusted, stored: stored} = started = Process.get(__MODULE__)

          with {:ok, commands} <- commands(conn, session, deadline),
               do: answer.({:ok, commands, trusted})

          with true <- stored,
               {:error, reason} <- delete(conn, init, started.server, session) do
            Logger.warning(
              "The session OpenCode's commands in #{cwd} were read from stays among the " <>
                "project's own. #{reason}"
            )
          end
        end
      end,
      nil,
      initialize_timeout: timeout,
      launch: launch,
      contain: contain
    )
  end

  # An untrusted project's own configuration is not loaded, as for a thread there.
  defp trusted?(cwd), do: HalC2.Projects.trusted?(HalC2.Projects.at(cwd))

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
    if is_map(get_in(init, ["agentCapabilities", "sessionCapabilities", "delete"])) do
      case Connection.call(conn, "session/delete", %{"sessionId" => session}, 5_000) do
        {:ok, _} -> :ok
        {:error, %{"message" => message}} when is_binary(message) -> undeleted(message)
        {:error, reason} -> undeleted(inspect(reason))
      end
    else
      OpenCode.delete(server, session)
    end
  catch
    :exit, reason -> undeleted(inspect(reason))
  end

  defp undeleted(why), do: {:error, "OpenCode could not delete the session: #{why}"}

  defp left(deadline), do: max(deadline - now(), 0)
  defp now, do: System.monotonic_time(:millisecond)
end
