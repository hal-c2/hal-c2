defmodule HalC2.Vcs.FetchesTest do
  use ExUnit.Case, async: false

  alias HalC2.Vcs.Fetches

  @moduletag :tmp_dir

  # Each fetch tells the test it started and runs until the test says how it ended.
  setup %{tmp_dir: dir} do
    test = self()

    run = fn cwd, _remote ->
      send(test, {:fetching, cwd, self()})

      receive do
        {:done, result} -> result
      after
        60_000 -> {:error, "never finished"}
      end
    end

    start_supervised!({Fetches, slots: 1, run: run})

    [a, b] =
      for name <- ~w(a b) do
        path = Path.join(dir, name)
        File.mkdir_p!(path)
        path
      end

    %{a: a, b: b}
  end

  defp started(cwd) do
    receive do
      {:fetching, ^cwd, pid} -> pid
    after
      5_000 -> flunk("no fetch of #{cwd} started")
    end
  end

  defp phase(cwd), do: Fetches.phases()[Fetches.key(cwd, "origin")]

  # A caller waiting on the fetch of `cwd`, its call in before the test's next one.
  defp wait_on(cwd),
    do: :gen_server.send_request(Fetches, {:fetch, Fetches.key(cwd, "origin"), cwd})

  defp answer(request) do
    {:reply, result} = :gen_server.receive_response(request, 5_000)
    result
  end

  test "callers share one fetch, and one that stops waiting leaves it running", %{a: a} do
    assert Fetches.fetch(a, "origin", 0) == :running
    fetch = started(a)
    waiter = wait_on(a)
    assert phase(a) == :running

    send(fetch, {:done, :ok})
    assert answer(waiter) == :ok
    assert phase(a) == nil
    refute_received {:fetching, _, _}
  end

  test "fetches past the slots wait their turn", %{a: a, b: b} do
    :ok = Fetches.enqueue(a, "origin")
    :ok = Fetches.enqueue(b, "origin")
    assert {phase(a), phase(b)} == {:running, :queued}

    send(started(a), {:done, {:error, "unreachable"}})
    assert started(b)
    assert {phase(a), phase(b)} == {nil, :running}
  end

  test "a pull claims a queued fetch, and one that fetched only its branch owes it", %{
    a: a,
    b: b
  } do
    :ok = Fetches.enqueue(a, "origin")
    :ok = Fetches.enqueue(b, "origin")
    assert Fetches.claim(b, "origin") == :claimed
    assert phase(b) == :claimed

    # Queued again ahead of everything else, and run when a slot frees.
    Fetches.release(b, "origin", false)
    assert phase(b) == :queued
    send(started(a), {:done, :ok})
    assert started(b)
  end

  test "a pull that fetched everything answers the fetch's waiters", %{a: a, b: b} do
    :ok = Fetches.enqueue(a, "origin")
    waiter = wait_on(b)
    assert started(a)
    assert phase(b) == :queued

    assert Fetches.claim(b, "origin") == :claimed
    Fetches.release(b, "origin", true)
    assert answer(waiter) == :ok
    assert phase(b) == nil
  end

  test "a pull waits for a fetch of its repository already running", %{a: a} do
    :ok = Fetches.enqueue(a, "origin")
    fetch = started(a)
    pull = :gen_server.send_request(Fetches, {:claim, Fetches.key(a, "origin"), self()})
    assert phase(a) == :running
    # wait_response, unlike receive_response, keeps the request open past its timeout.
    assert :gen_server.wait_response(pull, 0) == :timeout

    send(fetch, {:done, :ok})
    assert answer(pull) == :none
  end

  test "a pull that is gone without releasing its claim leaves the fetch owed", %{a: a, b: b} do
    :ok = Fetches.enqueue(a, "origin")
    :ok = Fetches.enqueue(b, "origin")
    fetch = started(a)

    pull =
      spawn(fn ->
        receive do
          :stop -> :ok
        after
          60_000 -> :ok
        end
      end)

    assert GenServer.call(Fetches, {:claim, Fetches.key(b, "origin"), pull}) == :claimed

    Process.exit(pull, :kill)
    send(fetch, {:done, :ok})
    assert started(b)
    assert phase(b) == :running
  end
end
