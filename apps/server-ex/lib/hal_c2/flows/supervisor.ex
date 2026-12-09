defmodule HalC2.Flows.Supervisor do
  @moduledoc """
  The flows' processes: each flow's `HalC2.Flows.Live`, the tasks their runs run in,
  and the registries that find them, their triggers and the keys their locks hold
  (`HalC2.Flows.Nodes.Lock`).

  Starting, it first ends the runs a stop cut off (`HalC2.Flows.fail_cut_off/1`), so no
  run shows as going that nothing runs; then `HalC2.Flows.boot/0` starts the flows that
  are on. Its children restart together, and do both again as they do
  (`HalC2.Flows.Boot`): the runs they ran end failed, and the flows that are on start.
  """

  use Supervisor

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    HalC2.Flows.fail_cut_off()

    children = [
      {Registry, keys: :unique, name: HalC2.Flows.Registry},
      {Registry, keys: :duplicate, name: HalC2.Flows.Triggers},
      {Registry, keys: :unique, name: HalC2.Flows.Locks},
      {Task.Supervisor, name: HalC2.Flows.Tasks},
      HalC2.Flows.GitHubPoll,
      {HalC2.Flows.Boot, :settle},
      {DynamicSupervisor, name: HalC2.Flows.Lives, strategy: :one_for_one},
      {HalC2.Flows.Boot, :start}
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end
end
