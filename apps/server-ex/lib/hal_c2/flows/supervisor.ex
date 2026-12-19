defmodule HalC2.Flows.Supervisor do
  @moduledoc """
  The flows' processes: each flow's `HalC2.Flows.Live`, the tasks their runs run in,
  and the registries that find them, their triggers and the keys their locks hold
  (`HalC2.Flows.Nodes.Lock`).

  Its children start with two steps (`HalC2.Flows.Boot`): the runs nothing runs any
  more end failed, so none shows as going, and then the flows that are on start. They
  restart together and take both steps again.

  `init/1` only names the children: an upgrade in place calls it again from
  `code_change/3` while the release handler holds the streams suspended, and a write
  to a flow's stream from there waits on them until the upgrade times out.
  """

  use Supervisor

  def start_link(opts) do
    HalC2.Flows.Boot.first_start()
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    children = [
      {Registry, keys: :unique, name: HalC2.Flows.Registry},
      {Registry, keys: :duplicate, name: HalC2.Flows.Triggers},
      {Registry, keys: :unique, name: HalC2.Flows.Locks},
      {Task.Supervisor, name: HalC2.Flows.Tasks},
      HalC2.Flows.Coordinator,
      HalC2.Flows.GitHubPoll,
      {HalC2.Flows.Boot, :settle},
      {DynamicSupervisor, name: HalC2.Flows.Lives, strategy: :one_for_one},
      {HalC2.Flows.Boot, :start}
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end
end
