defmodule HalC2.Vcs.CheckoutLockTest do
  # One git operation at a time per checkout, in the order they asked (upstream #24473).
  use ExUnit.Case, async: false

  alias HalC2.Vcs.CheckoutLock

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_supervised!(CheckoutLock)
    {_, 0} = System.cmd("git", ["init", "-q", dir])
    File.mkdir_p!(Path.join(dir, "src"))
    test = self()
    id = "checkout-lock-test-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      CheckoutLock.event(),
      fn _, _, meta, _ -> send(test, {:receipt, meta.event, meta.op}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    %{repo: dir}
  end

  # Runs `op` in `cwd` in its own process, holding the checkout until told to go.
  defp hold(cwd, op) do
    test = self()

    spawn(fn ->
      CheckoutLock.run(cwd, op, fn ->
        send(test, {:running, op})

        receive do
          :go -> :ok
        after
          30_000 -> :ok
        end
      end)

      send(test, {:done, op})
    end)
  end

  test "operations in one checkout run one at a time, first come first served", %{repo: repo} do
    first = hold(repo, "first")
    assert_receive {:running, "first"}
    second = hold(repo, "second")
    assert_receive {:receipt, :queued, "second"}
    third = hold(Path.join(repo, "src"), "third")
    assert_receive {:receipt, :queued, "third"}
    refute_received {:running, _}

    send(first, :go)
    assert_receive {:running, "second"}
    refute_received {:running, "third"}
    send(second, :go)
    assert_receive {:running, "third"}
    send(third, :go)
    assert_receive {:done, "third"}
    assert CheckoutLock.queues() == %{}
  end

  test "a holder that dies lets the next one in", %{repo: repo} do
    first = hold(repo, "first")
    assert_receive {:running, "first"}
    hold(repo, "second")
    assert_receive {:receipt, :queued, "second"}

    Process.exit(first, :kill)
    assert_receive {:receipt, :released, "first"}
    assert_receive {:running, "second"}
  end

  test "a waiter that dies leaves the queue", %{repo: repo} do
    first = hold(repo, "first")
    assert_receive {:running, "first"}
    second = hold(repo, "second")
    assert_receive {:receipt, :queued, "second"}
    third = hold(repo, "third")
    assert_receive {:receipt, :queued, "third"}

    Process.exit(second, :kill)
    assert_receive {:receipt, :left, "second"}
    key = CheckoutLock.key(repo)
    assert %{^key => [{"first", ^first}, {"third", ^third}]} = CheckoutLock.queues()
    send(first, :go)
    assert_receive {:running, "third"}
  end

  test "a holder runs nested work in its checkout at once", %{repo: repo} do
    assert CheckoutLock.run(repo, "outer", fn ->
             CheckoutLock.run(Path.join(repo, "src"), "inner", fn -> :nested end)
           end) == :nested

    refute_received {:receipt, :queued, "inner"}
  end

  test "an error in the work lets the checkout go", %{repo: repo} do
    assert_raise RuntimeError, fn -> CheckoutLock.run(repo, "broken", fn -> raise "no" end) end
    assert_receive {:receipt, :released, "broken"}
    assert CheckoutLock.run(repo, "next", fn -> :ok end) == :ok
  end

  test "different checkouts do not wait for each other", %{repo: repo, tmp_dir: dir} do
    other = Path.join(dir, "other")
    {_, 0} = System.cmd("git", ["init", "-q", other])
    first = hold(repo, "first")
    assert_receive {:running, "first"}
    assert CheckoutLock.run(other, "elsewhere", fn -> :ok end) == :ok
    send(first, :go)
  end

  test "a repository's worktrees share a queue apart from each one's own", %{repo: repo} do
    git = &({_, 0} = System.cmd("git", ["-C", repo | &1]))
    git.(~w(-c user.name=t -c user.email=t@t commit -q --allow-empty -m first))
    git.(["worktree", "add", "-q", "--detach", Path.join(repo, "beside")])
    beside = Path.join(repo, "beside")
    assert CheckoutLock.repository_key(beside) == CheckoutLock.repository_key(repo)
    test = self()

    # Its checkout first, then the repository: another worktree waits for the second.
    first =
      spawn(fn ->
        CheckoutLock.run(repo, "checkout", fn ->
          CheckoutLock.repository(repo, "first", fn ->
            send(test, {:running, "first"})
            receive do: (:go -> :ok)
          end)
        end)
      end)

    assert_receive {:running, "first"}
    assert CheckoutLock.run(beside, "own checkout", fn -> :ok end) == :ok

    spawn(fn ->
      CheckoutLock.repository(beside, "second", fn -> send(test, {:running, "second"}) end)
    end)

    assert_receive {:receipt, :queued, "second"}
    refute_received {:running, "second"}
    send(first, :go)
    assert_receive {:running, "second"}
  end
end
