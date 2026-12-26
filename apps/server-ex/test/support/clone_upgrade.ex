defmodule HalC2.Test.CloneUpgrade do
  @moduledoc """
  The release upgrade that gave clones their stall timers (`HalC2.ProjectClones`), done to
  the running server: it is left the state the version before it kept, and updated from
  there as a release handler updates a server in place.
  """

  alias HalC2.ProjectClones

  # All that version kept of a clone, and showed of it.
  @run [:url, :dest, :real, :worker, :git, :removing, :waiters]
  @shown ~w(projectId remoteUrl destinationPath repository phase stage percent detail error
            startedAt endedAt sequence)

  @doc "Upgrades the server from `before` of its state, by default the same clones as that version kept them."
  def run(before \\ &before/1) do
    :ok = :sys.suspend(ProjectClones)
    :sys.replace_state(ProjectClones, before)
    changed = :sys.change_code(ProjectClones, ProjectClones, nil, [])
    :ok = :sys.resume(ProjectClones)
    changed
  end

  defp before(state) do
    for {_id, %{stall: timer}} <- state.runs, timer != nil, do: :erlang.cancel_timer(timer)

    %{
      clones: Map.new(state.clones, fn {id, clone} -> {id, Map.take(clone, @shown)} end),
      runs: Map.new(state.runs, fn {id, run} -> {id, Map.take(run, @run)} end),
      watchers: state.watchers,
      sequence: state.sequence
    }
  end
end
