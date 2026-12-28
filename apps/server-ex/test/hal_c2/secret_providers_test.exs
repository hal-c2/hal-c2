defmodule HalC2.SecretProvidersTest do
  use ExUnit.Case, async: true

  alias HalC2.SecretProviders

  @work %{
    "kind" => "one_password",
    "label" => "Work",
    "config" => %{"account" => "team.1password.com"}
  }
  @vault %{"kind" => "hashicorp_vault", "label" => "Vault", "config" => %{"token" => "s.x"}}
  @ref %{"provider" => "work", "reference" => "op://vault/item/field"}

  defp claude(variables),
    do: %{"claudeAgent" => %{"driver" => "claudeAgent", "environment" => variables}}

  test "references come from variables, instance config and driver settings" do
    settings = %{
      "providerInstances" =>
        Map.merge(claude([%{"name" => "KEY", "value" => "", "secret" => @ref}]), %{
          "ag" => %{
            "driver" => "antigravity",
            "config" => %{"apiKey" => @ref, "authMethod" => "x"}
          }
        }),
      "providers" => %{"opencode" => %{"serverPassword" => @ref, "serverUrl" => "http://x"}}
    }

    assert Enum.sort(SecretProviders.references(settings)) ==
             [{"ag", @ref}, {"claudeAgent", @ref}, {"opencode", @ref}]
  end

  test "a reference given outside settings says why it cannot be read" do
    settings = %{"secretProviders" => %{"work" => @work, "vault" => @vault}}

    assert SecretProviders.reference_issue(settings, @ref) == nil

    for {reference, reason} <- [
          {%{"provider" => "gone", "reference" => "op://sesame/item/field"},
           "No secret provider \"gone\""},
          {%{"provider" => "work", "reference" => "sesame/item/field"},
           "Use a 1Password reference"},
          {%{"provider" => "vault", "reference" => "sesame/data/item"},
           "is of a kind this MC cannot read"},
          {%{"provider" => "work"}, "needs the provider to read it from"},
          {"op://vault/item/field", "needs the provider to read it from"}
        ] do
      issue = SecretProviders.reference_issue(settings, reference)
      assert issue =~ reason
      # What a card was answered with is not repeated: a refusal is traced.
      refute issue =~ "sesame"
    end
  end

  test "a plugin's references are its own, read while it is on" do
    settings = %{
      "plugins" => %{
        "hubs" => %{"secretReferences" => %{"a" => @ref, "b" => "op://not/a/reference"}},
        "off" => %{"enabled" => false, "secretReferences" => %{"a" => @ref}},
        "bare" => %{"enabled" => true}
      }
    }

    assert SecretProviders.references(settings) == [{{:plugin, "hubs"}, @ref}]
    # No provider instance starts again for a plugin's.
    assert SecretProviders.readers(settings, [@ref]) == []
  end

  test "the readers of a reference include instances that inherit their driver's field" do
    other = %{"provider" => "work", "reference" => "op://vault/other/field"}

    settings = %{
      "providerInstances" =>
        Map.merge(claude([%{"name" => "KEY", "value" => "", "secret" => other}]), %{
          "ocWork" => %{"driver" => "opencode"},
          "ocOwn" => %{"driver" => "opencode", "config" => %{"serverPassword" => "own"}},
          "ag" => %{"driver" => "antigravity", "config" => %{"apiKey" => @ref}}
        }),
      "providers" => %{"opencode" => %{"serverPassword" => @ref}}
    }

    assert Enum.sort(SecretProviders.readers(settings, [@ref])) == ["ag", "ocWork", "opencode"]
    assert SecretProviders.readers(settings, [other]) == ["claudeAgent"]
    assert SecretProviders.readers(settings, []) == []
  end

  test "a client sees an unknown kind without its config and gets it back on write" do
    current = %{"secretProviders" => %{"vault" => @vault, "work" => @work}}
    view = SecretProviders.client_view(current)

    assert view["secretProviders"]["vault"] == Map.delete(@vault, "config")
    assert view["secretProviders"]["work"] == @work
    assert SecretProviders.store(view, current)["secretProviders"] == current["secretProviders"]
  end

  test "a reference variable is always sensitive" do
    settings = %{
      "providerInstances" =>
        claude([%{"name" => "KEY", "value" => "", "sensitive" => false, "secret" => @ref}])
    }

    for doc <- [SecretProviders.client_view(settings), SecretProviders.store(settings, %{})],
        do:
          assert(
            [%{"sensitive" => true}] = doc["providerInstances"]["claudeAgent"]["environment"]
          )
  end

  test "removing a provider clears what reads from it and keeps the rest" do
    personal = %{"provider" => "personal", "reference" => "op://p/i/f"}

    current = %{
      "secretProviders" => %{"work" => @work, "personal" => @work},
      "providerInstances" =>
        claude([
          %{"name" => "A", "value" => "", "secret" => @ref},
          %{"name" => "B", "value" => "", "secret" => personal}
        ]),
      "providers" => %{"opencode" => %{"serverPassword" => @ref, "serverUrl" => "http://x"}},
      "plugins" => %{
        "hubs" => %{"secretReferences" => %{"a" => @ref, "b" => personal}},
        "off" => %{"enabled" => false, "secretReferences" => %{"a" => @ref}}
      }
    }

    next =
      SecretProviders.store(put_in(current, ["secretProviders"], %{"personal" => @work}), current)

    assert [%{"name" => "B"}] = next["providerInstances"]["claudeAgent"]["environment"]
    assert next["providers"]["opencode"] == %{"serverUrl" => "http://x"}

    # A plugin's too, whether or not it is on.
    assert next["plugins"] == %{
             "hubs" => %{"secretReferences" => %{"b" => personal}},
             "off" => %{"enabled" => false, "secretReferences" => %{}}
           }
  end

  describe "validate/2" do
    test "accepts a 1Password provider and its references" do
      next = %{
        "secretProviders" => %{"work" => @work},
        "providerInstances" => claude([%{"name" => "K", "secret" => @ref}])
      }

      assert SecretProviders.validate(next, %{}) == :ok
    end

    test "refuses unknown kinds, bad accounts and a missing config" do
      for {entry, reason} <- [
            {@vault, "kind this MC does not know"},
            {put_in(@work, ["config", "account"], "--help"), "must be a shorthand"},
            {put_in(@work, ["config", "account"], "a b"), "must be a shorthand"},
            {Map.delete(@work, "config"), "needs its 1Password account"},
            {Map.put(@work, "label", " "), "needs a name"}
          ] do
        assert {:error, message} =
                 SecretProviders.validate(%{"secretProviders" => %{"new" => entry}}, %{})

        assert message =~ reason
      end
    end

    test "refuses references to a missing provider or in the wrong syntax" do
      for {ref, reason} <- [
            {%{@ref | "provider" => "gone"}, "No secret provider \"gone\""},
            {%{@ref | "reference" => "vault/item/field"}, "op://vault/item/field"},
            {%{@ref | "reference" => "op://vault"}, "op://vault/item/field"}
          ] do
        next = %{
          "secretProviders" => %{"work" => @work},
          "providerInstances" => claude([%{"name" => "K", "secret" => ref}])
        }

        assert {:error, message} = SecretProviders.validate(next, %{})
        assert message =~ reason
      end
    end

    test "does not hold what the MC already keeps against a write" do
      held = %{"secretProviders" => %{"vault" => @vault}}
      assert SecretProviders.validate(Map.put(held, "confirmThreadArchive", true), held) == :ok
    end
  end
end
