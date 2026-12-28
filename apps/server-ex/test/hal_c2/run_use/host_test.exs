defmodule HalC2.RunUse.HostTest do
  # What stands in for the machine is one setting.
  use ExUnit.Case, async: false

  alias HalC2.RunUse.Host
  alias HalC2.Test.AgentUse

  @moduletag :tmp_dir
  @gib AgentUse.gib()

  setup do
    on_exit(&AgentUse.clear/0)
    # A scoped program that is gone is left out, so this one is really there: this VM.
    %{own: String.to_integer(System.pid())}
  end

  defp program(pid, scope \\ nil), do: %{pid: pid, group: nil, scope: scope, thread: "t1"}

  defp used(pid, scope, cpu, memory, processes \\ 1),
    do: %{pid: pid, scope: scope, cpu: cpu, memory: memory, processes: processes}

  test "a scope is read from its cgroup, without the files the kernel cached", ctx do
    program = program(ctx.own, "a.scope")
    AgentUse.put(ctx.tmp_dir, 0, [used(ctx.own, "a.scope", 1_000, 2 * @gib)], tell: self())
    before = Host.read([program])

    AgentUse.put(ctx.tmp_dir, 10_000, [used(ctx.own, "a.scope", 51_000, 3 * @gib, 40)],
      tell: self()
    )

    now = Host.read([program], before)

    assert Host.readings(now, before) == %{
             {ctx.own, "a.scope"} => %{
               "cpu" => {5.0, 8},
               "memory" => {3 * @gib, 32 * @gib},
               "processes" => {40, 1000}
             }
           }

    refute_received {:ran, _}
  end

  test "programs without a scope are read from one table of processes, with all they started",
       ctx do
    AgentUse.put(ctx.tmp_dir, 0, [used(5_000_001, nil, 0, @gib), used(5_000_002, nil, 0, @gib)])
    programs = [program(5_000_001), program(5_000_002)]
    before = Host.read(programs)

    AgentUse.put(
      ctx.tmp_dir,
      10_000,
      [used(5_000_001, nil, 60_000, @gib), used(5_000_002, nil, 10_000, 9 * @gib)],
      tell: self()
    )

    now = Host.read(programs, before)

    assert Host.readings(now, before) == %{
             {5_000_001, nil} => %{"cpu" => {6.0, 8}, "memory" => {@gib, 32 * @gib}},
             {5_000_002, nil} => %{"cpu" => {1.0, 8}, "memory" => {9 * @gib, 32 * @gib}}
           }

    assert_received {:ran, "ps"}
    refute_received {:ran, _}
  end

  test "macOS says its memory once", ctx do
    AgentUse.put(ctx.tmp_dir, 0, [used(5_000_001, nil, 0, @gib)], on: :macos, tell: self())
    before = Host.read([program(5_000_001)])
    assert before.memory == 32 * @gib
    assert Host.read([program(5_000_001)], before).memory == 32 * @gib
    assert_received {:ran, "sysctl"}
    refute_received {:ran, "sysctl"}
  end

  test "a program that ended is left out, and one with no earlier read has no CPU yet", ctx do
    AgentUse.put(ctx.tmp_dir, 0, [used(5_000_001, nil, 0, @gib)])
    before = Host.read([program(5_000_001)])
    AgentUse.put(ctx.tmp_dir, 10_000, [used(5_000_002, nil, 90_000, @gib)])
    now = Host.read([program(5_000_001), program(5_000_002)], before)

    assert Host.readings(now, before) == %{
             {5_000_002, nil} => %{"memory" => {@gib, 32 * @gib}}
           }
  end

  test "a table that cannot be read says nothing of any program", ctx do
    AgentUse.put(ctx.tmp_dir, 0, [])
    seams = Application.get_env(:hal_c2, :run_use)
    failing = Keyword.put(seams, :command, fn _, _ -> :error end)
    Application.put_env(:hal_c2, :run_use, failing)
    now = Host.read([program(5_000_001)])
    assert Host.readings(now, nil) == %{{5_000_001, nil} => %{}}
  end

  test "CPU between reads counts a new process whole and never one that ended" do
    read = fn at, cpu ->
      use = %{cpu: {:tree, cpu}, memory: 0, processes: nil}
      %{at: at, cores: 8, memory: nil, programs: %{{1, nil} => use}}
    end

    before = read.(0, %{1 => 4_000, 2 => 50_000, 3 => 9_000})
    # 2 ended, 3's pid went to another process, 4 is new.
    now = read.(10_000, %{1 => 6_000, 3 => 1_000, 4 => 7_000})
    assert Host.readings(now, before) == %{{1, nil} => %{"cpu" => {1.0, 8}}}
  end
end
