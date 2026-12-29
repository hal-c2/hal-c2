defmodule HalC2.RunUseTest do
  use ExUnit.Case, async: false

  alias HalC2.{RunUse, Streams, Subprocess}
  alias HalC2.Test.{AgentUse, Mc}
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  # No process of this machine: only the stand-in's table knows it.
  @agent 5_000_001
  @mark %{"cpu" => %{"used" => 6.0, "total" => 8}}

  setup %{tmp_dir: dir} do
    ctx =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("Demo")
      |> World.create_thread("t1", "Demo")

    start_supervised!({Registry, keys: :duplicate, name: Subprocess.Threads})
    on_exit(&AgentUse.clear/0)
    %{ctx: ctx, id: World.thread_id(ctx, "t1"), dir: dir}
  end

  # The agent has used 6 of the 8 cores up to each sample.
  defp sample(dir, n, agents \\ [@agent], opts \\ []) do
    programs =
      for pid <- agents,
          do: %{pid: pid, scope: nil, cpu: n * 90_000, memory: AgentUse.gib(), processes: 1}

    AgentUse.put(dir, n * 15_000, programs, opts)
    send(RunUse, :sample)
    :sys.get_state(RunUse)
  end

  defp heavy(ctx) do
    start_supervised!(RunUse)
    Subprocess.list(ctx.id, @agent)
    for n <- 1..3, do: sample(ctx.dir, n)
    assert World.thread(ctx.ctx, "t1")["heavyUse"] == @mark
  end

  defp seq(id), do: Streams.Server.sequence(Streams.ensure(id))

  test "nothing is read or scheduled until an agent runs, nor after the last one ended", ctx do
    AgentUse.put(ctx.dir, 0, [], tell: self())
    start_supervised!(RunUse)
    # The first look at boot finds an agent an earlier MC left, or none.
    assert %{timer: nil} = sample(ctx.dir, 1, [], tell: self())
    refute_received {:ran, _}

    Subprocess.list(ctx.id, @agent)
    assert %{timer: timer} = :sys.get_state(RunUse)
    assert Process.read_timer(timer) in 1..15_000

    Subprocess.unlist(ctx.id, @agent)
    assert %{timer: nil} = sample(ctx.dir, 2, [], tell: self())
    refute_received {:ran, _}
  end

  test "a sample of several agents reads the processes once", ctx do
    start_supervised!(RunUse)
    agents = for n <- 1..5, do: @agent + n
    for pid <- agents, do: Subprocess.list(ctx.id, pid)
    sample(ctx.dir, 1, agents, tell: self())
    assert_received {:ran, "ps"}
    refute_received {:ran, _}
  end

  test "the mark goes as its program ends, before the next sample", ctx do
    heavy(ctx)
    AgentUse.put(ctx.dir, 50_000, [])
    Subprocess.unlist(ctx.id, @agent)
    RunUse.ended()
    :sys.get_state(RunUse)
    refute Map.has_key?(World.thread(ctx.ctx, "t1"), "heavyUse")
  end

  test "the end of one program leaves the mark of another that goes on", ctx do
    heavy(ctx)
    RunUse.ended()
    :sys.get_state(RunUse)
    assert World.thread(ctx.ctx, "t1")["heavyUse"] == @mark
  end

  test "an MC that starts clears the marks of the one before it", ctx do
    heavy(ctx)
    :ok = Streams.flush_shell(ctx.id)
    World.await_row(ctx.id, & &1["heavyUse"])
    stop_supervised!(RunUse)
    AgentUse.put(ctx.dir, 0, [])
    start_supervised!(RunUse)
    :sys.get_state(RunUse)
    refute Map.has_key?(World.thread(ctx.ctx, "t1"), "heavyUse")
  end

  test "a mark is no activity of its thread, and samples in between write nothing", ctx do
    before = World.thread(ctx.ctx, "t1")["updatedAt"]
    heavy(ctx)
    assert World.thread(ctx.ctx, "t1")["updatedAt"] == before
    written = seq(ctx.id)
    for n <- 4..8, do: sample(ctx.dir, n)
    assert seq(ctx.id) == written
  end

  test "a thread that is gone is left alone", ctx do
    start_supervised!(RunUse)
    World.patch_thread(ctx.ctx, "t1", %{"deletedAt" => "2026-12-01T10:00:00.000Z"})
    Subprocess.list(ctx.id, @agent)
    for n <- 1..3, do: sample(ctx.dir, n)
    refute Map.has_key?(World.thread(ctx.ctx, "t1") || %{}, "heavyUse")
  end
end
