defmodule HalC2.Test.StreamsRegistry do
  @moduledoc """
  Crashes `HalC2.Streams.Registry` and returns once `HalC2.Streams` has restarted it,
  as a test's receipt that the streams are back (hal-c2/hal-c2#2123).
  """

  import ExUnit.Assertions

  @doc """
  Kills the registry. `HalC2.Streams` is held until the registry and its named
  partitions are gone, so it restarts the registry at the first try, and answers
  `which_children/1` only after.
  """
  def crash! do
    registry = Process.whereis(HalC2.Streams.Registry)
    partitions = for {_, pid, _, _} <- Supervisor.which_children(registry), do: pid
    gone = for pid <- [registry | partitions], do: {Process.monitor(pid), pid}

    :ok = :sys.suspend(HalC2.Streams)
    Process.exit(registry, :kill)
    for {ref, pid} <- gone, do: assert_receive({:DOWN, ^ref, :process, ^pid, _}, 5_000)
    :ok = :sys.resume(HalC2.Streams)

    assert {_, restarted, _, _} =
             HalC2.Streams
             |> Supervisor.which_children()
             |> List.keyfind(HalC2.Streams.Registry, 0)

    assert is_pid(restarted) and restarted != registry
    :ok
  end
end
