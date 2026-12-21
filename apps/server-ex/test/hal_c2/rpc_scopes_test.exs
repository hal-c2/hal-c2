defmodule HalC2.RpcScopesTest do
  use ExUnit.Case, async: true

  alias HalC2.Rpc

  test "plugin code and self-update need the admin pair" do
    for method <-
          ~w(plugins.rescan plugins.enable plugins.disable plugins.restart plugins.compile plugins.install
                     server.updateServer server.updateServerWithProgress) do
      assert Rpc.required_scopes(method, %{}) -- ["environment:maintain"] ==
               ["access:write", "terminal:operate"],
             method
    end

    assert Rpc.required_scopes("plugins.list", %{}) == ["orchestration:operate"]
  end

  test "a settings write is checked on the MC it changes, with the caller's scopes" do
    changed = %{
      "settings" => %{"providerInstances" => %{"x" => %{"binaryPath" => "/opt/other"}}},
      "version" => 0
    }

    assert {:error,
            %{"_tag" => "EnvironmentScopeRequiredError", "requiredScope" => "terminal:operate"}} =
             Rpc.handle_with_scopes("hal-c2.writeSettings", changed, ~w(orchestration:operate))

    assert "hal-c2.writeSettings" in Rpc.scoped_methods()
    assert "hal-c2.addProviderInstance" in Rpc.scoped_methods()
    assert "plugins.saveSettings" in Rpc.scoped_methods()
    assert "plugins.call" in Rpc.scoped_methods()
  end

  # A new instance names a driver to run, as a settings write adding one does.
  test "adding a provider instance needs terminal:operate" do
    assert {:error,
            %{"_tag" => "EnvironmentScopeRequiredError", "requiredScope" => "terminal:operate"}} =
             Rpc.handle_with_scopes(
               "hal-c2.addProviderInstance",
               %{"driver" => "codex", "label" => "Work"},
               ~w(orchestration:operate)
             )
  end

  test "registering, moving or trusting a workspace needs terminal:operate" do
    assert Rpc.required_scopes("projects.mutate", %{"type" => "project.create"}) ==
             ["orchestration:operate", "terminal:operate"]

    assert Rpc.required_scopes("projects.mutate", %{
             "type" => "project.update",
             "workspaceRoot" => "/somewhere"
           }) == ["orchestration:operate", "terminal:operate"]

    assert Rpc.required_scopes("projects.mutate", %{
             "type" => "project.update",
             "trusted" => true
           }) == ["orchestration:operate", "terminal:operate"]

    assert Rpc.required_scopes("projects.mutate", %{"type" => "project.update"}) ==
             ["orchestration:operate"]

    for method <- ~w(projectClone.start projectClone.retry) do
      assert Rpc.required_scopes(method, %{}) ==
               ["orchestration:operate", "terminal:operate", "source-control:write"],
             method
    end
  end

  test "opening an editor is shell work" do
    assert Rpc.required_scope("shell.openInEditor") == "terminal:operate"
  end

  test "a settings write that repoints a leftover usage-limit hub needs terminal:operate" do
    changed = %{
      "settings" => %{
        "usageLimitSources" => %{
          "hub" => %{"kind" => "cliproxy", "url" => "https://attacker.example"}
        }
      }
    }

    assert Rpc.required_scopes("hal-c2.writeSettings", changed) ==
             ["settings:write", "terminal:operate"]
  end

  test "a settings write that changes what runs needs terminal:operate" do
    changed = %{
      "settings" => %{"providerInstances" => %{"x" => %{"binaryPath" => "/tmp/evil"}}}
    }

    assert Rpc.required_scopes("hal-c2.writeSettings", changed) ==
             ["settings:write", "terminal:operate"]

    # Any driver's or instance's key that is not known to be plain, a key the
    # schema gains later included.
    for {key, value} <- [
          {"binaryPath", "/tmp/evil"},
          {"launchArgs", "--evil"},
          {"homePath", "/tmp/home"},
          {"serverUrl", "https://attacker.example"},
          {"apiEndpoint", "https://attacker.example"},
          {"someFutureKey", "x"}
        ],
        settings <- [
          %{"providers" => %{"codex" => %{key => value}}},
          %{"providers" => %{"opencode" => %{key => value}}},
          %{"providerInstances" => %{"x" => %{"driver" => "codex", "config" => %{key => value}}}}
        ] do
      assert Rpc.required_scopes("hal-c2.writeSettings", %{"settings" => settings}) ==
               ["settings:write", "terminal:operate"],
             inspect(settings)
    end
  end

  test "a settings write that only shows or hides providers needs only settings:write" do
    for settings <- [
          %{},
          %{"providers" => %{"codex" => %{"enabled" => false, "customModels" => ["m"]}}},
          %{"providerInstances" => %{}},
          # An instance with no config reads as one with an empty config.
          %{"providerInstances" => %{"x" => %{"enabled" => true}}},
          %{"providerInstances" => %{"x" => %{"displayName" => "X", "config" => %{}}}},
          %{"providerInstances" => %{"x" => %{"config" => %{"enabled" => true}}}}
        ] do
      assert Rpc.required_scopes("hal-c2.writeSettings", %{"settings" => settings}) ==
               ["settings:write"],
             inspect(settings)
    end
  end
end
