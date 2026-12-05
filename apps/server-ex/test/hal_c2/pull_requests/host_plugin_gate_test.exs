defmodule HalC2.PullRequests.HostPluginGateTest do
  use ExUnit.Case, async: false

  alias HalC2.Plugins
  alias HalC2.PullRequests

  @moduletag :tmp_dir
  @moduletag capture_log: true

  @packages Path.expand("../../../../../plugins", __DIR__)
  @keys [:bundled_plugins, :bundled_packages, :bundled_packages_dir]

  setup %{tmp_dir: dir} do
    saved = Map.new(@keys, &{&1, Application.fetch_env(:hal_c2, &1)})

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)

    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :settings_check_ms, nil)
    Application.put_env(:hal_c2, :bundled_plugins, [])
    Application.put_env(:hal_c2, :bundled_packages, ["github", "forgejo"])
    Application.put_env(:hal_c2, :bundled_packages_dir, @packages)
    start_supervised!(HalC2.Settings)
    :ok
  end

  test "both host packages ship bundled, on by default, on the GitHost kind" do
    assert "github" in HalC2.Plugins.Bundled.packages()
    assert "forgejo" in HalC2.Plugins.Bundled.packages()

    start_supervised!(Plugins)

    for id <- ["github", "forgejo"] do
      assert %{"source" => "bundled", "status" => "running"} = entry(id)
    end

    assert Plugins.git_host("github.com") == "github"
    assert PullRequests.host_plugin_on?("github")
    assert PullRequests.host_plugin_on?("forgejo")
    # A host no package serves is never gated.
    assert PullRequests.host_plugin_on?("gitlab")
  end

  test "the gate map asks the gate once per kind, however many projects share it" do
    parent = self()

    lookup = fn kind ->
      send(parent, {:gate_lookup, kind})
      kind != "github"
    end

    projects =
      for kind <- ["github", "forgejo", "github", "gitlab", "forgejo", "github"],
          do: %{kind: kind}

    gates = PullRequests.host_plugin_gates(projects, lookup)

    # A kind no package serves is absent, so it stays always-on where the
    # map is read; each served kind was asked exactly once.
    assert gates == %{"github" => false, "forgejo" => true}
    assert gate_lookups() == ["forgejo", "github"]
  end

  test "the gate map follows the plugins' switches" do
    start_supervised!(Plugins)
    assert {:ok, _} = Plugins.handle("disable", %{"id" => "github"})

    projects = for kind <- ["github", "github", "forgejo", "gitlab"], do: %{kind: kind}
    assert PullRequests.host_plugin_gates(projects) == %{"github" => false, "forgejo" => true}
  end

  test "turning a host plugin off closes its gate and turning it on opens it" do
    start_supervised!(Plugins)

    assert {:ok, _} = Plugins.handle("disable", %{"id" => "github"})
    refute PullRequests.host_plugin_on?("github")
    assert PullRequests.host_plugin_on?("forgejo")

    assert {:ok, _} = Plugins.handle("enable", %{"id" => "github", "acceptPermissions" => []})
    assert PullRequests.host_plugin_on?("github")
  end

  # The counting lookup above runs in this process, so its messages are
  # already queued when the gate map returns: draining needs no wait.
  defp gate_lookups(acc \\ []) do
    receive do
      {:gate_lookup, kind} -> gate_lookups([kind | acc])
    after
      0 -> Enum.sort(acc)
    end
  end

  defp entry(id) do
    {:ok, %{"plugins" => plugins}} = Plugins.handle("list", %{})
    Enum.find(plugins, &(&1["id"] == id))
  end
end
