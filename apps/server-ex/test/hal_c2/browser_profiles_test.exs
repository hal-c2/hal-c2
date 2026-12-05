defmodule HalC2.BrowserProfilesTest do
  @moduledoc """
  The pure half of `HalC2.BrowserProfiles`: which profiles settings resolve
  to, and how cookies merge into a jar. The writing itself, and what a
  plugin may ask, run through `features/plugins/host-browser-profiles.feature`;
  the jar's algebra is property-tested in `prop/`.
  """
  use ExUnit.Case, async: true

  alias HalC2.BrowserProfiles

  @now ~U[2030-01-01 00:00:00Z]

  describe "resolved/1" do
    test "the built-ins come first and stored profiles follow" do
      settings = %{
        "browserProfiles" => [%{"id" => "work", "name" => "Work", "kind" => "persistent"}]
      }

      assert [%{"id" => "default"}, %{"id" => "incognito"}, %{"id" => "work"}] =
               BrowserProfiles.resolved(settings)
    end

    test "a stored profile cannot shadow a built-in or repeat an id" do
      settings = %{
        "browserProfiles" => [
          %{"id" => "default", "name" => "Mine", "kind" => "persistent"},
          %{"id" => "work", "name" => "Work", "kind" => "persistent"},
          %{"id" => "work", "name" => "Again", "kind" => "persistent"}
        ]
      }

      assert ["default", "incognito", "work"] ==
               Enum.map(BrowserProfiles.resolved(settings), & &1["id"])
    end

    test "only the built-in is incognito" do
      settings = %{
        "browserProfiles" => [%{"id" => "work", "name" => "Work", "kind" => "incognito"}]
      }

      assert %{"kind" => "persistent"} =
               Enum.find(BrowserProfiles.resolved(settings), &(&1["id"] == "work"))
    end

    test "the default falls back to the built-in when it names none" do
      assert BrowserProfiles.default_profile_id(%{"browserDefaultProfileId" => "gone"}) ==
               "default"
    end
  end

  describe "merge/3" do
    test "a skipped cookie with no domain is counted but not named" do
      # A cookie whose domain could not be taken has nothing to name among the
      # skipped domains, but it is still one of the skipped.
      {_jar, imported, skipped, domains} =
        BrowserProfiles.merge(
          [],
          [
            %{"name" => "good", "value" => "v", "domain" => "good.example", "path" => "/"},
            %{"name" => "bad", "value" => "v", "domain" => "", "path" => "/"}
          ],
          @now
        )

      assert {imported, skipped, domains} == {1, 1, []}
    end

    test "an expired cookie is skipped, a session cookie is kept" do
      {jar, imported, skipped, domains} =
        BrowserProfiles.merge(
          [],
          [
            %{
              "name" => "old",
              "value" => "v",
              "domain" => "old.example",
              "expiresAt" => "2020-01-01T00:00:00Z"
            },
            %{"name" => "fresh", "value" => "v", "domain" => "new.example"}
          ],
          @now
        )

      assert [%{"name" => "fresh", "path" => "/"}] = jar
      assert {imported, skipped, domains} == {1, 1, ["old.example"]}
    end

    test "an unknown SameSite choice is skipped, none at all stays absent" do
      {jar, _imported, skipped, _domains} =
        BrowserProfiles.merge(
          [],
          [
            %{"name" => "odd", "value" => "v", "domain" => "a.example", "sameSite" => "whenever"},
            %{"name" => "plain", "value" => "v", "domain" => "a.example"}
          ],
          @now
        )

      assert skipped == 1
      assert [%{"name" => "plain"} = cookie] = jar
      refute Map.has_key?(cookie, "sameSite")
    end
  end
end
