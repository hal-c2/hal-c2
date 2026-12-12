defmodule HalC2.AmbiguousStepsTest do
  # #2322's step `"<id>" is off` also matched a line settings/general_steps.exs already
  # defined, and nothing said so until that scenario ran.
  use ExUnit.Case, async: true

  alias Cucumber.Discovery
  alias HalC2.Test.AmbiguousSteps

  @line "\"Auto-settle inactive threads\" is off"

  defp registry(definitions) do
    Map.new(definitions, fn {pattern, file, line} ->
      {Discovery.registry_key(pattern), {nil, %{file: file, line: line}}}
    end)
  end

  test "a line two definitions match is reported with both definitions and the step" do
    registry =
      registry([
        {~r/^"(?<id>[^"]+)" is off$/, "test/steps/settings/new_steps.exs", 12},
        {"{string} is off", "test/steps/settings/general_steps.exs", 40},
        {"{string} is on", "test/steps/settings/general_steps.exs", 44}
      ])

    assert [found] =
             AmbiguousSteps.find([{"features/settings/general.feature", 7, @line}], registry)

    assert found.step == {"features/settings/general.feature", 7}

    assert found.definitions == [
             {"{string} is off", "test/steps/settings/general_steps.exs", 40},
             {"~r/^\"(?<id>[^\"]+)\" is off$/", "test/steps/settings/new_steps.exs", 12}
           ]

    assert AmbiguousSteps.format(found) =~ "features/settings/general.feature:7"
  end

  test "lines each definition matches alone are not reported" do
    registry =
      registry([
        {~r/^"(?<id>[^"]+)" is off$/, "test/steps/settings/new_steps.exs", 12},
        {"the thread {string} is settled", "test/steps/settings/general_steps.exs", 40}
      ])

    steps = [
      {"features/settings/general.feature", 7, @line},
      {"features/settings/general.feature", 8, ~s(the thread "a" is settled)},
      {"features/settings/general.feature", 9, "no definition at all"}
    ]

    assert AmbiguousSteps.find(steps, registry) == []
  end
end
