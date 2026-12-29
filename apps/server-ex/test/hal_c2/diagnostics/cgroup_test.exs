defmodule HalC2.Diagnostics.CgroupTest do
  use ExUnit.Case, async: true

  alias HalC2.Diagnostics
  alias HalC2.Diagnostics.Cgroup

  @moduletag :tmp_dir
  @gib 1024 * 1024 * 1024

  test "a container that sees its own cgroup as the root has that one's limits", %{tmp_dir: dir} do
    tree(dir, "/", %{"" => %{"cpu.max" => "150000 100000", "memory.max" => 2 * @gib}})

    assert Cgroup.limits(dir) == %{
             cpu: %{cpus: 1.5, dir: Path.join(dir, "sys/fs/cgroup")},
             memory: %{total: 2 * @gib, available: 2 * @gib}
           }
  end

  test "the tightest limit counts, whichever cgroup above the process holds it", %{tmp_dir: dir} do
    tree(dir, "/pod/app/worker", %{
      # The pod has the CPU limit, and its other programs have left the least memory.
      "pod" => %{
        "cpu.max" => "200000 100000",
        "memory.max" => 8 * @gib,
        "memory.current" => 7 * @gib
      },
      "pod/app" => %{
        "cpu.max" => "400000 100000",
        "memory.max" => 4 * @gib,
        "memory.current" => 2 * @gib,
        "memory.stat" => "anon 1\ninactive_file #{@gib}"
      },
      "pod/app/worker" => %{"cpu.max" => "max 100000", "memory.max" => "max"}
    })

    assert Cgroup.limits(dir) == %{
             cpu: %{cpus: 2.0, dir: Path.join(dir, "sys/fs/cgroup/pod")},
             memory: %{total: 4 * @gib, available: @gib}
           }
  end

  test "a cgroup the container cannot see leaves the limits at its root", %{tmp_dir: dir} do
    tree(dir, "/../../host.slice/c1", %{"" => %{"cpu.max" => "100000 100000"}})
    assert %{cpu: %{cpus: 1.0}, memory: nil} = Cgroup.limits(dir)
  end

  test "no limit, cgroup v1 and no cgroups at all leave the machine as it is", %{tmp_dir: dir} do
    none = %{cpu: nil, memory: nil}
    assert Cgroup.limits(dir) == none

    tree(dir, "/user.slice", %{
      "user.slice" => %{"cpu.max" => "max 100000", "memory.max" => "max", "memory.current" => 5}
    })

    assert Cgroup.limits(dir) == none

    File.write!(Path.join(dir, "proc/self/cgroup"), "4:memory:/docker/c1\n1:cpu:/docker/c1\n")
    assert Cgroup.limits(dir) == none
  end

  test "CPU time is read from the cgroup, and nil where it cannot be", %{tmp_dir: dir} do
    tree(dir, "/", %{"" => %{"cpu.stat" => "usage_usec 1234\nuser_usec 1000"}})
    assert Cgroup.cpu_used(Path.join(dir, "sys/fs/cgroup")) == 1234
    assert Cgroup.cpu_used(dir) == nil
  end

  test "CPU use is of what is left of the limit, or of the machine when that is less" do
    # Two CPUs, half a one used, on a machine with ten idle.
    assert Diagnostics.limited_cpu_use(2, 0.5, 10) == 0.25
    # An idle container on a machine others keep busy.
    assert_in_delta Diagnostics.limited_cpu_use(2, 0.0, 0.8), 0.6, 0.001
    # A burst counts a moment later than it ran, and the machine may have more than the limit.
    assert Diagnostics.limited_cpu_use(2, 2.3, 10) == 1.0
    assert Diagnostics.limited_cpu_use(2, nil, 10) == 0.0
    assert Diagnostics.limited_cpu_use(2, 1.0, nil) == 0.5
    assert Diagnostics.limited_cpu_use(2, nil, nil) == nil
  end

  # The files the kernel shows a process in the cgroup `own`; `memory.current` is 0 unless given.
  defp tree(dir, own, cgroups) do
    write(dir, "proc/self", "cgroup", "0::#{own}")

    for {path, files} <- cgroups, {name, value} <- Map.put_new(files, "memory.current", 0) do
      write(dir, Path.join("sys/fs/cgroup", path), name, value)
    end
  end

  defp write(dir, folder, name, value) do
    folder = Path.join(dir, folder)
    File.mkdir_p!(folder)
    File.write!(Path.join(folder, name), "#{value}\n")
  end
end
