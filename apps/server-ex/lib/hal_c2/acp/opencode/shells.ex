defmodule HalC2.Acp.OpenCode.Shells do
  @moduledoc """
  The shell commands OpenCode 2 runs in the background. Over ACP it says that one was left
  running, with its shell id and process id, and nothing after that: neither that it ended
  nor with which exit code. It tells its own agent, in a reply ACP does not carry either.

  So the MC looks for the process itself (`HalC2.LocalServers.Host`), on one timer for all
  of a thread's commands. Only a process under the thread's own OpenCode is followed: the
  id of one in a sandbox names another process here, or none.
  """

  alias HalC2.LocalServers.Host

  defstruct running: %{}, timer: nil

  @typedoc "A command by when its process started, and whether the agent waits on it."
  @type shell :: %{pid: pos_integer, started: String.t(), awaited: boolean}
  @type t :: %__MODULE__{running: %{String.t() => shell}, timer: reference | nil}

  # Processes between OpenCode and the command: its server, and a wrapper or two.
  @depth 16

  @doc "The command a tool call's result says it left running, as `{shell id, process id}`."
  @spec launched(map) :: {String.t(), pos_integer} | nil
  def launched(%{
        "status" => "completed",
        "rawOutput" => %{
          "metadata" => %{"status" => "running", "shellID" => shell, "pid" => pid}
        }
      })
      when is_binary(shell) and is_integer(pid) and pid > 1,
      do: {shell, pid}

  def launched(_call), do: nil

  @doc """
  Follows the command `launched/1` read, of the OpenCode running as `agent`. `:error` for one
  that has ended already, or is no process of that agent's.
  """
  @spec follow(t, {String.t(), pos_integer}, pos_integer | nil) :: {:ok, t} | :error
  def follow(_shells, _launched, nil), do: :error

  def follow(shells, {shell, pid}, agent) do
    host = Host.module()

    with %{^pid => started} <- host.started([pid]),
         true <- under?(host.table(), pid, agent, @depth) do
      entry = %{pid: pid, started: started, awaited: false}
      {:ok, put_in(shells.running[shell], entry)}
    else
      _ -> :error
    end
  end

  defp under?(_table, agent, agent, _depth), do: true
  defp under?(_table, _pid, _agent, 0), do: false

  defp under?(table, pid, agent, depth) do
    case table do
      %{^pid => {parent, _group}} -> under?(table, parent, agent, depth - 1)
      _ -> false
    end
  end

  @doc "Marks the commands among `ids` as awaited, or not. Answers which of them run."
  @spec await(t, [String.t()], boolean) :: {[String.t()], t}
  def await(shells, ids, awaited) do
    matched = ids |> Enum.uniq() |> Enum.filter(&is_map_key(shells.running, &1))
    running = Enum.reduce(matched, shells.running, &put_in(&2[&1].awaited, awaited))
    {matched, %{shells | running: running}}
  end

  @doc """
  Looks at the processes: the commands that ended since, each with whether it was awaited.
  A look that finds not even the MC could not tell, and ends none.
  """
  @spec look(t) :: {[{String.t(), boolean}], t}
  def look(%{running: running} = shells) when running == %{}, do: {[], shells}

  def look(shells) do
    host = Host.module()
    own = host.own()
    started = host.started([own | Enum.map(shells.running, fn {_, shell} -> shell.pid end)])

    if is_map_key(started, own) do
      {running, ended} =
        Map.split_with(shells.running, fn {_, s} -> started[s.pid] == s.started end)

      {ended |> Enum.sort() |> Enum.map(fn {id, s} -> {id, s.awaited} end),
       %{shells | running: running}}
    else
      {[], shells}
    end
  end
end
