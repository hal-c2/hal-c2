defmodule HalC2.Vcs.Refreshes do
  @moduledoc """
  The reads `vcs.refreshStatus` makes, shared per checkout (upstream #24478, #27103):
  one runs at a time, and everyone who asks while it runs shares the one that follows
  it. A read already running may have looked at the checkout before the caller changed
  it, so nobody is answered from one that began before they asked.

  A read goes on when a caller leaves, for the others and for the checkout's watchers.
  One that stops without an answer tells all of its callers so. A checkout is held here
  only while a read of it runs.

  Without this server running (a test that starts only part of an MC) each caller reads
  for itself.
  """

  use GenServer

  @doc """
  The status of `cwd` from a read that begins after this call, as `Vcs.read_refreshed/1`
  gives it, or `{:stopped, detail}` when that read ended without an answer.
  """
  def read(cwd) do
    if server = GenServer.whereis(__MODULE__) do
      try do
        GenServer.call(server, {:read, cwd}, :infinity)
      catch
        :exit, {reason, _call} -> {:stopped, stopped(reason)}
      end
    else
      HalC2.Vcs.read_refreshed(cwd)
    end
  end

  @doc "Option: `:read` (`fn cwd -> result end`), in place of `Vcs.read_refreshed/1`."
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # reads: cwd => %{ref: the running read's monitor, waiters: its callers, next: those of
  # the read that follows it}.
  @impl true
  def init(opts) do
    {:ok, %{read: opts[:read] || (&HalC2.Vcs.read_refreshed/1), reads: %{}}}
  end

  @impl true
  def handle_call({:read, cwd}, from, state) do
    case state.reads do
      %{^cwd => _running} -> {:noreply, update_in(state.reads[cwd].next, &[from | &1])}
      _ -> {:noreply, start(state, cwd, [from])}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Enum.find(state.reads, fn {_cwd, read} -> read.ref == ref end) do
      {cwd, %{waiters: waiters, next: next}} ->
        result =
          case reason do
            {:read, result} -> result
            other -> {:stopped, stopped(other)}
          end

        for from <- waiters, do: GenServer.reply(from, result)
        state = %{state | reads: Map.delete(state.reads, cwd)}
        {:noreply, if(next == [], do: state, else: start(state, cwd, next))}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp start(state, cwd, waiters) do
    read = state.read
    {_pid, ref} = spawn_monitor(fn -> exit({:read, read.(cwd)}) end)
    put_in(state.reads[cwd], %{ref: ref, waiters: waiters, next: []})
  end

  defp stopped({error, stack}) when is_list(stack) do
    "the status read failed: #{Exception.message(Exception.normalize(:error, error, stack))}"
  end

  defp stopped(reason), do: "the status read stopped: #{inspect(reason)}"
end
