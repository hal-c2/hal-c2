defmodule HalC2.FeaturesCompileTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Features.Compile

  defp key(message), do: Compile.key(%{file: "test/steps/a_steps.exs", message: message})

  test "a warning's key survives edits that move its lines and renumber its steps" do
    before = """
    this clause for step_12/1 cannot match because a previous clause at line 958 always matches
    └─ test/steps/a_steps.exs:960:7: HalC2.Steps.A.step_12/1
    """

    moved = """
    this clause for step_14/1 cannot match because a previous clause at line 31 always matches
    └─ test/steps/a_steps.exs:33:7: HalC2.Steps.A.step_14/1
    """

    assert key(before) == key(moved)
  end

  test "warnings that share a header but differ after it get different keys" do
    refute key("the following conditional expression:\n\n    x == 1\n") ==
             key("the following conditional expression:\n\n    y == 2\n")
  end

  test "a warning counts once for each time it appears" do
    found = %{"a" => 3, "b" => 1}
    baseline = %{"a" => 2, "c" => 1}

    assert Compile.surplus(found, baseline) == ["a", "b"]
    assert Compile.surplus(baseline, found) == ["c"]
    assert Compile.surplus(found, found) == []
  end
end
