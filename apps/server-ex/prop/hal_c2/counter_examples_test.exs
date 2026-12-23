defmodule HalC2.Prop.CounterExamplesTest do
  # Plain tests of the store `mix prop` keeps counterexamples in. Each server started
  # here stands for one run sharing the directory.
  use ExUnit.Case, async: true

  alias HalC2.Prop.CounterExamples

  @a {Some.PropTest, :"property a", []}
  @b {Some.PropTest, :"property b", []}

  setup do
    dir = Path.join(System.tmp_dir!(), "ce-#{System.pid()}-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  defp run(dir) do
    {:ok, pid} = CounterExamples.start_link(dir)
    pid
  end

  defp stored(run, mfa), do: PropCheck.CounterStrike.counter_example(run, mfa)
  defp add(run, mfa, example), do: PropCheck.CounterStrike.add_counter_example(run, mfa, example)

  test "overlapping runs keep each other's counterexamples for the next run", %{dir: dir} do
    one = run(dir)
    two = run(dir)
    add(one, @a, [1])
    add(two, @b, [2])

    next = run(dir)
    assert stored(next, @a) == {:ok, [1]}
    assert stored(next, @b) == {:ok, [2]}
    assert stored(next, {Some.PropTest, :"property c", []}) == :others
  end

  test "a run that didn't run a property leaves its counterexample", %{dir: dir} do
    add(run(dir), @a, [1])
    CounterExamples.passed(run(dir), @b)

    assert stored(run(dir), @a) == {:ok, [1]}
  end

  test "a passing property forgets only the counterexample its run tried", %{dir: dir} do
    add(run(dir), @a, [1])
    passing = run(dir)
    add(run(dir), @a, [2])
    CounterExamples.passed(passing, @a)

    next = run(dir)
    assert stored(next, @a) == {:ok, [2]}
    CounterExamples.passed(next, @a)
    assert stored(run(dir), @a) == :none
  end

  test "a new counterexample replaces the one the run tried", %{dir: dir} do
    add(run(dir), @a, [1])
    again = run(dir)
    add(again, @a, [1])
    assert [_] = File.ls!(dir)

    add(again, @a, [2])
    assert [_] = File.ls!(dir)
    assert stored(run(dir), @a) == {:ok, [2]}
  end

  test "what a killed run half wrote is ignored and in time removed", %{dir: dir} do
    File.mkdir_p!(dir)
    old = Path.join(dir, "old.ce.1.tmp")
    new = Path.join(dir, "new.ce.2.tmp")
    Enum.each([old, new], &File.write!(&1, "half"))
    File.touch!(old, System.os_time(:second) - 7200)

    assert stored(run(dir), @a) == :none
    assert File.ls!(dir) == ["new.ce.2.tmp"]
  end
end
