defmodule HalC2.ProjectScriptsTest do
  use ExUnit.Case, async: true

  alias HalC2.ProjectScripts

  defp action(id, on? \\ true), do: %{"id" => id, "name" => id, "runOnSettle" => on?}

  defp on(scripts), do: for(%{"runOnSettle" => true, "id" => id} <- scripts, do: id)

  test "of several actions that run on settle the newly chosen one keeps it" do
    saved = [action("a"), action("b", false)]

    assert on(ProjectScripts.one_on_settle([action("a"), action("b")], saved)) == ["b"]
    assert on(ProjectScripts.one_on_settle([action("a")], saved)) == ["a"]
    # With nothing to tell which is new, the first.
    assert on(ProjectScripts.one_on_settle([action("a"), action("b")], nil)) == ["a"]
    twice = [action("a"), action("a")]
    assert on(ProjectScripts.one_on_settle(twice, saved)) == ["a"]
  end

  test "a list it need not change, or cannot read, is left as it is" do
    for scripts <- [nil, "x", [], ["build"], [action("a"), action("b", false), %{"id" => "c"}]],
        do: assert(ProjectScripts.one_on_settle(scripts, "saved") == scripts)
  end

  test "each list in settings keeps one, compared with the same list before" do
    both = [action("a"), action("b")]

    saved = %{
      "projectSettingsOverrides" => %{"p1" => %{"defaultProjectScripts" => [action("a")]}}
    }

    settings = %{
      "defaultProjectScripts" => both,
      "projectSettingsOverrides" => %{
        "p1" => %{"defaultProjectScripts" => both, "other" => 1},
        "p2" => %{"other" => 2},
        "p3" => nil
      }
    }

    kept = ProjectScripts.one_on_settle_in_settings(settings, saved)
    assert on(kept["defaultProjectScripts"]) == ["a"]
    assert on(kept["projectSettingsOverrides"]["p1"]["defaultProjectScripts"]) == ["b"]
    assert kept["projectSettingsOverrides"]["p1"]["other"] == 1

    assert Map.take(kept["projectSettingsOverrides"], ~w(p2 p3)) == %{
             "p2" => %{"other" => 2},
             "p3" => nil
           }

    assert ProjectScripts.one_on_settle_in_settings(%{}, nil) == %{}
  end
end
