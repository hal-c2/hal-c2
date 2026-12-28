defmodule HalC2.Orchestration.SettlementBranchesTest do
  # A sweep asks the host about a bounded number of the branches that show no pull request
  # (upstream #36371), those that waited longest first.
  use ExUnit.Case, async: false

  alias HalC2.Orchestration.Settlement
  alias HalC2.PullRequests.Branches
  alias HalC2.Test.{Env, Mc}
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    me = self()
    clock = :atomics.new(1, signed: true)
    Env.put_app(:github_clock, fn -> :atomics.get(clock, 1) end)
    ctx = %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
    Mc.ensure(HalC2.Settings)

    Mc.ensure(
      {Branches,
       fetch: fn _cwd, branch ->
         send(me, {:asked, branch})
         {:ok, nil}
       end,
       fetch_open: fn _cwd, _host, _repository -> {:ok, %{pulls: [], complete: true}} end}
    )

    ctx = World.create_project(ctx, "shop")
    root = World.project(ctx, "shop").root
    World.git!(root, ["remote", "add", "origin", "https://github.com/acme/shop.git"])

    # Settlement starts once they are there, so none is checked for having just changed.
    ctx =
      for n <- 1..45, reduce: ctx do
        ctx -> World.create_thread(ctx, "t#{n}", "shop", %{"branch" => "b#{n}"})
      end

    Mc.ensure({Settlement, interval: nil})
    {:ok, ctx: ctx, clock: clock}
  end

  # Sweeps once every held answer is over, and answers the branches asked about.
  defp sweep(clock) do
    :atomics.add(clock, 1, 6 * 60_000)
    :ok = Settlement.sweep()
    asked([])
  end

  defp asked(branches) do
    receive do
      {:asked, branch} -> asked([branch | branches])
    after
      0 -> branches
    end
  end

  test "each sweep asks about twenty, the longest unasked first", %{clock: clock} do
    first = sweep(clock)
    second = sweep(clock)
    third = sweep(clock)

    assert Enum.map([first, second, third], &length/1) == [20, 20, 20]
    assert length(Enum.uniq(first ++ second)) == 40
    # The five not asked yet, then fifteen of the first.
    rest = for n <- 1..45, branch = "b#{n}", branch not in (first ++ second), do: branch
    assert rest -- third == []
    assert (third -- rest) -- first == []
  end

  test "a branch told to be read afresh does not wait its turn", %{ctx: ctx, clock: clock} do
    first = sweep(clock)
    "b" <> n = branch = Enum.find(for(n <- 1..45, do: "b#{n}"), &(&1 not in first))
    :atomics.add(clock, 1, 1)
    Settlement.recheck(World.thread_id(ctx, "t#{n}"))
    # The recheck, then the check it had the service send itself.
    _ = :sys.get_state(Settlement)
    _ = :sys.get_state(Settlement)
    assert asked([]) == [branch]
  end
end
