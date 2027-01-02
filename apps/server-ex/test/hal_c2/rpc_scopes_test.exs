defmodule HalC2.RpcScopesTest do
  # One test runs the settings server.
  use ExUnit.Case, async: false

  alias HalC2.{Rpc, Settings}

  defmodule SavedMeanwhile do
    @moduledoc """
    A settings document that saves other settings the first time a key of it is read, which
    is while a write of it is judged.
    """
    @behaviour Access

    defstruct []

    @impl true
    def fetch(document, key) do
      unless Process.put(__MODULE__, true) do
        {settings, version} = HalC2.Settings.get()
        {:ok, _} = HalC2.Settings.put(Map.put(settings, "nativeSubagents", "hal-c2"), version)
      end

      Map.fetch(document, key)
    end

    @impl true
    def get_and_update(document, key, fun), do: Map.get_and_update(document, key, fun)

    @impl true
    def pop(document, key), do: Map.pop(document, key)
  end

  test "plugin code needs the admin pair, and self-update server maintenance too" do
    for method <-
          ~w(plugins.rescan plugins.enable plugins.disable plugins.restart plugins.compile plugins.install) do
      assert Rpc.required_scopes(method, %{}) == ["access:write", "terminal:operate"], method
    end

    for method <- ~w(server.updateServer server.updateServerWithProgress) do
      assert Rpc.required_scopes(method, %{}) ==
               ["access:write", "terminal:operate", "environment:maintain"],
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

  @tag :tmp_dir
  test "a settings write's scopes and version are judged from the same settings", %{tmp_dir: dir} do
    HalC2.Test.Env.put_app(:home, dir)
    start_supervised!(Settings)
    {_settings, version} = Settings.get()

    # The version of the settings saved while this write is judged, not of those it is
    # judged by.
    write = %{"settings" => %SavedMeanwhile{}, "version" => version + 1}

    assert {:error, %{"_tag" => "StaleSettings"}} =
             Rpc.handle_with_scopes("hal-c2.writeSettings", write, ~w(settings:write))

    assert {%{"nativeSubagents" => "hal-c2"}, saved} = Settings.get()
    assert saved == version + 1
  end

  test "an exact grant without providers:manage cannot repoint a provider by a settings write" do
    changed = %{"settings" => %{"providers" => %{"codex" => %{"binaryPath" => "/opt/other"}}}}

    assert {:error,
            %{
              "_tag" => "EnvironmentScopeRequiredError",
              "requiredScope" => "orchestration:operate",
              "requiredPermission" => "providers:manage"
            }} =
             Rpc.handle_with_scopes(
               "hal-c2.writeSettings",
               changed,
               ~w(settings:write terminal:operate)
             )
  end

  test "a project started from a name needs source control's grant, as a git init does" do
    assert Rpc.required_scopes("projects.createNew", %{"name" => "shop"}) ==
             ["orchestration:operate", "source-control:write"]
  end

  test "app template catalog reads need orchestration:read, installs need access:write + terminal:operate, and createApp needs source-control:write" do
    assert Rpc.required_scopes("templates.list", %{}) == ["orchestration:read"]
    assert Rpc.required_scopes("templates.file", %{}) == ["orchestration:read"]

    for method <- ~w(templates.rescan templates.install templates.uninstall) do
      assert Rpc.required_scopes(method, %{}) == ["access:write", "terminal:operate"]
    end

    assert Rpc.required_scopes("templates.createApp", %{
             "templateId" => "desktop-app",
             "name" => "demo"
           }) ==
             ["orchestration:operate", "terminal:operate", "source-control:write"]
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

  test "a project made with scripts needs settings:write, as saving them later does" do
    create = %{"type" => "project.create", "workspaceRoot" => "/somewhere"}

    for scripts <- [nil, []] do
      assert Rpc.required_scopes("projects.mutate", Map.put(create, "scripts", scripts)) ==
               ["orchestration:operate", "terminal:operate"]
    end

    with_scripts = Map.put(create, "scripts", [%{"id" => "test", "command" => "make test"}])

    assert Rpc.required_scopes("projects.mutate", with_scripts) ==
             ["orchestration:operate", "terminal:operate", "settings:write"]

    assert Rpc.required_scopes("projects.mutate", %{"type" => "project.update", "scripts" => []}) ==
             ["orchestration:operate", "settings:write"]
  end

  test "a signed URL to a file on the host needs filesystem:read, as reading it does" do
    for resource <- [
          %{"_tag" => "workspace-file", "threadId" => "t", "path" => "a.png"},
          %{"_tag" => "draft-workspace-file", "cwd" => "/somewhere", "path" => "a.png"},
          %{"_tag" => "media-file", "threadId" => "t", "path" => "/tmp/a.mp4"}
        ] do
      assert Rpc.required_scopes("assets.createUrl", %{"resource" => resource}) ==
               ["orchestration:read", "filesystem:read"],
             resource["_tag"]
    end

    assert Rpc.required_scopes("assets.createUrl", %{
             "resource" => %{"_tag" => "attachment", "attachmentId" => "a"}
           }) == ["orchestration:read"]
  end

  test "answering a card with a secret provider's reference needs terminal:operate, as checking one does" do
    reference = %{"provider" => "work", "reference" => "op://vault/item/field"}
    respond = %{"type" => "runtime-request.respond", "threadId" => "t", "requestId" => "r"}

    needs =
      &Rpc.required_scopes("orchestration.dispatchCommand", Map.put(respond, "answers", &1))

    # Every shape the card takes an answer in.
    for answer <- [reference, [reference], %{"answers" => [reference]}] do
      assert needs.(%{"secret" => answer}) == ["orchestration:operate", "terminal:operate"]
    end

    assert Rpc.required_scopes("server.checkSecretSource", %{"source" => reference}) ==
             ["orchestration:operate", "terminal:operate"]

    for answers <- [%{"secret" => "typed"}, %{"secret" => ["typed"]}, %{"other" => "x"}, nil] do
      assert needs.(answers) == ["orchestration:operate"]
    end

    assert Rpc.required_scopes("orchestration.dispatchCommand", Map.put(respond, "decision", "x")) ==
             ["orchestration:operate"]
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

  test "a settings write that changes what a provider runs needs terminal:operate and providers:manage" do
    changed = %{
      "settings" => %{"providerInstances" => %{"x" => %{"binaryPath" => "/tmp/evil"}}}
    }

    assert Rpc.required_scopes("hal-c2.writeSettings", changed) ==
             ["settings:write", "terminal:operate", "providers:manage"]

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
               ["settings:write", "terminal:operate", "providers:manage"],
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
