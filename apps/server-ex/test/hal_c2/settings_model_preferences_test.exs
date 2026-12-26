defmodule HalC2.Settings.ModelPreferencesTest do
  use ExUnit.Case, async: true

  alias HalC2.Settings.ModelPreferences

  defp apply!(settings, changes) do
    {:ok, changes} = ModelPreferences.parse(changes)
    ModelPreferences.apply_changes(settings, changes)
  end

  defp fav(model, on),
    do: %{"type" => "favorite", "provider" => "claude", "model" => model, "favorite" => on}

  defp hide(model, on),
    do: %{"type" => "hidden", "provider" => "claude", "model" => model, "hidden" => on}

  test "favouriting keeps a favourite's place and unfavouriting removes only that one" do
    settings = apply!(%{}, [fav("opus", true), fav("sonnet", true), fav("opus", true)])
    assert Enum.map(settings["favorites"], & &1["model"]) == ~w(opus sonnet)

    assert apply!(settings, [fav("opus", false)])["favorites"] == [
             %{"provider" => "claude", "model" => "sonnet"}
           ]
  end

  test "hiding and showing change one model and keep the order" do
    settings =
      apply!(%{}, [
        %{"type" => "order", "provider" => "claude", "modelOrder" => ~w(b a)},
        hide("haiku", true)
      ])

    assert ModelPreferences.of(settings, "claude") ==
             %{hidden: ["haiku"], favorites: [], order: ~w(b a)}

    settings = apply!(settings, [fav("opus", true)])
    assert ModelPreferences.of(settings, "claude").favorites == ["opus"]
    assert ModelPreferences.of(settings, "codex") == %{hidden: [], favorites: [], order: []}

    settings = apply!(settings, [hide("haiku", false)])

    assert settings["providerModelPreferences"]["claude"] == %{
             "hiddenModels" => [],
             "modelOrder" => ~w(b a)
           }
  end

  test "a device's lists move in only while the environment has none" do
    device = %{
      "type" => "migrate",
      "favorites" => [%{"provider" => "claude", "model" => "opus"}],
      "providerModelPreferences" => %{"claude" => %{"hiddenModels" => ["haiku"]}}
    }

    assert apply!(%{"favorites" => nil}, [device])["favorites"] == device["favorites"]

    cleared = %{"favorites" => [], "providerModelPreferences" => %{}}
    assert apply!(cleared, [device]) == cleared

    # An empty device list claims nothing: a later device's saved list still moves in.
    assert apply!(%{}, [%{"type" => "migrate", "favorites" => []}]) == %{}
  end

  # r4989114095: a migrated `null` list was stored, and the next hide raised in the
  # Settings server.
  test "a device's list that is there but not a list of slugs is refused" do
    for entry <- [
          %{"hiddenModels" => nil, "modelOrder" => []},
          %{"modelOrder" => nil},
          %{"hiddenModels" => "haiku"},
          %{"modelOrder" => [1]}
        ] do
      migrate = %{"type" => "migrate", "providerModelPreferences" => %{"claude" => entry}}
      assert {:error, _} = ModelPreferences.parse([migrate])
    end

    assert {:error, _} = ModelPreferences.parse([%{"type" => "migrate", "favorites" => "opus"}])
  end

  test "lists settings.json holds that are not lists heal on the next change" do
    poisoned = %{
      "favorites" => ["opus", nil],
      "providerModelPreferences" => %{
        "claude" => %{"hiddenModels" => nil, "modelOrder" => nil},
        "codex" => nil
      }
    }

    settings = apply!(poisoned, [hide("haiku", true)])

    assert settings["providerModelPreferences"]["claude"] == %{
             "hiddenModels" => ["haiku"],
             "modelOrder" => []
           }

    settings =
      apply!(poisoned, [%{"type" => "order", "provider" => "codex", "modelOrder" => ~w(a)}])

    assert settings["providerModelPreferences"]["codex"] == %{
             "hiddenModels" => [],
             "modelOrder" => ~w(a)
           }

    assert apply!(poisoned, [fav("opus", true)])["favorites"] ==
             [%{"provider" => "claude", "model" => "opus"}]
  end

  test "a request that is not a list of changes is refused whole" do
    assert {:error, _} = ModelPreferences.parse([fav("opus", true), %{"type" => "favorite"}])
    assert {:error, _} = ModelPreferences.parse([hide("", true)])
    assert {:error, _} = ModelPreferences.parse(%{"type" => "favorite"})
  end

  test "removing a custom model drops its favourite, and no other" do
    fav = &%{"provider" => "claudeAgent", "model" => &1}

    stored = %{
      "providers" => %{"claudeAgent" => %{"customModels" => ["mine", %{"slug" => "too"}]}}
    }

    written = %{
      "providers" => %{"claudeAgent" => %{"customModels" => ["mine"]}},
      "favorites" => [fav.("mine"), fav.("too"), fav.("opus")]
    }

    assert ModelPreferences.forget_removed(written, stored)["favorites"] ==
             [fav.("mine"), fav.("opus")]

    # Moving the list into the instance's own config removes nothing.
    moved = %{
      "providerInstances" => %{
        "claudeAgent" => %{"config" => %{"customModels" => ["mine", "too"]}}
      },
      "favorites" => [fav.("too")]
    }

    assert ModelPreferences.forget_removed(moved, stored) == moved
  end
end
