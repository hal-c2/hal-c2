defmodule HalC2.SettingsUpdateTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :settings_check_ms, nil)
    on_exit(fn -> Application.delete_env(:hal_c2, :settings_check_ms) end)
    start_supervised!(HalC2.Settings)
    :ok
  end

  test "an update function that raises is refused and the settings server lives on" do
    server = Process.whereis(HalC2.Settings)
    {:ok, version} = HalC2.Settings.update(&Map.put(&1, "a", 1))

    assert {:error, "boom"} = HalC2.Settings.update(fn _ -> raise "boom" end)
    assert {:error, "** (throw) :boom"} = HalC2.Settings.update(fn _ -> throw(:boom) end)
    assert {:error, "** (exit) :boom"} = HalC2.Settings.update(fn _ -> exit(:boom) end)

    assert Process.whereis(HalC2.Settings) == server
    assert HalC2.Settings.get() == {%{"a" => 1}, version}
  end

  test "a file rewritten in place to the same size at once is still read" do
    {:ok, version} = HalC2.Settings.update(&Map.put(&1, "a", 1))
    path = Path.join(HalC2.Paths.config_dir(), "settings.json")
    text = File.read!(path)

    # Written over, not renamed into place: the inode, size and second stay the same.
    File.write!(path, String.replace(text, "1", "2"))
    send(HalC2.Settings, :check)
    # Returns once the check before it has run.
    :sys.get_state(HalC2.Settings)

    assert HalC2.Settings.get() == {%{"a" => 2}, version + 1}
  end

  test "an added instance that changes driver forgets what the old driver read" do
    instance = &put_in(&1, [Access.key("providerInstances", %{}), "work"], %{"driver" => &2})
    {:ok, _} = HalC2.Settings.update(&instance.(&1, "opencode"))
    :persistent_term.put({HalC2.Acp, "work", :models}, [%{"slug" => "old"}])
    on_exit(fn -> HalC2.Acp.forget("work") end)

    {:ok, _} = HalC2.Settings.update(&instance.(&1, "muse"))

    assert :persistent_term.get({HalC2.Acp, "work", :models}, nil) == nil
  end

  test "a save keeps a hand edit the check has not read yet, unless it changes that very setting" do
    {:ok, _} = HalC2.Settings.update(&Map.merge(&1, %{"a" => 1, "b" => 1}))
    {read, version} = HalC2.Settings.get()
    path = Path.join(HalC2.Paths.config_dir(), "settings.json")
    File.write!(path, JSON.encode!(%{"a" => 1, "b" => 2, "hand" => true}))

    assert {:ok, _} = HalC2.Settings.put(Map.merge(read, %{"a" => 9, "b" => 1}), version)
    assert HalC2.Settings.settings() == %{"a" => 9, "b" => 2, "hand" => true}
    assert JSON.decode!(File.read!(path)) == HalC2.Settings.settings()
  end

  test "a hand edit that deletes a plugin's instance ends its hold on the id, on disk too" do
    id = "plugin_probe_work"

    {:ok, _} =
      HalC2.Settings.update(fn _ ->
        %{
          "providerInstances" => %{id => %{"driver" => "codex"}},
          "plugins" => %{"probe" => %{"providerInstances" => [id]}}
        }
      end)

    path = Path.join(HalC2.Paths.config_dir(), "settings.json")

    File.write!(
      path,
      JSON.encode!(%{"plugins" => %{"probe" => %{"providerInstances" => [id]}}})
    )

    send(HalC2.Settings, :check)
    :sys.get_state(HalC2.Settings)

    assert get_in(JSON.decode!(File.read!(path)), ["plugins", "probe", "providerInstances"]) ==
             []

    # A later save starts from the file: the user's instance there is not the plugin's.
    {:ok, _} =
      HalC2.Settings.update(
        &put_in(&1, [Access.key("providerInstances", %{}), id], %{"driver" => "claude"})
      )

    assert get_in(HalC2.Settings.settings(), ["plugins", "probe", "providerInstances"]) == []
  end

  test "an instance deleted by hand while the MC was down ends its plugin's hold as it starts" do
    id = "plugin_probe_work"
    stop_supervised!(HalC2.Settings)
    path = Path.join(HalC2.Paths.config_dir(), "settings.json")
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      JSON.encode!(%{
        "plugins" => %{
          "probe" => %{"providerInstances" => [id], "releasedInstances" => ["plugin_probe_mine"]}
        },
        "providerInstances" => %{"plugin_probe_mine" => %{"driver" => "codex"}}
      })
    )

    start_supervised!(HalC2.Settings)

    assert %{"providerInstances" => [], "releasedInstances" => []} =
             JSON.decode!(File.read!(path))["plugins"]["probe"]

    # An instance the user adds under the id is theirs, not the plugin's.
    {:ok, _} =
      HalC2.Settings.update(
        &put_in(&1, [Access.key("providerInstances", %{}), id], %{"driver" => "claude"})
      )

    assert get_in(HalC2.Settings.settings(), ["plugins", "probe", "providerInstances"]) == []
  end

  test "a client's write leaves a plugin's secret references alone, unless their provider goes" do
    ref = %{"provider" => "work", "reference" => "op://vault/hub/key"}
    config = %{"account" => "team.1password.com"}
    work = %{"kind" => "one_password", "label" => "Work", "config" => config}

    {:ok, _} =
      HalC2.Settings.update(
        &Map.merge(&1, %{
          "secretProviders" => %{"work" => work},
          "plugins" => %{"probe" => %{"enabled" => true, "secretReferences" => %{"a" => ref}}}
        })
      )

    references = fn ->
      get_in(HalC2.Settings.settings(), ["plugins", "probe", "secretReferences"])
    end

    # A copy from before the plugin kept its reference, or one with another in its place.
    for held <- [%{}, %{"a" => %{ref | "reference" => "op://vault/other/key"}}] do
      {read, version} = HalC2.Settings.get()
      stale = put_in(read, ["plugins", "probe", "secretReferences"], held)
      assert {:ok, _} = HalC2.Settings.put(Map.put(stale, "a", map_size(held)), version)
      assert references.() == %{"a" => ref}
    end

    {read, version} = HalC2.Settings.get()
    assert {:ok, _} = HalC2.Settings.put(Map.put(read, "secretProviders", %{}), version)
    assert references.() == %{}
  end

  test "a save over a file that is not valid JSON is refused and leaves the text" do
    {:ok, version} = HalC2.Settings.update(&Map.put(&1, "a", 1))
    path = Path.join(HalC2.Paths.config_dir(), "settings.json")
    File.write!(path, "{oops")

    assert {:error, message} = HalC2.Settings.update(&Map.put(&1, "a", 2))
    assert message =~ "Fix or remove it"
    assert File.read!(path) == "{oops"
    assert HalC2.Settings.get() == {%{"a" => 1}, version}
  end
end
