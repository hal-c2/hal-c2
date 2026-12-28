defmodule HalC2.RunUse.LevelTest do
  use ExUnit.Case, async: true

  alias HalC2.RunUse.Level

  defp after_samples(level \\ Level.new(), readings),
    do: Enum.reduce(readings, level, &Level.observe(&2, &1))

  defp mark(level), do: Level.mark([level])

  for {resource, line} <- [{"cpu", 50}, {"memory", 25}, {"processes", 25}] do
    test "#{resource} is heavy after two samples in a row over its line, and calm after two that are not" do
      over = %{unquote(resource) => {unquote(line) + 1, 100}}
      at = %{unquote(resource) => {unquote(line), 100}}

      assert mark(after_samples([over])) == nil
      assert mark(after_samples([at, at, at])) == nil
      heavy = after_samples([over, over])
      assert mark(heavy) == %{unquote(resource) => %{"used" => unquote(line) + 1, "total" => 100}}

      assert mark(after_samples(heavy, [at])) == mark(heavy)
      assert mark(after_samples(heavy, [at, over, at])) == mark(heavy)
      assert mark(after_samples(heavy, [at, at])) == nil
    end
  end

  test "one busy sample between calm ones never marks" do
    busy = %{"cpu" => {8, 8}}
    calm = %{"cpu" => {1, 8}}
    assert mark(after_samples([busy, calm, busy, calm, busy])) == nil
  end

  test "a sample without the resource breaks a streak and leaves a mark" do
    busy = %{"cpu" => {8, 8}}
    assert mark(after_samples([busy, %{}, busy])) == nil
    heavy = after_samples([busy, busy])

    assert mark(after_samples(heavy, [%{"cpu" => {0, 8}}, %{}, %{"cpu" => {0, 8}}])) ==
             mark(heavy)
  end

  test "a mark keeps what was used as it crossed the line" do
    heavy = after_samples([%{"cpu" => {5, 8}}, %{"cpu" => {6, 8}}, %{"cpu" => {8, 8}}])
    assert mark(heavy) == %{"cpu" => %{"used" => 6, "total" => 8}}
  end

  test "a thread's mark is that of its program using the most of each resource" do
    one = after_samples([%{"cpu" => {5, 8}}, %{"cpu" => {5, 8}}])
    both = %{"cpu" => {7, 8}, "memory" => {30, 32}}
    two = after_samples([both, both])

    assert Level.mark([one, two, Level.new()]) == %{
             "cpu" => %{"used" => 7, "total" => 8},
             "memory" => %{"used" => 30, "total" => 32}
           }

    assert Level.mark([]) == nil
  end
end
