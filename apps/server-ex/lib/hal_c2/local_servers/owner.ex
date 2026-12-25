defmodule HalC2.LocalServers.Owner do
  @moduledoc """
  Which thread started a process, for `HalC2.LocalServers` and its stop.

  Everything the MC starts for a thread, an agent of any provider or a terminal's shell,
  gets `env/2` in its environment, which what it starts inherits. A process keeps the
  environment it was started with when its parent ends and when the MC restarts, so
  `npm run dev &` still names its thread long after the shell that ran it.

  The entry names the MC's home too: an MC run by another MC's agent, or a second one on
  the machine, may well hold the same thread, and neither may claim what the other's
  started. No evidence is no owner, never a guess.
  """

  alias HalC2.LocalServers.Host

  @name "HAL_C2_STARTED_FOR"
  # How far up a process's parents are followed.
  @climb 64

  @typedoc """
  `:agent` is the agent program itself, `:other` a process of another MC, `:none` one no
  thread started, `:unknown` one whose environment cannot be read, `:gone` one that ended
  while it was looked at.
  """
  @type t ::
          {:thread, String.t(), terminal :: String.t() | nil}
          | :agent
          | :other
          | :none
          | :unknown
          | :gone

  @type facts :: %{
          own: pos_integer,
          table: %{pos_integer => {parent :: integer, group :: integer}},
          agents: [map],
          shells: [map]
        }

  @doc "The name of the environment entry `env/2` makes."
  def name, do: @name

  @doc "The environment entry of what is started for `thread_id`, in `terminal_id` if in one."
  @spec env(String.t(), String.t() | nil) :: {String.t(), String.t()}
  def env(thread_id, terminal_id \\ nil) do
    ids = for id <- [thread_id, terminal_id], id, do: Base.url_encode64(id, padding: false)
    {@name, Enum.join([home() | ids], "/")}
  end

  @doc "What `find/2` looks processes up in, read once for all of them."
  @spec facts() :: facts
  def facts do
    host = Host.module()
    table = host.table()

    agents =
      for agent <- host.agents() do
        {_parent, group} = Map.get(table, agent.pid, {0, nil})
        Map.update(agent, :group, group, &(&1 || group))
      end

    %{own: host.own(), table: table, agents: agents, shells: host.shells()}
  end

  @doc "Who started each of `pids`."
  @spec find([pos_integer], facts) :: %{pos_integer => t}
  def find(pids, facts) do
    lines = Map.new(pids, &{&1, ancestors(&1, facts)})

    evidence =
      lines
      |> Enum.flat_map(fn {pid, line} -> [pid | line] end)
      |> Enum.uniq()
      |> Host.module().evidence()

    Map.new(lines, fn {pid, line} -> {pid, owner(pid, line, evidence, facts)} end)
  end

  @doc "The processes above `pid`, its parent first, up to this MC's own or the first one."
  @spec ancestors(pos_integer, facts) :: [pos_integer]
  def ancestors(pid, facts) do
    pid
    |> Stream.unfold(fn pid ->
      case facts.table do
        %{^pid => {parent, _group}} when parent > 1 and parent != facts.own -> {parent, parent}
        _ -> nil
      end
    end)
    |> Enum.take(@climb)
  end

  @doc "Whether `pid` belongs to an agent program: one of its own process group."
  @spec agent?(pos_integer, facts) :: boolean
  def agent?(pid, facts) do
    {_parent, group} = Map.get(facts.table, pid, {0, nil})
    Enum.any?(facts.agents, &(&1.pid == pid or (group != nil and &1.group == group)))
  end

  defp owner(pid, line, evidence, facts) do
    cond do
      pid == facts.own -> :none
      not is_map_key(facts.table, pid) -> :gone
      agent?(pid, facts) -> :agent
      true -> by_evidence(pid, line, evidence, facts)
    end
  end

  defp by_evidence(pid, line, evidence, facts) do
    case Map.get(evidence, pid, :gone) do
      :gone ->
        :gone

      {:ok, value} when is_binary(value) ->
        parse(value)

      # A program that was given a clean environment, or whose environment cannot be read:
      # its scope says whose it is, then what started it.
      seen ->
        by_scope(Host.module().scope(pid), facts) ||
          Enum.find_value(line, fn above ->
            case evidence[above] do
              {:ok, value} when is_binary(value) -> parse(value)
              _ -> nil
            end
          end) ||
          if(seen == {:ok, nil} or Host.module().scoped?(), do: :none, else: :unknown)
    end
  end

  # Every agent and terminal of this MC runs in a scope of its own where there are any.
  defp by_scope(nil, _facts), do: nil

  defp by_scope(unit, facts) do
    agent = Enum.find(facts.agents, &(&1.scope == unit))
    shell = Enum.find(facts.shells, &(&1.scope == unit))

    cond do
      agent && agent.thread -> {:thread, agent.thread, nil}
      agent -> :none
      shell -> {:thread, shell.thread, shell.terminal}
      true -> :other
    end
  end

  defp parse(value) do
    home = home()

    with [^home | ids] when length(ids) in 1..2 <- String.split(value, "/"),
         [{:ok, thread} | rest] <- Enum.map(ids, &Base.url_decode64(&1, padding: false)) do
      case rest do
        [] -> {:thread, thread, nil}
        [{:ok, terminal}] -> {:thread, thread, terminal}
        _ -> :other
      end
    else
      _ -> :other
    end
  end

  defp home do
    :crypto.hash(:sha256, Path.expand(HalC2.Paths.state_dir()))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 12)
  end
end
