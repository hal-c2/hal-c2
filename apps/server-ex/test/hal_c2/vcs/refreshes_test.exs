defmodule HalC2.Vcs.RefreshesTest do
  use ExUnit.Case, async: false

  alias HalC2.Vcs.Refreshes

  # Each read tells the test it started and runs until the test says how it ended.
  setup do
    test = self()

    read = fn cwd ->
      send(test, {:reading, cwd, self()})

      receive do
        {:done, result} -> result
        :crash -> raise "git went away"
      after
        60_000 -> {:error, "never finished"}
      end
    end

    start_supervised!({Refreshes, read: read})
    :ok
  end

  defp started(cwd) do
    receive do
      {:reading, ^cwd, pid} -> pid
    after
      5_000 -> flunk("no read of #{cwd} started")
    end
  end

  defp ask(cwd), do: :gen_server.send_request(Refreshes, {:read, cwd})

  defp answer(request) do
    {:reply, result} = :gen_server.receive_response(request, 5_000)
    result
  end

  defp held, do: :sys.get_state(Refreshes).reads

  test "everyone who asks while a read runs shares the one that follows it" do
    first = ask("/shop")
    running = started("/shop")
    late = for _ <- 1..5, do: ask("/shop")
    assert map_size(held()) == 1
    refute_received {:reading, _, _}

    send(running, {:done, {:ok, 1}})
    assert answer(first) == {:ok, 1}

    send(started("/shop"), {:done, {:ok, 2}})
    assert Enum.map(late, &answer/1) == List.duplicate({:ok, 2}, 5)
    assert held() == %{}
    refute_received {:reading, _, _}
  end

  test "another checkout's read does not wait" do
    ask("/shop")
    ask("/shop-worktree")
    assert started("/shop") != started("/shop-worktree")
  end

  test "a read that crashes or is killed answers its own callers, and the next one runs" do
    first = ask("/shop")
    running = started("/shop")
    second = ask("/shop")
    _ = held()

    ExUnit.CaptureLog.capture_log(fn ->
      send(running, :crash)
      assert answer(first) == {:stopped, "the status read failed: git went away"}
    end)

    running = started("/shop")
    third = ask("/shop")
    _ = held()
    Process.exit(running, :kill)
    assert answer(second) == {:stopped, "the status read stopped: :killed"}

    send(started("/shop"), {:done, {:ok, 3}})
    assert answer(third) == {:ok, 3}
    assert held() == %{}
  end

  test "a caller that goes away leaves the read to the others" do
    {caller, ref} = spawn_monitor(fn -> Refreshes.read("/shop") end)
    running = started("/shop")
    other = ask("/shop")
    _ = held()

    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}, 5_000
    send(running, {:done, {:ok, 1}})
    send(started("/shop"), {:done, {:ok, 2}})
    assert answer(other) == {:ok, 2}
  end

  test "a caller is told when the server stops under its read" do
    caller = Task.async(fn -> Refreshes.read("/shop") end)
    started("/shop")
    stop_supervised!(Refreshes)
    assert {:stopped, "the status read stopped: " <> _} = Task.await(caller)
  end
end
