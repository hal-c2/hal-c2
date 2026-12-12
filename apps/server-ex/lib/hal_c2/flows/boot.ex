defmodule HalC2.Flows.Boot do
  @moduledoc """
  A step `HalC2.Flows.Supervisor` takes each time its children start, the first time
  and after every restart of them: `:settle` fails the runs nothing runs any more, before
  any `HalC2.Flows.Live` starts; `:start` starts the flows that are on. Each then stays,
  idle, so the supervisor takes it again when it restarts the rest.

  The first `:settle` under a supervisor ends runs the MC's last stop cut off, and says
  so; a later one, runs its restarted children cut off.
  """

  use GenServer
  require Logger

  @restarted "The MC's flows restarted during this run."

  def child_spec(step),
    do: %{id: {__MODULE__, step}, start: {GenServer, :start_link, [__MODULE__, step]}}

  @impl true
  def init(:settle) do
    started = {__MODULE__, :started, supervisor()}

    if :persistent_term.get(started, false) do
      HalC2.Flows.fail_cut_off(@restarted)
    else
      HalC2.Flows.fail_cut_off()
      :persistent_term.put(started, true)
    end

    {:ok, :settle, :hibernate}
  end

  def init(:start), do: {:ok, :start, {:continue, :start}}

  @impl true
  def handle_continue(:start, step) do
    # A flow that fails to start must not take the others down with it.
    try do
      HalC2.Flows.boot()
    rescue
      error -> Logger.error("Flows did not all start: " <> Exception.message(error))
    catch
      :exit, reason -> Logger.error("Flows did not all start: #{inspect(reason, limit: 5)}")
    end

    {:noreply, step, :hibernate}
  end

  # One key per run of the supervisor, put once: `$ancestors` names it first, by its
  # registered name when it has one.
  defp supervisor do
    case hd(Process.get(:"$ancestors")) do
      name when is_atom(name) -> Process.whereis(name)
      pid -> pid
    end
  end
end
