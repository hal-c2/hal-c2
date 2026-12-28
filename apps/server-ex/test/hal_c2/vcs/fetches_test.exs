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

  # --- a remote that keeps failing ---------------------------------------------------------

  defp clock(ms) do
    if :persistent_term.get({__MODULE__, :clock}, nil) == nil do
      :persistent_term.put({__MODULE__, :clock}, :atomics.new(1, signed: true))
      on_exit(fn -> :persistent_term.erase({__MODULE__, :clock}) end)
      on_exit(fn -> Application.delete_env(:hal_c2, :vcs_clock) end)
      ref = :persistent_term.get({__MODULE__, :clock})
      Application.put_env(:hal_c2, :vcs_clock, fn -> :atomics.get(ref, 1) end)
    end

    :atomics.put(:persistent_term.get({__MODULE__, :clock}), 1, ms)
  end

  # A timed fetch due at `at`: whether it ran, ended with `result`.
  defp tick(cwd, at, interval, result) do
    clock(at)
    call = {:fetch, Fetches.key(cwd, "origin"), cwd, {at, interval}}
    request = :gen_server.send_request(Fetches, call)

    if phase(cwd) == :running do
      send(started(cwd), {:done, result})
      assert answer(request) == result
      true
    else
      assert answer(request) == :held
      false
    end
  end

  @refused {:error, "unreachable"}

  # The seconds, over an hour of ticks, at which the timed fetch ran.
  defp ran(cwd, interval),
    do: for(at <- 0..3_600//interval, tick(cwd, at * 1_000, interval * 1_000, @refused), do: at)

  test "a remote that keeps failing is fetched after 30 s, doubling up to 15 minutes", %{a: a} do
    assert ran(a, 30) == [0, 30, 90, 210, 450, 930, 1_830, 2_730]
  end

  test "a longer interval is never shortened, and stretched by the doubling past it", %{a: a} do
    assert ran(a, 300) == [0, 300, 600, 900, 1_200, 1_800, 2_700, 3_600]
    :ok = Fetches.fetched(a, "origin")
    assert ran(a, 1_200) == [0, 1_200, 2_400, 3_600]
  end

  test "a changed interval counts from the next tick", %{a: a} do
    assert tick(a, 0, 600_000, @refused)
    refute tick(a, 599_999, 600_000, @refused)
    assert tick(a, 30_000, 30_000, @refused)
    refute tick(a, 90_000, 600_000, @refused)
  end

  test "the first fetch that succeeds, timed or by hand, brings the interval back", %{a: a} do
    for at <- [0, 30_000, 90_000], do: assert(tick(a, at, 30_000, @refused))
    refute tick(a, 120_000, 30_000, :ok)

    # By hand, at once; another failure keeps the wait growing.
    asked = wait_on(a)
    send(started(a), {:done, @refused})
    assert answer(asked) == @refused
    refute tick(a, 330_000, 30_000, :ok)

    asked = wait_on(a)
    send(started(a), {:done, :ok})
    assert answer(asked) == :ok
    assert tick(a, 360_000, 30_000, :ok)
    assert tick(a, 390_000, 30_000, @refused)
    assert tick(a, 420_000, 30_000, @refused)
  end

  test "a pull that fetched ends the wait, whether it claimed a fetch or not", %{a: a, b: b} do
    for at <- [0, 30_000], do: assert(tick(a, at, 30_000, @refused))
    :ok = Fetches.fetched(a, "origin")
    assert tick(a, 60_000, 30_000, @refused)

    :ok = Fetches.enqueue(b, "origin")
    :ok = Fetches.enqueue(a, "origin")
    assert Fetches.claim(a, "origin") == :claimed
    Fetches.release(a, "origin", true)
    send(started(b), {:done, :ok})
    assert tick(a, 60_001, 30_000, :ok)
  end

  test "another remote, and another repository, do not wait", %{a: a, b: b} do
    assert tick(a, 0, 30_000, @refused)
    refute tick(a, 1, 30_000, @refused)
    assert tick(b, 1, 30_000, :ok)

    fork = {elem(Fetches.key(a, "origin"), 0), "fork"}
    request = :gen_server.send_request(Fetches, {:fetch, fork, a, {1, 30_000}})
    send(started(a), {:done, :ok})
    assert answer(request) == :ok
  end

  test "a caller that stopped waiting on a fetch still running counts nothing", %{a: a} do
    clock(0)
    assert Fetches.fetch(a, "origin", 0, tick: {0, 30_000}) == :running
    fetch = started(a)
    assert :sys.get_state(Fetches).failed == %{}
    send(fetch, {:done, :ok})
    assert tick(a, 1, 30_000, :ok)
  end

  # A host that never answers takes minutes to fail: the wait does not run out under it.
  test "a fetch that took minutes to fail is waited out from when it failed", %{a: a} do
    clock(0)
    request = wait_on(a)
    fetch = started(a)
    clock(300_000)
    send(fetch, {:done, @refused})
    assert answer(request) == @refused
    assert tick(a, 300_000, 30_000, @refused)
    refute tick(a, 330_000, 30_000, @refused)
    assert tick(a, 360_000, 30_000, @refused)
  end

  test "a failure nobody has retried is dropped as others fail", %{a: a, b: b} do
    assert tick(a, 0, 30_000, @refused)
    assert tick(b, 1_800_001, 30_000, @refused)
    assert Map.keys(:sys.get_state(Fetches).failed) == [Fetches.key(b, "origin")]
  end

  test "a server from before failures were remembered goes on", %{a: a} do
    clock(0)
    :ok = Fetches.enqueue(a, "origin")
    fetch = started(a)

    :sys.replace_state(Fetches, fn state ->
      entries = Map.new(state.entries, fn {key, entry} -> {key, Map.delete(entry, :due)} end)

      {:ok, state} =
        Fetches.code_change(nil, %{Map.delete(state, :failed) | entries: entries}, [])

      state
    end)

    waiter = wait_on(a)
    _ = Fetches.phases()
    send(fetch, {:done, @refused})
    assert answer(waiter) == @refused
    refute tick(a, 29_999, 30_000, :ok)
    assert tick(a, 30_000, 30_000, :ok)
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

  describe "failure/1" do
    test "names the cause, however git words it" do
      for {said, sentence} <- [
            {"fatal: could not read Username for 'https://x.test': terminal prompts disabled",
             "Git could not authenticate"},
            {"ssh: connect to host x.test port 22: Connection timed out",
             "Git could not reach the remote."},
            {"error: cannot lock ref 'refs/remotes/origin/a': Unable to create 'a.lock': File exists.",
             "Git could not update a local reference."}
          ] do
        assert Fetches.failure(said) =~ sentence, said
      end
    end

    test "carries none of git's output, known cause or not" do
      url = "https://sam:s3cret@x.test/acme/shop.git"

      for said <- ["fatal: Authentication failed for '#{url}'", "fatal: odd answer from #{url}"] do
        refute Fetches.failure(said) =~ ~r/s3cret|x\.test|fatal/
      end

      assert Fetches.failure("fatal: odd answer") == "Git could not fetch from the remote."
    end
  end
end
