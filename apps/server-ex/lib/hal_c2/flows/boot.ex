defmodule HalC2.Flows.Boot do
  @moduledoc """
  A step `HalC2.Flows.Supervisor` takes each time its children start, the first time
  and after every restart of them: `:settle` fails the runs nothing runs any more, before
  any `HalC2.Flows.Live` starts; `:start` starts the flows that are on. Each then stays,
  idle, so the supervisor takes it again when it restarts the rest.
  """

  use GenServer
  require Logger

  @restarted "The MC's flows restarted during this run."

  def child_spec(step),
    do: %{id: {__MODULE__, step}, start: {GenServer, :start_link, [__MODULE__, step]}}

  @impl true
  def init(:settle) do
    HalC2.Flows.fail_cut_off(@restarted)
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
end
