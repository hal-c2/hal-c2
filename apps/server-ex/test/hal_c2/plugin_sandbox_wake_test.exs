defmodule HalC2.PluginSandboxWakeTest do
  # `Sandbox.wake/1`, which listing the plugins sends a sandbox whose boot failed: a
  # machine that keeps refusing is probed at most once a minute and said once. No
  # bubblewrap: the command stands for the probe, and the clock is the test's.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias HalC2.Plugins.Sandbox

  @refusal "bubblewrap may not create user namespaces here"

  # A sandbox whose every start is refused, counting the starts, on a clock the test moves.
  defp refused_sandbox do
    test = self()
    clock = :atomics.new(1, signed: true)

    command = fn ->
      send(test, :probed)
      {:error, @refusal}
    end

    pid =
      start_supervised!(
        {Sandbox,
         {"probe", "unused",
          [
            name: nil,
            command: command,
            boot: true,
            notify: test,
            now: fn -> :atomics.get(clock, 1) end
          ]}}
      )

    # The boot at start, its receipt.
    assert_receive {:sandbox_down, "probe", "probe's sandbox cannot start: " <> @refusal}
    assert_received :probed
    {pid, clock}
  end

  # What listing the plugins sends, settled: the cast is handled before `:sys` answers.
  defp wake(pid) do
    :ok = Sandbox.wake(pid)
    :sys.get_state(pid)
  end

  test "two listings within a minute probe a refused sandbox once, and one after it again" do
    {pid, clock} = refused_sandbox()

    wake(pid)
    wake(pid)
    assert_received :probed
    refute_received :probed

    :atomics.add(clock, 1, 59_999)
    wake(pid)
    refute_received :probed

    :atomics.add(clock, 1, 1)
    wake(pid)
    assert_received :probed
  end

  test "a refusal said once is not logged or told again while its reason stays" do
    {pid, clock} = refused_sandbox()

    log =
      capture_log(fn ->
        :atomics.add(clock, 1, 60_000)
        wake(pid)
        assert {:error, _} = Sandbox.call(pid, "M", "f", [])
      end)

    assert_received :probed
    assert_received :probed
    refute log =~ @refusal
    refute_received {:sandbox_down, _, _}
  end
end
