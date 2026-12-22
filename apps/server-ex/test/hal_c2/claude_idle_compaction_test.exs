defmodule HalC2.Claude.IdleCompactionTest do
  use ExUnit.Case, async: true

  alias HalC2.Claude.IdleCompaction

  describe "the choice" do
    test "is the saved choice, else the old switch, else when you return" do
      assert IdleCompaction.global(%{"idleCompaction" => "off"}) == "off"
      assert IdleCompaction.global(%{"compactIdleThreads" => true}) == "beforeCacheExpires"
      assert IdleCompaction.global(%{"compactIdleThreads" => false}) == "onReturn"
      assert IdleCompaction.global(%{}) == "onReturn"
      assert IdleCompaction.global(%{"idleCompaction" => "sometimes"}) == "onReturn"
    end

    test "an instance's own choice wins, and its default is the global one" do
      settings = %{
        "idleCompaction" => "beforeCacheExpires",
        "providers" => %{"claudeAgent" => %{"idleCompaction" => "off"}},
        "providerInstances" => %{
          "work" => %{"driver" => "claudeAgent", "config" => %{"idleCompaction" => "onReturn"}},
          "home" => %{"driver" => "claudeAgent", "config" => %{"idleCompaction" => "default"}}
        }
      }

      assert IdleCompaction.mode(settings, "claudeAgent") == "off"
      assert IdleCompaction.mode(settings, "work") == "onReturn"
      assert IdleCompaction.mode(settings, "home") == "beforeCacheExpires"
      assert IdleCompaction.mode(settings, "other") == "beforeCacheExpires"
    end
  end

  describe "clients that know only the switch" do
    test "read the switch beside the choice" do
      assert %{"idleCompaction" => "beforeCacheExpires", "compactIdleThreads" => true} =
               IdleCompaction.client_view(%{"compactIdleThreads" => true})

      assert %{"idleCompaction" => "off", "compactIdleThreads" => false} =
               IdleCompaction.client_view(%{"idleCompaction" => "off"})
    end

    test "turning the switch on or off picks before the cache expires or never" do
      stored = %{"idleCompaction" => "onReturn"}

      assert IdleCompaction.written(%{"compactIdleThreads" => true}, stored)["idleCompaction"] ==
               "beforeCacheExpires"

      stored = %{"idleCompaction" => "beforeCacheExpires"}

      assert IdleCompaction.written(%{"compactIdleThreads" => false}, stored)["idleCompaction"] ==
               "off"
    end

    test "writing an unchanged switch keeps the stored choice" do
      for mode <- ~w(onReturn beforeCacheExpires off) do
        stored = %{"idleCompaction" => mode}
        written = IdleCompaction.written(IdleCompaction.client_view(stored), stored)
        assert written["idleCompaction"] == mode

        dropped = stored |> IdleCompaction.client_view() |> Map.delete("idleCompaction")
        assert IdleCompaction.written(dropped, stored)["idleCompaction"] == mode
      end
    end

    test "a client that knows the choice writes it as it is" do
      stored = %{"idleCompaction" => "onReturn"}
      settings = %{"idleCompaction" => "beforeCacheExpires", "compactIdleThreads" => false}
      assert IdleCompaction.written(settings, stored) == settings
    end
  end
end
