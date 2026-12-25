defmodule HalC2.CaseTeardownPropTest do
  @moduledoc """
  What every property case leaves behind (`HalC2.Prop.stop_services/0` and `explain/2`):
  no durable program of its scratch home, whether the case passed or raised, even one
  whose session was killed or stopped while the MC was leaving (#3832).
  """

  use ExUnit.Case, async: false

  alias HalC2.Orchestration.Recovery
  alias HalC2.Subprocess
  alias HalC2.Subprocess.{Durable, Orphans}

  setup do
    on_exit(fn -> Recovery.leaving(false) end)
  end

  for how <- [:killed, :leaving] do
    test "a case that passes ends a program its session (#{how}) left" do
      {dir, pid} = left(unquote(how))
      HalC2.Prop.stop_services()
      assert_ended(dir, pid)
    end

    test "a case that raises ends a program its session (#{how}) left" do
      test = self()

      HalC2.Prop.explain(
        fn ->
          send(test, {:left, left(unquote(how))})
          raise "the case failed"
        end,
        fn -> %{} end
      )

      assert_received {:left, {dir, pid}}
      assert_ended(dir, pid)
    end
  end

  # A program whose session is gone, still running: `{its dir, its pid}`.
  defp left(how) do
    HalC2.Prop.scratch_home("case-teardown")
    HalC2.Prop.put_env(:durable_programs, true)
    HalC2.Prop.put_env(:durable_look_seconds, 1)
    test = self()

    session =
      spawn(fn ->
        {:ok, sub} = Subprocess.start(["sleep", "30"], durable: "t1")
        send(test, {:started, sub.durable.dir, Subprocess.os_pid(sub)})

        receive do
          :stop -> Subprocess.stop(sub)
        after
          10_000 -> :ok
        end
      end)

    ref = Process.monitor(session)
    assert_receive {:started, dir, pid}, 5_000

    case how do
      :killed ->
        Process.exit(session, :kill)

      :leaving ->
        Recovery.leaving(true)
        send(session, :stop)
    end

    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    assert Durable.running?(dir)
    {dir, pid}
  end

  defp assert_ended(dir, pid) do
    assert Orphans.gone?(pid)
    refute File.exists?(dir)
    refute Recovery.stopping?()
  end
end
