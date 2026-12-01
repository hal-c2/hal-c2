defmodule HalC2.Flows.Supervisor do
  @moduledoc """
  The flows' processes: each flow's `HalC2.Flows.Live`, the tasks their runs run in,
  and the registries that find them and their triggers.

  Starting, it first ends the runs a stop cut off (`HalC2.Flows.fail_cut_off/0`), so no
  run shows as going that nothing runs; then `HalC2.Flows.boot/0` starts the flows that
  are on.
  """

  use Supervisor

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    HalC2.Flows.fail_cut_off()

    children = [
      {Registry, keys: :unique, name: HalC2.Flows.Registry},
      {Registry, keys: :duplicate, name: HalC2.Flows.Triggers},
      {Task.Supervisor, name: HalC2.Flows.Tasks},
      {DynamicSupervisor, name: HalC2.Flows.Lives, strategy: :one_for_one},
      Supervisor.child_spec({Task, &HalC2.Flows.boot/0}, id: :boot, restart: :temporary)
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end
end
