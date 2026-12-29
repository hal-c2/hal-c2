defmodule HalC2.SkillScans do
  @moduledoc """
  The scans of a folder's skills that composers ask for (`server.refreshProviders`
  with a `cwd`), one at a time per instance and folder (upstream #24899): everyone who
  asks while one runs gets its answer. A scan runs apart from its callers, so it
  finishes when the client that started it leaves, and its answer is not kept: the
  next caller scans again. A check for provider updates is shared the same way
  (`HalC2.Environment.refresh_providers/1`), under a key of its own.

  Without this server running (a test that starts only part of an MC) each caller
  scans for itself.
  """

  use GenServer

  @doc """
  What `scan` returns for `key`, or what the scan of `key` already running returns.
  `{:stopped, detail}` when that scan ended without an answer.
  """
  def run(key, scan) do
    if server = GenServer.whereis(__MODULE__) do
      try do
        GenServer.call(server, {:run, key, scan}, :infinity)
      catch
        :exit, {reason, _call} -> {:stopped, stopped(reason)}
      end
    else
      scan.()
    end
  end

  @doc false
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  # key => %{ref: the running scan's monitor, waiters: its callers}
  @impl true
  def init(_), do: {:ok, %{}}

  @impl true
  def handle_call({:run, key, scan}, from, scans) do
    case scans do
      %{^key => _running} ->
        {:noreply, update_in(scans[key].waiters, &[from | &1])}

      _ ->
        {_pid, ref} = spawn_monitor(fn -> exit({:scanned, scan.()}) end)
        {:noreply, Map.put(scans, key, %{ref: ref, waiters: [from]})}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, scans) do
    case Enum.find(scans, fn {_key, running} -> running.ref == ref end) do
      {key, %{waiters: waiters}} ->
        result =
          case reason do
            {:scanned, result} -> result
            other -> {:stopped, stopped(other)}
          end

        for from <- waiters, do: GenServer.reply(from, result)
        {:noreply, Map.delete(scans, key)}

      nil ->
        {:noreply, scans}
    end
  end

  def handle_info(_other, scans), do: {:noreply, scans}

  defp stopped(reason), do: "the skill scan stopped: #{Exception.format_exit(reason)}"
end
