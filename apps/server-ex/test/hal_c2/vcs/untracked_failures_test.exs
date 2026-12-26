defmodule HalC2.Vcs.UntrackedFailuresTest do
  use ExUnit.Case, async: false

  alias HalC2.Vcs.UntrackedFailures

  setup do
    start_supervised!(UntrackedFailures)
    :ok
  end

  test "past 256 checkouts the one soonest to retry is forgotten" do
    # The first checkout failed twice, so it waits longest; the second is the soonest.
    UntrackedFailures.failed("/c/0", ["a/"], [], 0)
    UntrackedFailures.failed("/c/0", ["a/"], [], 0)
    for n <- 1..256, do: UntrackedFailures.failed("/c/#{n}", ["a/"], [], n)

    assert UntrackedFailures.held("/c/0", 257) == {["a/"], []}
    assert UntrackedFailures.held("/c/1", 257) == nil
    assert UntrackedFailures.held("/c/2", 257) == {["a/"], []}
    assert UntrackedFailures.held("/c/256", 257) == {["a/"], []}
  end

  # A release upgrade keeps the running process and its table. Before other MCs' markers were remembered a row held the roots alone, which status
  # could not read: every checkout with a failure had none until its retry time.
  @tag :tmp_dir
  test "status reads after an upgrade from rows without markers", %{tmp_dir: dir} do
    for args <- [~w(init -q -b main), ~w(config user.name t), ~w(config user.email t@t)],
        do: git!(dir, args)

    git!(dir, ~w(commit -q --allow-empty -m one))
    File.write!(Path.join(dir, "new.txt"), "new\n")

    :ok = :sys.suspend(UntrackedFailures)
    # Only the table's owner may write to it.
    :sys.replace_state(UntrackedFailures, fn state ->
      :ets.insert(UntrackedFailures, {dir, ["new.txt"], HalC2.Vcs.now() + 60_000, 60_000})
      state
    end)

    :ok = :sys.change_code(UntrackedFailures, UntrackedFailures, nil, nil)
    :ok = :sys.resume(UntrackedFailures)

    assert {:ok, %{"workingTree" => %{"files" => [%{"path" => "new.txt"}]}}} =
             HalC2.Vcs.read_status(dir)

    # A failure the old code sent while the server was suspended has the old shape too.
    :ok = GenServer.call(UntrackedFailures, {:failed, dir, ["new.txt"], HalC2.Vcs.now()})
    assert {:ok, %{"isRepo" => true}} = HalC2.Vcs.read_status(dir)
  end

  test "a checkout with nothing remembered reads without the server" do
    pid = GenServer.whereis(UntrackedFailures)
    :erlang.trace(pid, true, [:receive])

    assert UntrackedFailures.held("/c/x", 0) == nil
    assert UntrackedFailures.listed("/c/x") == :ok

    # The server's first message since tracing began is this one, so the reads sent none.
    :sys.get_state(pid)
    assert_receive {:trace, ^pid, :receive, first}
    assert {:system, _from, :get_state} = first
  end

  defp git!(cwd, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
    {_, 0} = System.cmd("git", args, cd: cwd, env: env, stderr_to_stdout: true)
  end
end
