defmodule HalC2.TurnWatchTest do
  use ExUnit.Case, async: false

  alias HalC2.Orchestration.TurnWatch

  setup do
    start_supervised!(TurnWatch)
    :ok
  end

  # A claim that waits behind a long queue returns only once the watch holds it: one
  # that gave up after 5 s went on as if held, and a stop or crash in between did not
  # end its run (#3526).
  test "a claim the watch answers late returns once it is held" do
    watch = Process.whereis(TurnWatch)
    :ok = :sys.suspend(watch)
    :erlang.trace(watch, true, [:receive])
    test = self()

    runtime =
      spawn_link(fn ->
        send(test, {:claimed, TurnWatch.claim("thread", "run")})
        receive do: (:stop -> :ok)
      end)

    assert_receive {:trace, ^watch, :receive,
                    {:"$gen_call", {^runtime, _}, {:claim, ^runtime, "thread", "run"}}}

    :erlang.trace(watch, false, [:receive])
    # Past the 5 s the call used to give up after, the claim still waits on the watch.
    refute_receive {:claimed, _}, 5_500
    :ok = :sys.resume(watch)

    assert_receive {:claimed, :ok}
    assert TurnWatch.drivers() == [{"run", "thread", runtime}]
    send(runtime, :stop)
  end
end
