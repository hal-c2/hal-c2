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

  # The clients copy the inherited list into the override with the new choice made in it.
  test "a project's first list of its own is compared with the one it had from elsewhere" do
    own = %{"projectSettingsOverrides" => %{"p1" => %{"defaultProjectScripts" => both()}}}

    chosen = fn saved ->
      kept = ProjectScripts.one_on_settle_in_settings(own, saved)
      on(kept["projectSettingsOverrides"]["p1"]["defaultProjectScripts"])
    end

    assert chosen.(%{"defaultProjectScripts" => [action("a")]}) == ["b"]
    assert chosen.(%{"projectScriptOverrides" => %{"p1" => [action("a")]}}) == ["b"]
    # Its own empty list had none of them.
    empty = %{"projectSettingsOverrides" => %{"p1" => %{"defaultProjectScripts" => []}}}
    assert chosen.(Map.put(empty, "defaultProjectScripts", [action("a")])) == ["a"]
  end

  defp both, do: [action("a"), action("b")]

  test "which actions settings give a project" do
    [own, defaults, legacy, row] = for id <- ~w(own defaults legacy row), do: [action(id)]
    ids = fn settings -> Enum.map(ProjectScripts.saved(settings, "p1", row), & &1["id"]) end
    base = %{"defaultProjectScripts" => defaults}
    older = Map.put(base, "projectScriptOverrides", %{"p1" => legacy})
    set = &Map.put(&1, "projectSettingsOverrides", %{"p1" => %{"defaultProjectScripts" => &2}})

    assert ids.(set.(older, own)) == ["own"]
    assert ids.(set.(older, [])) == []
    assert ids.(older) == ["legacy"]
    assert ids.(put_in(older["projectScriptOverrides"]["p1"], nil)) == ["defaults"]
    assert ids.(Map.put(older, "projectSettingsFolded", true)) == ["defaults"]
    assert ids.(Map.put(older, "projectSettingsFolded", false)) == ["row"]
    assert ids.(base) == ["row"]
    assert ProjectScripts.saved(base, "p1") == defaults
    # A file edited by hand can hold anything.
    broken = %{"projectSettingsOverrides" => %{"p1" => 1}, "projectScriptOverrides" => []}
    assert ProjectScripts.saved(broken, "p1") == []
  end
end
