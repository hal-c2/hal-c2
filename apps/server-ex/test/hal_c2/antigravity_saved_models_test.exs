defmodule HalC2.AntigravitySavedModelsTest do
  # A model saved with its thinking level in one id (upstream #26876).
  use ExUnit.Case, async: true

  alias HalC2.Acp.Antigravity.Session

  @offered ~w(gemini-3.8-flash gemini-3.8-pro gemini-3.8-pro-high)

  test "an id that is a listed model and a level is read as the two" do
    assert Session.split_level("gemini-3.8-flash-low", @offered) == {"gemini-3.8-flash", "low"}

    assert Session.split_level("gemini-3.8-pro-minimal", @offered) ==
             {"gemini-3.8-pro", "minimal"}
  end

  test "every other id is a model as it stands" do
    # One the account still lists by that id, one with no level, one whose model is not listed.
    for model <- ["gemini-3.8-pro-high", "gemini-3.8-flash", "claude-low", "low", nil],
        do: assert(Session.split_level(model, @offered) == {model, nil})

    assert Session.split_level("gemini-3.8-flash-low", []) == {"gemini-3.8-flash-low", nil}
  end

  test "the level is set through the option the session offers it in" do
    options = [
      %{"id" => "model", "category" => "model", "options" => [%{"value" => "low"}]},
      %{
        "id" => "effort",
        "category" => "thought_level",
        "options" => [
          %{"name" => "Fast", "options" => [%{"value" => "think-low", "name" => "Low"}]},
          %{"value" => "high", "name" => "Most"}
        ]
      }
    ]

    assert Session.level_option(options, "low") == {"effort", "think-low"}
    assert Session.level_option(options, "high") == {"effort", "high"}
    assert Session.level_option(options, "medium") == nil
    assert Session.level_option(options, nil) == nil
    assert Session.level_option(Enum.take(options, 1), "low") == nil
    assert Session.level_option(nil, "low") == nil
  end
end
