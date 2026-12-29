defmodule HalC2.SettingsKnownKeysTest do
  # What a client older than the MC writes back (`HalC2.Settings.KnownKeys`), through
  # the RPCs it calls.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  # The overrides the client knows: those of October 2026's schema.
  @overrides ~w(defaultModelSelection defaultThreadEnvMode newWorktreesStartFromOrigin
                defaultAutoPull sourceControlWritingStyle)
  @probe HalC2.Settings.KnownKeys.probe_id()

  setup %{tmp_dir: tmp} do
    Application.put_env(:hal_c2, :home, tmp)
    start_supervised!(HalC2.Settings)
    :ok
  end

  defp store(settings), do: {:ok, _} = HalC2.Settings.update(fn _ -> settings end)

  # A client that edits the JSON it read.
  defp raw(edit), do: save(&edit.(&1))

  # A client that decodes what it read with a schema of `overrides`: it drops the keys
  # it does not know, and the entries that leaves empty, and fills in the older maps.
  defp schema(edit, overrides \\ @overrides) do
    save(fn settings ->
      settings =
        update_in(settings["projectSettingsOverrides"], fn entries ->
          for {id, entry} <- entries,
              entry = Map.take(entry, overrides),
              entry != %{},
              into: %{},
              do: {id, entry}
        end)

      pulls =
        for {id, %{"defaultAutoPull" => on}} <- settings["projectSettingsOverrides"],
            into: %{},
            do: {id, on}

      settings |> Map.put("projectAutoPullOverrides", pulls) |> edit.()
    end)
  end

  defp save(edit) do
    {:ok, %{"settings" => read, "version" => version}} =
      HalC2.Rpc.handle("hal-c2.readSettings", %{})

    assert {:ok, _} =
             HalC2.Rpc.handle("hal-c2.writeSettings", %{
               "settings" => edit.(read),
               "version" => version
             })

    HalC2.Settings.settings()
  end

  defp entry(settings), do: settings["projectSettingsOverrides"]["p"]
  defp put_entry(key, value), do: &put_in(&1, ["projectSettingsOverrides", "p", key], value)
  defp drop_entry(key), do: &elem(pop_in(&1, ["projectSettingsOverrides", "p", key]), 1)

  @stored %{
    "projectSettingsOverrides" => %{
      "p" => %{
        "threadTitleInstructions" => "Short",
        "defaultAutoPull" => false,
        "providerInstances" => %{"codex" => %{"enabled" => false}}
      },
      "q" => %{"agentSandbox" => true}
    }
  }

  test "a client from before the offered source control hosts keeps the switches" do
    switches = %{"gitlab" => true}
    store(%{"offeredSourceControlProviders" => switches})
    raw(&Map.put(&1, "environmentIcon", "a"))

    saved =
      schema(
        &(&1
          |> Map.delete("offeredSourceControlProviders")
          |> Map.put("environmentIcon", "b"))
      )

    assert %{"environmentIcon" => "b", "offeredSourceControlProviders" => ^switches} = saved
  end

  test "an override the client does not know stays, one it knows can be reset" do
    store(@stored)

    settings = schema(put_entry("defaultAutoPull", true))
    assert entry(settings) == %{entry(@stored) | "defaultAutoPull" => true}
    # A project whose every override the client dropped keeps them.
    assert settings["projectSettingsOverrides"]["q"] == %{"agentSandbox" => true}
    refute HalC2.Settings.provider_on?("p", "codex")

    settings = schema(drop_entry("defaultAutoPull"))
    assert entry(settings) == Map.delete(entry(@stored), "defaultAutoPull")
  end

  test "a client that knows an override resets it, whatever else it does not know" do
    store(@stored)
    knows = ["threadTitleInstructions" | @overrides]

    assert entry(schema(drop_entry("threadTitleInstructions"), knows)) ==
             Map.delete(entry(@stored), "threadTitleInstructions")

    # The last override it knows, so its write leaves the project out.
    settings = schema(&update_in(&1["projectSettingsOverrides"], fn e -> Map.delete(e, "p") end))
    assert Map.keys(entry(settings)) == ["providerInstances"]
  end

  test "a client that edits the JSON as it is resets any override" do
    store(@stored)
    assert entry(raw(drop_entry("threadTitleInstructions")))["threadTitleInstructions"] == nil

    settings = raw(&update_in(&1["projectSettingsOverrides"], fn e -> Map.delete(e, "q") end))
    assert Map.keys(settings["projectSettingsOverrides"]) == ["p"]

    refute Map.has_key?(
             raw(&Map.delete(&1, "projectSettingsOverrides")),
             "projectSettingsOverrides"
           )
  end

  # The desktop lists each entry that holds a model as a project overriding the default.
  test "a project's own model is in no other entry a client reads, and can be reset" do
    model = %{"instanceId" => "codex", "model" => "gpt"}
    store(%{"projectSettingsOverrides" => %{"p" => %{"defaultModelSelection" => model}}})

    {:ok, %{"settings" => read}} = HalC2.Rpc.handle("hal-c2.readSettings", %{})

    assert ["p"] =
             for(
               {id, %{"defaultModelSelection" => %{}}} <- read["projectSettingsOverrides"],
               do: id
             )

    assert entry(schema(& &1)) == %{"defaultModelSelection" => model}

    assert entry(schema(& &1, ["newWorktreesStartFromOrigin"])) == %{
             "defaultModelSelection" => model
           }

    assert entry(schema(drop_entry("defaultModelSelection"))) in [nil, %{}]
  end

  test "a document that did not come from a read is taken as it is sent" do
    store(@stored)
    {_, version} = HalC2.Settings.get()

    assert {:ok, _} =
             HalC2.Rpc.handle("hal-c2.writeSettings", %{
               "settings" => %{"projectSettingsOverrides" => %{}},
               "version" => version
             })

    assert HalC2.Settings.settings()["projectSettingsOverrides"] == %{}
  end

  test "the probe is only in what a client reads to write back", %{tmp_dir: tmp} do
    store(@stored)
    settings = schema(&Map.put(&1, "timestampFormat", "24-hour"))

    assert Map.keys(settings["projectSettingsOverrides"]) == ["p", "q"]
    # The older map's entry for the probe is gone with it.
    assert settings["projectAutoPullOverrides"] == %{"p" => false}

    {:ok, shown} = HalC2.Rpc.handle("server.getSettings", %{})
    refute Map.has_key?(shown["projectSettingsOverrides"], @probe)
    refute File.read!(Path.join(tmp, "settings.json")) =~ "hal-c2:"

    # Nor does it leave an empty map in a document that had none.
    store(%{"timestampFormat" => "12-hour"})
    settings = raw(&Map.put(&1, "timestampFormat", "24-hour"))
    refute Map.has_key?(settings, "projectSettingsOverrides")
  end

  test "keys the client drops outside the overrides stay, its resets and removals too" do
    store(%{
      "newSetting" => 1,
      "defaultThreadEnvMode" => "worktree",
      "storageCleanup" => %{"known" => 1, "new" => 2},
      "backgroundActivity" => %{
        "profile" => "custom",
        "baseProfile" => "balanced",
        "new" => 3,
        "overrides" => %{"idleClientTtl" => 1, "new" => 4}
      },
      "providerInstances" => %{
        "codex_work" => %{"driver" => "codex", "displayName" => "Work", "new" => 5},
        "codex_old" => %{"driver" => "codex", "new" => 6}
      },
      "mcpConnectors" => [
        %{"id" => "a", "name" => "A", "url" => "http://a", "new" => 7},
        %{"id" => "b", "name" => "B", "new" => 8}
      ]
    })

    settings =
      schema(fn settings ->
        settings
        |> Map.drop(["newSetting", "defaultThreadEnvMode"])
        |> Map.merge(%{
          "storageCleanup" => %{"known" => 9},
          "backgroundActivity" => %{"profile" => "saver", "overrides" => %{}},
          "providerInstances" => %{"codex_work" => %{"driver" => "codex"}},
          "mcpConnectors" => [%{"id" => "a", "name" => "A"}]
        })
      end)

    assert %{
             "newSetting" => 1,
             "storageCleanup" => %{"known" => 9, "new" => 2},
             "backgroundActivity" => %{
               "profile" => "saver",
               "new" => 3,
               "overrides" => %{"new" => 4}
             },
             "mcpConnectors" => [%{"id" => "a", "name" => "A", "new" => 7}]
           } = settings

    refute Map.has_key?(settings, "defaultThreadEnvMode")
    refute Map.has_key?(settings["backgroundActivity"], "baseProfile")
    refute Map.has_key?(settings["backgroundActivity"]["overrides"], "idleClientTtl")
    refute Map.has_key?(hd(settings["mcpConnectors"]), "url")
    assert settings["providerInstances"] == %{"codex_work" => %{"driver" => "codex", "new" => 5}}
  end

  # A scope is asked for what the write changes, not for what the client could not show.
  test "a key the client dropped from a provider asks for no shell scope" do
    store(%{"providerInstances" => %{"codex_work" => %{"driver" => "codex", "new" => "x"}}})
    {:ok, %{"settings" => read}} = HalC2.Rpc.handle("hal-c2.readSettings", %{})

    older =
      read
      |> put_in(["providerInstances", "codex_work"], %{"driver" => "codex"})
      |> update_in(["projectSettingsOverrides", @probe], &Map.take(&1, @overrides))

    scopes = &HalC2.Rpc.required_scopes("hal-c2.writeSettings", %{"settings" => &1})
    assert scopes.(older) == ["settings:write"]

    assert "terminal:operate" in scopes.(
             put_in(older["providerInstances"]["codex_work"]["config"], %{"binaryPath" => "/x"})
           )
  end
end
