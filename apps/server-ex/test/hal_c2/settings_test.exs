defmodule HalC2.SettingsTest do
  use ExUnit.Case, async: false

  alias HalC2.Settings

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    start_supervised!(Settings)
    %{path: Path.join(dir, "settings.json")}
  end

  # A write by whoever has just read the settings.
  defp put(settings), do: Settings.put(settings, version())
  defp version, do: elem(Settings.get(), 1)

  test "writes need the version they read; the document survives a restart", %{path: path} do
    assert {%{}, read} = Settings.get()
    :ok = Settings.watch(self())

    doc = %{"enableAssistantStreaming" => false}
    assert {:ok, version} = Settings.put(doc, read)
    assert version == read + 1
    assert_receive {:hal_c2_settings, _, ^doc}

    # Another client's write from the same starting point is refused.
    assert {:error, :stale} = Settings.put(%{"other" => true}, read)
    assert {^doc, ^version} = Settings.get()

    assert %{mode: mode} = File.stat!(path)
    assert Bitwise.band(mode, 0o777) == 0o600

    :ok = stop_supervised(Settings)
    start_supervised!(Settings)
    assert {^doc, _} = Settings.get()
  end

  test "threads continue after restarts unless the user turned that off", %{path: path} do
    off = %{"continueThreadsAfterServerUpdate" => false}
    on = %{"continueThreadsAfterServerUpdate" => true}
    assert Settings.continue_threads?("shop")

    {:ok, _} = put(%{"projectSettingsOverrides" => %{"shop" => off}})
    refute Settings.continue_threads?("shop")
    assert Settings.continue_threads?("docs")

    {:ok, _} = put(Map.put(off, "projectSettingsOverrides", %{"shop" => on}))
    assert Settings.continue_threads?("shop")
    refute Settings.continue_threads?("docs")

    # A file that cannot be read may say off, and so may settings that are not there.
    :ok = stop_supervised(Settings)
    refute Settings.continue_threads?("shop")
    File.write!(path, "{")
    start_supervised!(Settings)
    refute Settings.continue_threads?("shop")
  end

  # A run that counts as far as the last one did must not take a write made on what that
  # one held: the server crashing alone (its heir keeps the table), and the MC restarting.
  for how <- [:crash, :restart] do
    test "a write that read the settings before a #{how} is refused" do
      {_, version} = Settings.get()
      {:ok, read} = Settings.put(%{"enableAssistantStreaming" => false}, version)

      case unquote(how) do
        :crash ->
          :ok = Supervisor.terminate_child(HalC2.Settings.Supervisor, Settings)
          {:ok, _} = Supervisor.restart_child(HalC2.Settings.Supervisor, Settings)

        :restart ->
          :ok = stop_supervised(Settings)
          start_supervised!(Settings)
      end

      {:ok, _} = Settings.update(&Map.put(&1, "environmentIcon", "moon"))
      held = Settings.settings()

      assert {:error, %{"_tag" => "StaleSettings"}} =
               HalC2.Rpc.handle("hal-c2.writeSettings", %{
                 "settings" => %{"enableAssistantStreaming" => true},
                 "version" => read
               })

      assert Settings.settings() == held
    end
  end

  # With no settings server a read answers the defaults, which say nothing of the document
  # the next server starts with.
  test "a write that read the settings before the server started is refused", %{path: path} do
    :ok = stop_supervised(Settings)
    File.write!(path, ~s({"enableAssistantStreaming": false}))
    assert {%{}, 0 = read} = Settings.get()
    start_supervised!(Settings)

    assert {:error, %{"_tag" => "StaleSettings"}} =
             HalC2.Rpc.handle("hal-c2.writeSettings", %{
               "settings" => %{"environmentIcon" => "moon"},
               "version" => read
             })

    assert Settings.settings() == %{"enableAssistantStreaming" => false}
  end

  test "a settings.json saved with a byte-order mark is read, not set aside", %{path: path} do
    :ok = stop_supervised(Settings)
    File.write!(path, "\uFEFF" <> ~s({"enableAssistantStreaming": false}))
    start_supervised!(Settings)

    assert Settings.settings() == %{"enableAssistantStreaming" => false}
  end

  # A project's new model over a hand edit the MC has not noticed: the model it replaces
  # keeps none of its options, and the edit stays.
  test "a changed model selection takes no option from the file's", %{path: path} do
    old = %{"instanceId" => "codex", "model" => "a", "options" => [%{"id" => "effort"}]}
    document = &%{"projectSettingsOverrides" => %{"p" => %{"defaultModelSelection" => &1}}}
    {:ok, _} = put(document.(old))
    File.write!(path, JSON.encode!(Map.put(document.(old), "hand", true)))

    new = %{"instanceId" => "codex", "model" => "b"}
    assert {:ok, _} = put(document.(new))
    assert JSON.decode!(File.read!(path)) == Map.put(document.(new), "hand", true)

    # The file's own model changed too: the client's choice is taken whole.
    File.write!(path, JSON.encode!(document.(Map.put(old, "model", "c"))))
    newer = %{"instanceId" => "codex", "model" => "d", "options" => []}
    assert {:ok, _} = put(document.(newer))
    assert JSON.decode!(File.read!(path)) == document.(newer)

    # The file gained options the client never saw: they were for the file's model.
    plain = %{"instanceId" => "codex", "model" => "e"}
    assert {:ok, _} = put(document.(plain))
    File.write!(path, JSON.encode!(document.(Map.put(old, "model", "f"))))
    last = %{"instanceId" => "codex", "model" => "g"}
    assert {:ok, _} = put(document.(last))
    assert JSON.decode!(File.read!(path)) == document.(last)
  end

  test "a retired streaming mode is read as its nearest, and saved so by the next save",
       %{path: path} do
    :ok = stop_supervised(Settings)

    document = fn mode ->
      %{
        "responseStreamingMode" => mode,
        "projectSettingsOverrides" => %{"p" => %{"responseStreamingMode" => mode, "new" => 1}}
      }
    end

    text = JSON.encode!(document.("token"))
    File.write!(path, text)
    start_supervised!(Settings)
    current = document.("paragraph")
    assert {^current, version} = Settings.get()
    assert File.read!(path) == text

    # A hand edit back to it changes nothing; the next save writes what is read.
    File.write!(path, text <> "\n")
    send(Settings, :check)
    :sys.get_state(Settings)
    assert {^current, ^version} = Settings.get()

    assert {:ok, _} = put(Map.put(document.("token"), "other", true))
    assert JSON.decode!(File.read!(path)) == Map.put(current, "other", true)
  end

  test "a client that makes a second default action run on settle takes it from the first" do
    action = &%{"id" => &1, "name" => &1, "command" => "x", "runOnSettle" => true}
    {:ok, _} = put(%{"defaultProjectScripts" => [action.("a")]})
    {:ok, _} = put(%{"defaultProjectScripts" => [action.("a"), action.("b")]})
    {settings, _} = Settings.get()

    assert [false, true] =
             for(script <- settings["defaultProjectScripts"], do: script["runOnSettle"])
  end

  # What was chosen is told from what the client had, not from what the file has by now.
  test "a client's choice of settle action wins over one the file got meanwhile", %{path: path} do
    action = &%{"id" => &1, "name" => &1, "command" => "x", "runOnSettle" => &2}
    {:ok, _} = put(%{"defaultProjectScripts" => [action.("a", true), action.("b", false)]})
    edited = %{"defaultProjectScripts" => [action.("a", false), action.("b", true)]}
    File.write!(path, JSON.encode!(edited))

    {:ok, _} = put(%{"defaultProjectScripts" => [action.("a", true), action.("b", true)]})

    assert %{"defaultProjectScripts" => [%{"runOnSettle" => false}, %{"runOnSettle" => true}]} =
             JSON.decode!(File.read!(path))
  end

  test "a settle action the MC saves wins over one the file got meanwhile", %{path: path} do
    action = &%{"id" => &1, "name" => &1, "command" => "x", "runOnSettle" => &2}
    {:ok, _} = put(%{"defaultProjectScripts" => [action.("a", false), action.("b", true)]})
    edited = %{"defaultProjectScripts" => [action.("a", true), action.("b", false)]}
    File.write!(path, JSON.encode!(edited))

    chosen = [action.("a", true), action.("b", true)]
    {:ok, _} = Settings.update(&Map.put(&1, "defaultProjectScripts", chosen))

    assert %{"defaultProjectScripts" => [%{"runOnSettle" => false}, %{"runOnSettle" => true}]} =
             JSON.decode!(File.read!(path))
  end

  # The secret goes from the store; the file the user edited or removed stays theirs.
  describe "secrets taken out by hand are forgotten, not written about," do
    setup %{tmp_dir: dir} do
      {:ok, _} =
        put(%{
          "providers" => %{"opencode" => %{"serverPassword" => "pw-1"}},
          "providerInstances" => %{
            "work" => %{
              "driver" => "claudeAgent",
              "environment" => [%{"name" => "TOKEN", "value" => "sk-1", "sensitive" => true}]
            }
          }
        })

      secrets = fn -> Path.wildcard(Path.join(dir, "**/secrets/*.bin")) end
      assert [_, _] = secrets.()
      %{secrets: secrets}
    end

    test "in an edit", %{path: path, secrets: secrets} do
      File.write!(path, ~s({"other": true}\n\n))
      send(Settings, :check)
      :sys.get_state(Settings)

      assert {%{"other" => true}, _} = Settings.get()
      assert secrets.() == []
      assert File.read!(path) == ~s({"other": true}\n\n)
    end

    test "in an edit made while the MC was down", %{path: path, secrets: secrets} do
      :ok = stop_supervised(Settings)

      edited =
        ~s({"providers": {"opencode": {"serverPassword": ""}}, "providerInstances": {"work": ) <>
          ~s({"driver": "claudeAgent", "environment": [{"name": "TOKEN", "value": "plain"}]}}}\n\n)

      File.write!(path, edited)
      start_supervised!(Settings)

      assert secrets.() == []
      assert File.read!(path) == edited
    end

    # Still missing at a second check, it is a machine starting over.
    test "in a file removed", %{path: path, secrets: secrets} do
      File.rm!(path)
      for _ <- 1..2, do: send(Settings, :check)
      :sys.get_state(Settings)

      assert {settings, _} = Settings.get()
      assert settings == %{}
      assert secrets.() == []
      refute File.exists?(path)
    end
  end

  # A settings.json that is a link into a dotfiles repository is written where the link
  # leads, through a temporary file beside that target, and stays a link.
  test "a save through a symbolic link rewrites the target and keeps the link", %{
    tmp_dir: dir,
    path: path
  } do
    dotfiles = Path.join(dir, "dotfiles")
    File.mkdir_p!(dotfiles)
    target = Path.join(dotfiles, "settings.json")
    File.write!(target, "{}")
    File.ln_s!(target, path)

    assert {:ok, _} = put(%{"enableAssistantStreaming" => false})

    assert {:ok, %{type: :symlink}} = File.lstat(path)
    assert %{"enableAssistantStreaming" => false} = JSON.decode!(File.read!(target))
    assert File.ls!(dotfiles) == ["settings.json"]
  end

  # A dotfiles folder is the user's, so a `<file>.tmp` there can be theirs: the save
  # stages under a name of HAL-C2's own and leaves it alone.
  test "a save through a link leaves the user's .tmp beside the target", %{
    tmp_dir: dir,
    path: path
  } do
    dotfiles = Path.join(dir, "dotfiles")
    File.mkdir_p!(dotfiles)
    target = Path.join(dotfiles, "settings.json")
    File.write!(target, "{}")
    File.ln_s!(target, path)
    theirs = Path.join(dotfiles, "settings.json.tmp")
    File.write!(theirs, "the user's")

    assert {:ok, _} = put(%{"enableAssistantStreaming" => false})

    assert File.read!(theirs) == "the user's"
    assert %{"enableAssistantStreaming" => false} = JSON.decode!(File.read!(target))
    assert Enum.sort(File.ls!(dotfiles)) == ["settings.json", "settings.json.tmp"]
  end

  # The system reads `hop/..` as the parent of where `hop` leads, not of `hop`, so a save
  # through a link whose target goes back up past another link lands where reads find it.
  test "a save through a link whose target climbs out of another link writes what is read",
       %{tmp_dir: dir, path: path} do
    File.mkdir_p!(Path.join([dir, "dotfiles", "subdir"]))
    target = Path.join([dir, "dotfiles", "actual.json"])
    File.write!(target, "{}")
    File.ln_s!("dotfiles/subdir", Path.join(dir, "hop"))
    File.ln_s!("hop/../actual.json", path)

    assert {:ok, _} = put(%{"a" => 1})

    assert {:ok, %{type: :symlink}} = File.lstat(path)
    assert %{"a" => 1} = JSON.decode!(File.read!(path))
    assert %{"a" => 1} = JSON.decode!(File.read!(target))
    refute File.exists?(Path.join(dir, "actual.json"))
  end

  # A member's records the MC cannot write (the records file's temporary name is taken by
  # a folder) are not merged, and the failure removes only what it wrote: a `.tmp`
  # beside the settings link's target is the user's own.
  test "a merge that cannot be written leaves the user's file beside the target",
       %{tmp_dir: dir, path: path} do
    dotfiles = Path.join(dir, "dotfiles")
    File.mkdir_p!(dotfiles)
    target = Path.join(dotfiles, "prefs.json")
    File.write!(target, "{}")
    File.ln_s!(target, path)
    theirs = Path.join(dotfiles, "prefs.json.tmp")
    File.write!(theirs, "the user's")
    File.mkdir_p!(Path.join(dir, "settings-shared.json.hal-c2.tmp"))

    at = System.os_time(:millisecond)
    rule = %{"key" => "mod+k", "command" => "commandPalette.toggle"}

    ExUnit.CaptureLog.capture_log(fn ->
      Settings.merge_shared(%{
        "keybindings" => %{"at" => at, "by" => "zz", "value" => [rule]},
        "defaultRuntimeMode" => %{"at" => at, "by" => "zz", "value" => "full-access"}
      })

      :sys.get_state(Settings)
    end)

    assert File.read!(theirs) == "the user's"
    assert Enum.sort(File.ls!(dotfiles)) == ["prefs.json", "prefs.json.tmp"]
    assert File.read!(target) == "{}"
    assert Settings.settings() == %{}
    refute File.exists?(HalC2.Keybindings.path())
  end

  # Linux follows 40 links in one path and refuses the 41st (ELOOP); so does a save.
  test "a save follows as many links as the system does", %{tmp_dir: tmp, path: path} do
    # The system counts every link in the whole path, so a scratch folder that sits under
    # a link (a symlinked TMPDIR) would use some of the 40: work from its resolved place.
    dir = HalC2.Paths.canonical(tmp)
    path = Path.join(dir, Path.basename(path))
    Application.put_env(:hal_c2, :home, dir)
    :ok = stop_supervised(Settings)
    start_supervised!(Settings)
    target = Path.join(dir, "dotfiles.json")
    File.write!(target, "{}")

    last =
      Enum.reduce(40..2//-1, target, fn n, to ->
        link = Path.join(dir, "link-#{n}")
        File.ln_s!(to, link)
        link
      end)

    File.ln_s!(last, path)
    assert {:ok, _} = put(%{"a" => 1})
    assert %{"a" => 1} = JSON.decode!(File.read!(target))

    File.rm!(path)
    File.ln_s!(path <> ".41", path)
    File.ln_s!(last, path <> ".41")
    assert {:error, :eloop} = File.read(path)

    assert {:error, %{"_tag" => "ServerSettingsError"}} =
             HalC2.Rpc.handle("hal-c2.writeSettings", %{
               "settings" => %{"a" => 2},
               "version" => version()
             })

    assert %{"a" => 1} = JSON.decode!(File.read!(target))
  end

  # Two clients adding the same provider instance (#2272): each reads, adds and writes
  # back at the version it read. The second write is refused as stale, so its re-read
  # finds the id taken and its add, which never writes over an instance, stops there.
  test "of two clients adding the same instance, the second is refused and finds it taken" do
    write = &HalC2.Rpc.handle("hal-c2.writeSettings", %{"settings" => &1, "version" => &2})

    add = fn settings, entry ->
      put_in(settings, ["providerInstances"], %{"codex_work" => entry})
    end

    desktop = %{"driver" => "codex", "enabled" => true, "displayName" => "Desktop"}
    phone = %{"driver" => "codex", "enabled" => true, "displayName" => "Phone"}

    {:ok, %{"settings" => read, "version" => version}} =
      HalC2.Rpc.handle("hal-c2.readSettings", %{})

    assert {:ok, %{"version" => _}} = write.(add.(read, phone), version)

    assert {:error, %{"_tag" => "StaleSettings"}} = write.(add.(read, desktop), version)
    assert {:ok, %{"settings" => again}} = HalC2.Rpc.handle("hal-c2.readSettings", %{})
    assert again["providerInstances"]["codex_work"] == phone
  end

  # A watcher that outlived a crash of Settings hears both files the next run read, the
  # keybinding rules included: the restart is the only push an edit made meanwhile gets.
  test "watchers kept across a crash hear the settings and rules the next run read" do
    :ok = Settings.watch(self())
    :ok = Supervisor.terminate_child(HalC2.Settings.Supervisor, Settings)

    path = HalC2.Keybindings.path()
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, JSON.encode!([%{"key" => "mod+k", "command" => "commandPalette.toggle"}]))
    {:ok, _} = Supervisor.restart_child(HalC2.Settings.Supervisor, Settings)

    assert_receive {:hal_c2_settings, _, %{}}
    assert_receive {:hal_c2_keybindings, _, [%{"key" => "mod+k"}]}

    doc = %{"enableAssistantStreaming" => false}
    assert {:ok, _} = put(doc)
    assert_receive {:hal_c2_settings, _, ^doc}
  end

  test "watchers kept across a crash hear a rules file that cannot be used as no rules" do
    rule = %{"key" => "mod+k", "command" => "commandPalette.toggle"}
    {:ok, _} = HalC2.Keybindings.upsert(rule)
    :ok = Settings.watch(self())
    shared = Settings.shared_records()
    :ok = Supervisor.terminate_child(HalC2.Settings.Supervisor, Settings)

    # Down, it still answers with what it last took up.
    assert HalC2.Keybindings.rules() == [rule]
    File.write!(HalC2.Keybindings.path(), "[{")

    ExUnit.CaptureLog.capture_log(fn ->
      {:ok, _} = Supervisor.restart_child(HalC2.Settings.Supervisor, Settings)
      assert_receive {:hal_c2_keybindings, _, []}
    end)

    assert %{rules: [], issues: [_]} = HalC2.Keybindings.config()
    assert Settings.shared_records() == shared

    File.write!(HalC2.Keybindings.path(), JSON.encode!([rule]))
    send(Settings, :check)
    assert_receive {:hal_c2_keybindings, _, [^rule]}
    assert Settings.shared_records() == shared
  end

  # Settings over its restart limit, or its heir exiting, restarts `HalC2.Settings.Supervisor`
  # and the heir under it: the root heir keeps the watchers (remote sockets among them,
  # which never watch again) through that too.
  test "a watcher kept across a restart of Settings' supervisor hears every later change" do
    :ok = stop_supervised(Settings)
    start_supervised!(HalC2.Heir)
    start_supervised!(Settings)
    :ok = Settings.watch(self())

    :ok = stop_supervised(Settings)
    start_supervised!(Settings)
    assert_receive {:hal_c2_settings, _, %{}}

    for streaming <- [true, false] do
      doc = %{"enableAssistantStreaming" => streaming}
      assert {:ok, _} = put(doc)
      assert_receive {:hal_c2_settings, _, ^doc}
    end
  end

  test "the settings last published stay readable while Settings is down" do
    doc = %{"enableAssistantStreaming" => false}
    assert {:ok, version} = put(doc)
    :ok = Supervisor.terminate_child(HalC2.Settings.Supervisor, Settings)

    assert Settings.try_get() == {:ok, {doc, version}}
    assert Settings.settings() == doc

    {:ok, _} = Supervisor.restart_child(HalC2.Settings.Supervisor, Settings)
    assert Settings.settings() == doc
  end

  test "watching and unwatching while Settings is down takes effect when it is back" do
    dropped = make_ref()
    kept = make_ref()
    added = make_ref()

    :ok = Settings.watch(self(), dropped)
    :ok = Settings.watch(self(), kept)
    :ok = Supervisor.terminate_child(HalC2.Settings.Supervisor, Settings)

    :ok = Settings.unwatch(self(), dropped)
    :ok = Settings.watch(self(), added)
    {:ok, _} = Supervisor.restart_child(HalC2.Settings.Supervisor, Settings)

    assert_receive {:hal_c2_watched, refs, {:hal_c2_settings, _, %{}}}
    assert Enum.sort(refs) == Enum.sort([kept, added])
    assert_receive {:hal_c2_watched, kb_refs, {:hal_c2_keybindings, _, []}}
    assert Enum.sort(kb_refs) == Enum.sort([kept, added])

    doc = %{"enableAssistantStreaming" => false}
    assert {:ok, _} = put(doc)
    assert_receive {:hal_c2_watched, next_refs, {:hal_c2_settings, _, ^doc}}
    assert Enum.sort(next_refs) == Enum.sort([kept, added])
  end

  test "a watcher that dies while Settings is down is cleaned up once it is back" do
    parent = self()

    watcher =
      spawn(fn ->
        :ok = Settings.watch(self())
        send(parent, :watching)
        receive do: (:stop -> :ok)
      end)

    assert_receive :watching
    mon = Process.monitor(watcher)

    :ok = Supervisor.terminate_child(HalC2.Settings.Supervisor, Settings)
    send(watcher, :stop)
    assert_receive {:DOWN, ^mon, :process, ^watcher, :normal}

    {:ok, _} = Supervisor.restart_child(HalC2.Settings.Supervisor, Settings)
    # Drain so the immediate `:DOWN` from re-monitoring the dead pid is handled.
    state = :sys.get_state(Settings)
    refute Map.has_key?(state.watchers, watcher)
    assert :ets.match_object(HalC2.Settings.Watchers, {{:sub, watcher, :_}, :_}) == []
  end

  test "a leftover legacy hub key in plain text is sealed, never what a client reads", %{
    path: path
  } do
    plain = "plain-" <> "legacy-key"

    sealed_path =
      Path.join([
        HalC2.Paths.data_dir(),
        "secrets",
        "usage-limit-source-#{Base.url_encode64("hub-old", padding: false)}.bin"
      ])

    legacy = %{
      "usageLimitSources" => %{
        "hub-old" => %{
          "kind" => "cliproxy",
          "url" => "https://hub.example",
          "managementKey" => plain
        }
      }
    }

    # The save path.
    assert {:ok, _} = put(legacy)
    settings = Settings.settings()
    assert settings["usageLimitSources"]["hub-old"]["managementKey"] == "••••••"
    refute File.read!(path) =~ plain
    assert File.read!(sealed_path) == plain

    # The bundled migration's landing place is sealed the same way, so
    # moving the core key there can never put a plain key in that setting.
    plain2 = "plain-" <> "legacy-hubs-key"

    moved = %{
      "plugins" => %{
        "cliproxyapi" => %{
          "settings" => %{
            "legacyHubs" => %{
              "hub-new" => %{
                "kind" => "cliproxy",
                "url" => "https://hub.example",
                "managementKey" => plain2
              }
            }
          }
        }
      }
    }

    # As the bundled migration writes it: through the host's own update.
    {:ok, _} = Settings.update(fn _ -> moved end)
    {settings, _version} = Settings.get()

    assert get_in(settings, [
             "plugins",
             "cliproxyapi",
             "settings",
             "legacyHubs",
             "hub-new",
             "managementKey"
           ]) == "••••••"

    refute File.read!(path) =~ plain2

    sealed2 =
      Path.join([
        HalC2.Paths.data_dir(),
        "secrets",
        "usage-limit-source-#{Base.url_encode64("hub-new", padding: false)}.bin"
      ])

    assert File.read!(sealed2) == plain2

    # The startup path: a key written by hand while the MC was down.
    :ok = stop_supervised(Settings)
    File.write!(path, JSON.encode!(legacy))
    File.rm!(sealed_path)
    start_supervised!(Settings)
    settings = Settings.settings()
    assert settings["usageLimitSources"]["hub-old"]["managementKey"] == "••••••"
    refute File.read!(path) =~ plain
    assert File.read!(sealed_path) == plain
  end

  test "a write queued by the release before writers were named is the plugin host's from its process, else a client's" do
    doc = %{"enableAssistantStreaming" => false}
    read = version()
    assert {:ok, version} = GenServer.call(Settings, {:put, doc, read})
    assert {:error, :stale} = GenServer.call(Settings, {:put, %{"other" => true}, read})

    off = Map.put(doc, "plugins", %{"jira-tools" => %{"enabled" => false}})

    assert {:error, %{"_tag" => "ServerSettingsError"}} =
             GenServer.call(Settings, {:put, off, version})

    assert {^doc, ^version} = Settings.get()

    test = self()

    host =
      spawn_link(fn ->
        Process.register(self(), HalC2.Plugins)
        send(test, :registered)
        receive do: (:write -> send(test, GenServer.call(Settings, {:put, off, version})))
      end)

    assert_receive :registered
    send(host, :write)
    assert_receive {:ok, version}
    assert {^off, ^version} = Settings.get()
  end

  test "an agent sandbox host that names no host is refused when written, not once held" do
    assert Settings.validate(%{"agentSandboxAllowedHosts" => ["https://example.com/"]}) == :ok

    project = fn hosts ->
      %{"projectSettingsOverrides" => %{"p1" => %{"agentSandboxAllowedHosts" => hosts}}}
    end

    assert {:error, %{"_tag" => "ServerSettingsError", "message" => message}} =
             Settings.validate(project.(["example.com", "not a host"]))

    assert message =~ ~s("not a host" is not a host)

    # One already in settings.json is the user's to fix; it holds no other change back.
    {:ok, _} = put(project.(["not a host"]))
    assert Settings.validate(Map.put(project.(["not a host"]), "other", true)) == :ok
  end

  test "snooze options are kept to one to eight a client can read; a reset drops them" do
    write = &HalC2.Rpc.handle("hal-c2.writeSettings", %{"settings" => &1, "version" => version()})
    option = &%{"kind" => "after", "minutes" => &1}
    eight = Enum.map(1..8, option)

    assert {:ok, _} = write.(%{"snoozeOptions" => eight})
    assert Settings.settings()["snoozeOptions"] == eight

    for refused <- [
          eight ++ [option.(9)],
          [],
          [option.(0)],
          [option.(30 * 24 * 60 + 1)],
          [%{"kind" => "at", "day" => "someday", "time" => "09:00"}],
          [%{"kind" => "at", "day" => "today", "time" => "9:00"}],
          ["In 1 hour"],
          "In 1 hour"
        ] do
      assert {:error, %{"_tag" => "ServerSettingsError", "message" => _}} =
               write.(%{"snoozeOptions" => refused})
    end

    assert Settings.settings()["snoozeOptions"] == eight

    at = %{"kind" => "at", "day" => "monday", "time" => "18:00", "id" => "kept"}
    assert {:ok, _} = write.(%{"snoozeOptions" => [at]})
    assert {:ok, _} = write.(%{})
    refute Map.has_key?(Settings.settings(), "snoozeOptions")
  end

  test "agents use the provider's own subagents until the setting says HAL-C2 workers" do
    refute Settings.hal_c2_subagents?()

    {:ok, _} = put(%{"nativeSubagents" => "hal-c2"})
    assert Settings.hal_c2_subagents?()

    {:ok, _} = put(%{"nativeSubagents" => "provider"})
    refute Settings.hal_c2_subagents?()
  end

  test "pull request wakes are on until the setting turns them off" do
    assert Settings.pull_request_wakes?()

    {:ok, _} = put(%{"pullRequestWakesEnabled" => false})
    refute Settings.pull_request_wakes?()

    {:ok, _} = put(%{"pullRequestWakesEnabled" => true})
    assert Settings.pull_request_wakes?()
  end

  test "settings stay readable while the settings server cannot answer" do
    doc = %{"enableAssistantStreaming" => false}
    assert {:ok, version} = put(doc)

    :ok = :sys.suspend(Settings)
    assert {^doc, ^version} = Settings.get()
    :ok = :sys.resume(Settings)
  end

  test "a project's overrides apply over the environment's, except models on disabled providers" do
    settings = %{
      "enableAgentBrowserAccess" => true,
      "worktreeSubmodules" => "recursive",
      "textGenerationModelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "providerInstances" => %{"claudeAgent" => %{"enabled" => false}},
      "projectSettingsOverrides" => %{
        "p1" => %{
          "enableAgentBrowserAccess" => false,
          "worktreeSubmodules" => "none",
          "textGenerationModelSelection" => %{"instanceId" => "claudeAgent", "model" => "haiku"},
          "notScoped" => 1
        }
      }
    }

    resolved = HalC2.Settings.resolve(settings, "p1")
    assert resolved["enableAgentBrowserAccess"] == false
    assert resolved["worktreeSubmodules"] == "none"
    assert resolved["textGenerationModelSelection"]["instanceId"] == "codex"
    refute Map.has_key?(resolved, "notScoped")
    assert HalC2.Settings.resolve(settings, "p2") == settings
    assert HalC2.Settings.resolve(settings, nil) == settings
  end

  test "a project's own provider switch wins either way; without one the environment's applies" do
    settings = %{
      "providers" => %{"codex" => %{"enabled" => false}},
      "providerInstances" => %{"codex-work" => %{"driver" => "codex"}},
      "projectSettingsOverrides" => %{
        "on" => %{"providerInstances" => %{"codex" => %{"enabled" => true}}},
        "off" => %{"providerInstances" => %{"codex-work" => %{"enabled" => false}}}
      }
    }

    assert Settings.provider_on?(settings, "on", "codex")
    refute Settings.provider_on?(settings, "other", "codex")
    refute Settings.provider_on?(settings, nil, "codex")
    assert Settings.provider_off(settings, "other", "codex") =~ "turned off on this MC"

    # An instance without an `enabled` of its own is on, whatever its driver's says.
    assert Settings.provider_on?(settings, "other", "codex-work")
    assert Settings.provider_off(settings, "off", "codex-work") =~ "turned off for this project"
    assert Settings.provider_off(settings, "on", "codex") == nil

    assert Settings.provider_on_in_a_project?(settings, "codex")
    refute Settings.provider_on_in_a_project?(settings, "codex-work")

    # What reads the resolved document (text generation) sees the project's switch.
    assert Settings.resolve(settings, "on")["providers"]["codex"]["enabled"] == true

    assert Settings.resolve(settings, "off")["providerInstances"]["codex-work"]["enabled"] ==
             false
  end

  test "a provider the project turned off keeps the project's reason; one off on the MC says only that" do
    assert {:ok, _} =
             put(%{
               "projectSettingsOverrides" => %{
                 "off" => %{"providerInstances" => %{"codex-work" => %{"enabled" => false}}}
               }
             })

    entry = %{"instanceId" => "codex-work", "enabled" => true, "status" => "ready"}
    [off] = Settings.providers_for("off", [entry])

    assert off["enabled"] == false
    assert off["message"] =~ "turned off for this project"
    assert Settings.disabled_reason(off) == off["message"]
    assert HalC2.Mcp.Tools.Threads.constraints(off) == [off["message"]]

    [on] = Settings.providers_for("other", [entry])
    assert on == entry
    assert Settings.disabled_reason(on) == nil

    env_off = %{"instanceId" => "codex", "enabled" => false}
    assert Settings.disabled_reason(env_off) == "Provider instance is disabled."
    assert HalC2.Mcp.Tools.Threads.constraints(env_off) == ["Provider instance is disabled."]
  end

  test "a provider the policy does not allow is off for every project, and says who says so" do
    dir = HalC2.Test.TmpDir.create!()
    on_exit(fn -> File.rm_rf!(dir) end)

    assert {:ok, _} =
             put(%{
               "providerInstances" => %{
                 "cursor-work" => %{"driver" => "cursor", "enabled" => true}
               }
             })

    limits = %{"providers" => %{"allowedDrivers" => ["claudeAgent", "codex"]}}
    HalC2.Test.Policy.deploy(dir, HalC2.Test.Policy.document(%{}, %{"limits" => limits}))
    :ok = HalC2.ManagedPolicy.load()
    settings = Settings.settings()

    for id <- ~w(cursor cursor-work grok) do
      refute Settings.provider_on?(settings, "p", id)
      assert Settings.provider_off(settings, nil, id) =~ "Acme's policy does not allow"
      entry = %{"instanceId" => id, "enabled" => false}
      assert Settings.disabled_reason(entry) =~ "Acme's policy does not allow"
    end

    assert Settings.provider_off(settings, nil, "codex") == nil
    # It is still the user's, for when the policy goes.
    assert settings["providerInstances"]["cursor-work"]["enabled"] == true
  end

  test "an instance's driver setting is its own, else its driver's, and blank is unset" do
    assert {:ok, _} =
             put(%{
               "providers" => %{"codex" => %{"launchArgs" => "--strict-config"}},
               "providerInstances" => %{
                 "codex_work" => %{"driver" => "codex", "config" => %{"launchArgs" => "-c a=1"}},
                 "codex_home" => %{"driver" => "codex", "config" => %{"launchArgs" => "  "}}
               }
             })

    assert Settings.instance_setting("codex_work", "launchArgs") == "-c a=1"
    assert Settings.instance_setting("codex_home", "launchArgs") == "--strict-config"
    assert Settings.instance_setting("codex", "launchArgs") == "--strict-config"
    assert Settings.instance_setting("claudeAgent", "launchArgs") == nil
    assert Settings.instance_setting(nil, "launchArgs") == nil
  end

  test "an instance's binary path replaces the executable of its command" do
    assert {:ok, _} =
             put(%{
               "providers" => %{"codex" => %{"binaryPath" => " /opt/codex/bin/codex "}},
               "providerInstances" => %{
                 "codex_work" => %{
                   "driver" => "codex",
                   "config" => %{"binaryPath" => "~/bin/codex"}
                 }
               }
             })

    assert Settings.instance_command("codex", ["codex", "app-server"]) ==
             ["/opt/codex/bin/codex", "app-server"]

    assert Settings.instance_command("codex_work", ["codex", "app-server"]) ==
             [Path.join(HalC2.Paths.user_home(), "bin/codex"), "app-server"]

    assert Settings.instance_command("claudeAgent", ["claude"]) == ["claude"]
  end

  describe "sensitive provider variables" do
    defp instance(variables),
      do: %{
        "providerInstances" => %{
          "claudeAgent_work" => %{"driver" => "claudeAgent", "environment" => variables}
        }
      }

    defp variables,
      do: Settings.settings()["providerInstances"]["claudeAgent_work"]["environment"]

    test "are sealed on write, kept by a redacted write-back and read for the agent", %{
      path: path
    } do
      token = %{"name" => "ANTHROPIC_AUTH_TOKEN", "value" => "sk-1", "sensitive" => true}
      plain = %{"name" => "BASE", "value" => "https://x", "sensitive" => false}
      assert {:ok, _} = put(instance([token, plain]))

      assert [%{"name" => "ANTHROPIC_AUTH_TOKEN", "value" => "", "valueRedacted" => true}, ^plain] =
               variables()

      refute File.read!(path) =~ "sk-1"

      assert Settings.instance_env("claudeAgent_work") == %{
               "ANTHROPIC_AUTH_TOKEN" => "sk-1",
               "BASE" => "https://x"
             }

      # A client sends back what it read: the stored value stays.
      assert {:ok, _} = put(Settings.settings())
      assert Settings.instance_env("claudeAgent_work")["ANTHROPIC_AUTH_TOKEN"] == "sk-1"

      # A new value replaces it.
      assert {:ok, _} = put(instance([%{token | "value" => "sk-2"}]))
      assert Settings.instance_env("claudeAgent_work") == %{"ANTHROPIC_AUTH_TOKEN" => "sk-2"}
    end

    test "a name with a trailing newline is refused, as the desktop refuses it" do
      assert :ok = Settings.validate(instance([%{"name" => "FOO", "value" => "x"}]))
      assert {:error, _} = Settings.validate(instance([%{"name" => "FOO\n", "value" => "x"}]))
    end

    test "a removed or plain variable forgets its secret", %{tmp_dir: dir} do
      token = %{"name" => "TOKEN", "value" => "sk-1", "sensitive" => true}
      assert {:ok, _} = put(instance([token]))
      assert [_] = Path.wildcard(Path.join(dir, "**/secrets/provider-env-*.bin"))

      assert {:ok, _} = put(instance([]))
      assert [] = Path.wildcard(Path.join(dir, "**/secrets/provider-env-*.bin"))
      assert Settings.instance_env("claudeAgent_work") == %{}
    end

    test "a redacted variable with nothing stored under its name is saved as unset", %{
      tmp_dir: dir
    } do
      token = %{"name" => "API_KEY", "value" => "sk-1", "sensitive" => true}
      assert {:ok, _} = put(instance([token]))

      # A client renamed the stored row without a new value.
      renamed = %{
        "name" => "OPENAI_KEY",
        "value" => "",
        "sensitive" => true,
        "valueRedacted" => true
      }

      assert {:ok, _} = put(instance([renamed]))

      assert [%{"name" => "OPENAI_KEY", "value" => "", "sensitive" => true} = variable] =
               variables()

      refute Map.has_key?(variable, "valueRedacted")
      assert [] = Path.wildcard(Path.join(dir, "**/secrets/provider-env-*.bin"))
      assert Settings.instance_env("claudeAgent_work") == %{"OPENAI_KEY" => ""}
    end

    test "a save whose document cannot be written keeps the secrets the old one redacts" do
      token = %{"name" => "TOKEN", "value" => "sk-1", "sensitive" => true}

      doc =
        instance([token])
        |> Map.put("providers", %{"opencode" => %{"serverPassword" => "pw-1"}})
        |> Map.put("usageLimitSources", %{"hub" => %{"managementKey" => "key-1"}})

      assert {:ok, version} = put(doc)
      password = fn -> Settings.settings()["providers"]["opencode"]["serverPassword"] end

      config = HalC2.Paths.config_dir()
      File.chmod!(config, 0o500)
      on_exit(fn -> File.chmod(config, 0o700) end)

      replaced =
        instance([%{token | "value" => "sk-2"}])
        |> Map.put("providers", %{"opencode" => %{"serverPassword" => "pw-2"}})
        |> Map.put("usageLimitSources", %{"hub" => %{"managementKey" => "key-2"}})

      assert {:error, _} = put(replaced)
      assert {:error, _} = put(%{})
      File.chmod!(config, 0o700)

      assert Settings.instance_env("claudeAgent_work") == %{"TOKEN" => "sk-1"}

      assert HalC2.ProviderSecrets.setting({:provider, "opencode"}, "serverPassword", password.()) ==
               "pw-1"

      sealed_key =
        Path.join([
          HalC2.Paths.data_dir(),
          "secrets",
          "usage-limit-source-#{Base.url_encode64("hub", padding: false)}.bin"
        ])

      assert File.read!(sealed_key) == "key-1"
      assert version() == version
    end

    # Every kind of secret a save stores, and each store that can fail: the ones that
    # went in before it come back out.
    test "a save that cannot store one secret keeps every other as it was", %{tmp_dir: dir} do
      doc = fn value ->
        token = %{"name" => "TOKEN", "value" => value, "sensitive" => true}
        connector = %{"id" => "c1", "name" => "docs", "command" => "docs", "env" => [token]}

        instance([token])
        |> Map.merge(%{
          "providers" => %{"opencode" => %{"serverPassword" => value}},
          "usageLimitSources" => %{"hub" => %{"managementKey" => value}},
          "mcpConnectors" => [connector]
        })
        |> put_in(["providerInstances", "oc"], %{
          "driver" => "opencode",
          "config" => %{"serverPassword" => value}
        })
        |> put_in(["providers", "antigravity"], %{"apiKey" => value})
        |> Map.put("plugins", %{
          "cliproxyapi" => %{
            "settings" => %{"legacyHubs" => %{"old" => %{"managementKey" => value}}}
          }
        })
      end

      assert {:ok, _} = Settings.update(fn _ -> doc.("earlier") end)
      secrets = Path.join(HalC2.Paths.data_dir(), "secrets")
      stored = fn -> Map.new(File.ls!(secrets), &{&1, File.read(Path.join(secrets, &1))}) end
      held = Map.filter(stored.(), fn {_file, value} -> value == {:ok, "earlier"} end)
      assert map_size(held) == 7
      saved = {Settings.get(), File.read!(Path.join(dir, "settings.json"))}

      for file <- Map.keys(held) do
        # A folder where the secret goes: it cannot be put there.
        path = Path.join(secrets, file)
        File.rm!(path)
        File.mkdir!(path)
        before = stored.()

        assert {:error, _} = Settings.update(fn _ -> doc.("refused") end)
        assert {file, stored.()} == {file, before}
        assert {Settings.get(), File.read!(Path.join(dir, "settings.json"))} == saved

        File.rmdir!(path)
        File.write!(path, "earlier")
      end

      # The last step: the document itself.
      tmp = Path.join(dir, "settings.json.hal-c2.tmp")
      File.mkdir!(tmp)
      before = stored.()
      assert {:error, _} = Settings.update(fn _ -> doc.("refused") end)
      assert stored.() == before
      File.rmdir!(tmp)

      assert {:ok, _} = Settings.update(fn _ -> doc.("refused") end)
      assert Enum.all?(Map.keys(held), &(stored.()[&1] == {:ok, "refused"}))
    end

    test "a provider setting its provider calls a secret is stored as one", %{path: path} do
      gemini = fn config -> %{"g" => %{"driver" => "antigravity", "config" => config}} end
      key = fn -> Settings.instance_setting("g", "apiKey") end
      shown = fn -> Settings.settings()["providerInstances"]["g"]["config"] end
      files = fn -> path |> Path.dirname() |> Path.join("**/secrets/provider-setting-*") end

      config = %{"authMethod" => "gemini-api-key", "apiKey" => "key-1"}
      assert {:ok, _} = put(%{"providerInstances" => gemini.(config)})
      assert shown.() == %{config | "apiKey" => "••••••"}
      refute File.read!(path) =~ "key-1"
      assert key.() == "key-1"
      assert HalC2.Acp.setting("g", "apiKey") == "key-1"
      assert HalC2.Acp.Antigravity.config("g")["apiKey"] == "key-1"

      # Sent back as it was read it stays; a new one replaces it; an empty one forgets it.
      assert {:ok, _} = put(Settings.settings())
      assert key.() == "key-1"
      replaced = %{config | "apiKey" => "key-2"}
      assert {:ok, _} = put(%{"providerInstances" => gemini.(replaced)})
      assert key.() == "key-2"
      cleared = %{config | "apiKey" => ""}
      assert {:ok, _} = put(%{"providerInstances" => gemini.(cleared)})
      assert shown.() == cleared
      assert key.() == nil
      assert [] = Path.wildcard(files.())

      # A mark with nothing stored behind it is no secret.
      marked = %{config | "apiKey" => "••••••"}
      assert {:ok, _} = put(%{"providerInstances" => gemini.(marked)})
      assert shown.() == Map.delete(config, "apiKey")

      # An instance that goes takes its secret with it.
      assert {:ok, _} = put(%{"providerInstances" => gemini.(config)})
      assert [_] = Path.wildcard(files.())
      assert {:ok, _} = put(%{})
      assert [] = Path.wildcard(files.())
    end

    test "a setting nobody describes is a secret by its name", %{path: path} do
      config = %{"accessToken" => "tok-1", "endpoint" => "https://x", "tokens" => [1, true]}
      gone = %{"driver" => "gone", "config" => config}
      assert {:ok, _} = put(%{"providerInstances" => %{"g" => gone}})

      assert Settings.settings()["providerInstances"]["g"]["config"] ==
               %{config | "accessToken" => "••••••"}

      refute File.read!(path) =~ "tok-1"
      assert Settings.instance_setting("g", "accessToken") == "tok-1"
    end

    test "a setting that is an object is read back as it is" do
      model = %{"slug" => "local-one", "name" => "Local one"}
      instance = %{"driver" => "grok", "config" => %{"customModels" => model}}

      assert {:ok, _} = put(%{"providerInstances" => %{"g" => instance}})
      assert HalC2.Acp.setting("g", "customModels") == model
    end

    test "provider settings already on disk in plain text are sealed at start", %{path: path} do
      :ok = stop_supervised(Settings)

      File.write!(
        path,
        JSON.encode!(%{
          "providers" => %{"antigravity" => %{"apiKey" => "key-1"}},
          "providerInstances" => %{
            "g" => %{"driver" => "antigravity", "config" => %{"apiKey" => "key-2"}}
          }
        })
      )

      start_supervised!(Settings)
      refute File.read!(path) =~ ~r/key-[12]/
      assert HalC2.Acp.Antigravity.config("antigravity")["apiKey"] == "key-1"
      assert HalC2.Acp.Antigravity.config("g")["apiKey"] == "key-2"
    end

    test "a plain-text secret already on disk is sealed at start", %{path: path} do
      :ok = stop_supervised(Settings)
      token = %{"name" => "TOKEN", "value" => "sk-1", "sensitive" => true}
      File.write!(path, JSON.encode!(instance([token])))
      start_supervised!(Settings)

      assert [%{"valueRedacted" => true, "value" => ""}] = variables()
      refute File.read!(path) =~ "sk-1"
      assert Settings.instance_env("claudeAgent_work") == %{"TOKEN" => "sk-1"}
    end
  end

  # What an instance setting its provider calls a secret goes through while the provider
  # comes and goes, and while the secret store cannot be written.
  describe "a provider's secret setting" do
    @marker "••••••"

    defmodule Acme do
      @moduledoc false
      def manifest, do: HalC2.SettingsTest.acme(%{key: "phrase", type: "secret"})
    end

    defmodule PlainAcme do
      @moduledoc false
      def manifest, do: HalC2.SettingsTest.acme(%{key: "phrase", type: "text"})
    end

    setup do
      Application.put_env(:hal_c2, :settings_check_ms, nil)
      # A retry comes only when a test sends it.
      Application.put_env(:hal_c2, :seal_retry_ms, {60_000, 240_000})
      provider(nil)

      on_exit(fn ->
        for key <- [:settings_check_ms, :seal_retry_ms, :bundled_plugins],
            do: Application.delete_env(:hal_c2, key)
      end)
    end

    def acme(field), do: %{id: "acme", provider: %{driver: "acme", instance_settings: [field]}}

    # The plugin that describes "acme" now; nil when it is gone.
    defp provider(module),
      do: Application.put_env(:hal_c2, :bundled_plugins, List.wrap(module))

    defp phrase(value), do: %{"phrase" => value, "region" => "eu"}

    defp save(config, version \\ nil) do
      instances = %{"work" => %{"driver" => "acme", "config" => config}}
      settings = Map.put(Settings.settings(), "providerInstances", instances)
      Settings.put(settings, version || elem(Settings.get(), 1))
    end

    defp saved, do: Settings.settings()["providerInstances"]["work"]["config"]
    defp phrase, do: Settings.instance_setting("work", "phrase")
    defp secrets, do: Path.join(HalC2.Paths.data_dir(), "secrets")
    defp secret_files, do: Path.wildcard(Path.join(secrets(), "provider-setting-*"))

    # What a client reads, and what it is told when it writes that back.
    defp read do
      {:ok, %{"settings" => settings, "version" => version}} =
        HalC2.Rpc.handle("hal-c2.readSettings", %{})

      {settings["providerInstances"]["work"]["config"], settings, version}
    end

    defp write_back(settings, version) do
      write = %{"settings" => settings, "version" => version}
      # Nothing the MC runs changed, so a client that may only save settings may save it.
      assert HalC2.Rpc.required_scopes("hal-c2.writeSettings", write) == ["settings:write"]
      HalC2.Rpc.handle("hal-c2.writeSettings", write)
    end

    # The phrase is in the document as text, now described as a secret, and nothing can be
    # put in the secret store: a file stands where its folder goes.
    defp unsealable(value) do
      assert {:ok, _} = save(phrase(value))
      File.write!(secrets(), "")
      provider(Acme)
      Settings.seal_provider_settings()
      :sys.get_state(Settings)
    end

    defp sealable, do: File.rm!(secrets())

    test "stays one when it is replaced while its provider is gone", %{path: path} do
      provider(Acme)
      assert {:ok, _} = save(phrase("one"))
      provider(nil)

      assert {:ok, _} = save(phrase("two"))
      assert saved() == phrase(@marker)
      refute File.read!(path) =~ "two"
      assert phrase() == "two"
      assert [_] = secret_files()

      # Clearing it, or dropping it, still forgets it.
      assert {:ok, _} = save(phrase(""))
      assert saved() == phrase("")
      assert [] = secret_files()
      assert phrase() == nil

      provider(Acme)
      assert {:ok, _} = save(phrase("three"))
      provider(nil)
      assert {:ok, _} = save(%{"region" => "eu"})
      assert [] = secret_files()
      assert saved() == %{"region" => "eu"}
    end

    # As the release that first sealed these left them: the mark, and a file of that name.
    test "sealed before this version is read, written back and replaced", %{path: path} do
      :ok = stop_supervised(Settings)
      encode = &Base.url_encode64(&1, padding: false)
      name = "provider-setting-#{encode.("instance-work")}.#{encode.("phrase")}.bin"
      File.mkdir_p!(secrets())
      File.write!(Path.join(secrets(), name), "one")
      instances = %{"work" => %{"driver" => "acme", "config" => phrase(@marker)}}
      File.write!(path, JSON.encode!(%{"providerInstances" => instances}))
      provider(Acme)
      start_supervised!(Settings)
      assert phrase() == "one"

      for module <- [Acme, nil] do
        provider(module)
        {config, settings, version} = read()
        assert config == phrase(@marker)
        assert {:ok, _} = write_back(settings, version)
        assert phrase() == "one"
      end

      assert {:ok, _} = save(phrase("two"))
      assert phrase() == "two"
      assert Enum.map(secret_files(), &Path.basename/1) == [name]
      refute File.read!(path) =~ "two"
    end

    test "typed in the file while its provider is gone is taken up as one", %{path: path} do
      provider(Acme)
      assert {:ok, _} = save(phrase("one"))
      provider(nil)
      :ok = stop_supervised(Settings)
      File.write!(path, path |> File.read!() |> String.replace(@marker, "two"))
      start_supervised!(Settings)

      assert saved() == phrase(@marker)
      refute File.read!(path) =~ "two"
      assert phrase() == "two"
    end

    test "is plain text once its provider says so" do
      provider(Acme)
      assert {:ok, _} = save(phrase("one"))
      provider(PlainAcme)
      assert {:ok, _} = save(phrase("two"))
      assert saved() == phrase("two")
      assert [] = secret_files()
    end

    test "that cannot be deleted does not fail the save that clears it", %{path: path} do
      provider(Acme)
      assert {:ok, _} = save(phrase("one"))
      File.chmod!(secrets(), 0o500)
      on_exit(fn -> File.chmod(secrets(), 0o700) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          for config <- [phrase(""), %{"region" => "eu"}] do
            assert {:ok, _} = save(config)
            assert JSON.decode!(File.read!(path))["providerInstances"]["work"]["config"] == config
            assert phrase() == nil
          end
        end)

      # The log says which file is left, and not what was in it.
      [file] = secret_files()
      assert log =~ Path.basename(file)
      refute log =~ "one"

      File.chmod!(secrets(), 0o700)
      assert {:ok, _} = save(phrase(""))
      assert [] = secret_files()
    end

    # The store is all or nothing, so it must know what it would put back.
    test "that cannot be read fails the save that replaces it" do
      provider(Acme)
      assert {:ok, version} = save(phrase("one"))
      [file] = secret_files()
      File.rm!(file)
      File.mkdir!(file)

      assert {:error, %{"message" => message}} = save(phrase("two"))
      refute message =~ "two"
      assert version() == version

      # Clearing it needs nothing back.
      assert {:ok, _} = save(phrase(""))
      assert phrase() == nil
    end

    test "left behind by a cleared field is no change to save again", %{path: path} do
      provider(Acme)
      assert {:ok, _} = save(phrase("one"))
      :ok = stop_supervised(Settings)
      File.write!(path, path |> File.read!() |> String.replace(@marker, ""))
      File.chmod!(secrets(), 0o500)
      on_exit(fn -> File.chmod(secrets(), 0o700) end)

      # The MC starts although it cannot delete it.
      start_supervised!(Settings)
      version = version()
      :ok = Settings.watch(self())
      assert phrase() == nil
      for _ <- 1..3, do: Settings.seal_provider_settings()
      state = :sys.get_state(Settings)
      assert version() == version
      refute_received {:hal_c2_settings, _, _}

      # It goes once it can.
      assert {timer, _wait} = state[:seal_retry]
      assert is_integer(Process.read_timer(timer))
      File.chmod!(secrets(), 0o700)
      send(Settings, :seal_provider_settings)
      refute Map.has_key?(:sys.get_state(Settings), :seal_retry)
      assert [] = secret_files()
    end

    test "that cannot be stored is tried again, less and less often", %{path: path} do
      state = unsealable("one")
      assert {first, 60_000} = state[:seal_retry]
      assert Process.read_timer(first) in 1..60_000

      # Whatever starts a try, one timer is left, and it waits longer.
      Settings.seal_provider_settings()
      assert {second, 120_000} = :sys.get_state(Settings)[:seal_retry]
      assert Process.read_timer(first) == false
      assert Process.read_timer(second) in 60_001..120_000

      for _ <- 1..3, do: send(Settings, :seal_provider_settings)
      assert {last, 240_000} = :sys.get_state(Settings)[:seal_retry]
      assert Process.read_timer(second) == false
      assert phrase() == "one"

      sealable()
      send(Settings, :seal_provider_settings)
      refute Map.has_key?(:sys.get_state(Settings), :seal_retry)
      assert Process.read_timer(last) == false
      assert saved() == phrase(@marker)
      refute File.read!(path) =~ "one"
      assert phrase() == "one"
    end

    test "that could not be stored is stored by itself once it can be" do
      Application.put_env(:hal_c2, :seal_retry_ms, {1, 5})
      unsealable("one")
      :ok = Settings.watch(self())
      sealable()

      assert_receive {:hal_c2_settings, _,
                      %{"providerInstances" => %{"work" => %{"config" => config}}}},
                     5_000

      assert config == phrase(@marker)
      refute Map.has_key?(:sys.get_state(Settings), :seal_retry)
    end

    test "is not shown to a client while it is still in the document as text" do
      unsealable("one")
      assert saved() == phrase("one")
      assert {config, settings, version} = read()
      assert config == phrase(@marker)
      refute inspect(settings) =~ "one"

      # Written back it is kept, and stored now that it can be.
      sealable()
      assert {:ok, _} = write_back(settings, version)
      assert saved() == phrase(@marker)
      assert phrase() == "one"
    end

    test "is kept when the mark comes back after its provider went" do
      unsealable("one")
      {_config, settings, version} = read()
      sealable()
      provider(nil)

      assert {:ok, _} = write_back(settings, version)
      assert saved() == phrase(@marker)
      assert phrase() == "one"
    end

    test "is kept as text when the mark comes back after its provider calls it no secret" do
      unsealable("one")
      {_config, settings, version} = read()
      sealable()
      provider(PlainAcme)

      assert {:ok, _} = write_back(settings, version)
      assert saved() == phrase("one")
      assert [] = secret_files()
    end

    # The file then says only the mark, which a restart could not read.
    test "is written again when the mark is typed over text that is no secret", %{path: path} do
      unsealable("one")
      sealable()
      provider(PlainAcme)
      File.write!(path, path |> File.read!() |> String.replace("one", @marker))
      send(Settings, :check)
      :sys.get_state(Settings)
      assert saved() == phrase("one")

      :ok = stop_supervised(Settings)
      start_supervised!(Settings)
      assert saved() == phrase("one")
    end

    # The file's own text is newer than what the client read.
    test "typed in the file is kept when the mark comes back", %{path: path} do
      unsealable("one")
      {_config, settings, version} = read()
      File.write!(path, path |> File.read!() |> String.replace("one", "two"))
      sealable()

      assert {:ok, _} = write_back(settings, version)
      assert saved() == phrase(@marker)
      assert phrase() == "two"
    end

    # The file changed elsewhere, so the save goes over it key by key.
    test "is kept when the mark comes back over a file edited elsewhere", %{path: path} do
      unsealable("one")
      {_config, settings, version} = read()
      File.write!(path, path |> File.read!() |> String.replace(~s("eu"), ~s("us")))
      sealable()
      provider(nil)

      assert {:ok, _} = write_back(settings, version)
      assert saved() == %{"phrase" => @marker, "region" => "us"}
      assert phrase() == "one"
    end
  end

  describe "a secret kept aside while a save replaces it" do
    @marker "••••••"
    @hidden "TOKEN"

    setup do
      Application.put_env(:hal_c2, :settings_check_ms, nil)
      Application.put_env(:hal_c2, :seal_retry_ms, {60_000, 240_000})
      Application.put_env(:hal_c2, :bundled_plugins, [__MODULE__.Acme])

      on_exit(fn ->
        File.chmod(secrets(), 0o700)

        for key <- [:settings_check_ms, :seal_retry_ms, :bundled_plugins, :host_tokens_hook],
            do: Application.delete_env(:hal_c2, key)
      end)
    end

    # The instance "work" with a secret setting and a secret variable, nil for none.
    defp keep(phrase, token, more \\ %{}) do
      settings = Map.merge(Settings.settings(), instances(phrase, token)) |> Map.merge(more)
      Settings.put(settings, elem(Settings.get(), 1))
    end

    defp instances(phrase, token) do
      variable = %{"name" => @hidden, "sensitive" => true}

      environment =
        case token do
          nil -> []
          @marker -> [Map.merge(variable, %{"value" => "", "valueRedacted" => true})]
          text -> [Map.put(variable, "value", text)]
        end

      config = if phrase, do: %{"phrase" => phrase}, else: %{}
      entry = %{"driver" => "acme", "config" => config, "environment" => environment}
      %{"providerInstances" => %{"work" => entry}}
    end

    defp kept, do: {phrase(), Settings.instance_env("work")[@hidden]}

    # Left in the file, it would name what a save that never got to the file stored.
    test "is not what a mark typed where nothing was stored stands for", %{path: path} do
      {:ok, _} = keep(nil, nil)
      typed = Map.merge(Settings.settings(), instances(@marker, @marker))
      File.write!(path, JSON.encode!(typed))
      send(Settings, :check)
      :sys.get_state(Settings)

      refute File.read!(path) =~ @marker
      refute File.read!(path) =~ "valueRedacted"
      assert {nil, ""} = kept()
    end

    # Every file a provider secret can be in, whole or on its way.
    defp provider_files,
      do: Path.wildcard(Path.join(secrets(), "provider-*")) |> Enum.sort()

    defp restart do
      :ok = stop_supervised(Settings)
      start_supervised!(Settings)
    end

    # Runs in the save, between its secrets and its document.
    defp before_document(fun) do
      Application.put_env(:hal_c2, :host_tokens_hook, {__MODULE__, :before_document, [fun]})
    end

    def before_document(fun, :stored), do: fun.()
    def before_document(_fun, _stage), do: :ok

    # From here on nothing in the secret folder can be made, moved or deleted.
    defp shut do
      for file <- provider_files(), do: File.mkdir_p!(file <> ".tmp")
      File.chmod!(secrets(), 0o500)
    end

    defp open do
      File.chmod!(secrets(), 0o700)
      for dir <- Path.wildcard(Path.join(secrets(), "*.tmp")), do: File.rmdir!(dir)
    end

    # The store breaks after the new secrets are in, so the save is refused and what they
    # replaced cannot be put back either.
    for by <- [:retry, :restart] do
      test "comes back by a #{by} when a refused save could not put it back", %{path: path} do
        assert {:ok, version} = keep("one", "first")
        document = File.read!(path)

        before_document(fn ->
          shut()
          raise "no space left"
        end)

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            assert {:error, %{"message" => "no space left"}} = keep("two", "second")
          end)

        refute log =~ ~r/one|two|first|second/
        Application.delete_env(:hal_c2, :host_tokens_hook)
        assert version() == version
        assert File.read!(path) == document
        open()

        if unquote(by) == :retry,
          do: send(Settings, :seal_provider_settings) && :sys.get_state(Settings),
          else: restart()

        assert kept() == {"one", "first"}
        assert [_, _] = provider_files()
      end
    end

    test "is not put back over the one a finished save stored", %{path: path} do
      assert {:ok, _} = keep("one", "first")
      document = File.read!(path)
      # The mark is the same, so nothing in the document's text tells the two saves apart.
      assert {:ok, _} = keep("two", "second")
      assert File.read!(path) == document
      restart()
      assert kept() == {"two", "second"}
      assert [_, _] = provider_files()
    end

    for by <- [:setting, :variable] do
      test "that cannot be deleted (#{by}) keeps no save from going through", %{path: path} do
        assert {:ok, _} = keep("one", "first")
        shut()
        {phrase, token} = if unquote(by) == :setting, do: {"", @marker}, else: {@marker, nil}
        assert {:ok, _} = keep(phrase, token)

        left = if unquote(by) == :setting, do: {nil, "first"}, else: {"one", nil}
        assert kept() == left

        # Nor does one of other settings, or a start.
        assert {:ok, _} = keep(phrase, token, %{"enableAssistantStreaming" => false})
        restart()
        assert Settings.settings()["enableAssistantStreaming"] == false
        assert kept() == left

        # The mark stands for nothing there: a client that writes it gets an empty one,
        # and so does the file.
        assert {:ok, _} = keep(@marker, @marker)
        assert kept() |> Tuple.to_list() |> Enum.reject(&(&1 in [nil, ""])) |> length() == 1
        assert {:ok, _} = keep(phrase, token)
        File.write!(path, JSON.encode!(instances(@marker, @marker)))
        send(Settings, :check)
        :sys.get_state(Settings)
        assert kept() |> Tuple.to_list() |> Enum.reject(&(&1 in [nil, ""])) |> length() == 1

        # It goes once it can.
        open()
        send(Settings, :seal_provider_settings)
        refute Map.has_key?(:sys.get_state(Settings), :seal_retry)
        assert [_] = provider_files()
      end
    end

    test "that a start could not delete goes once it can, a variable's too", %{path: path} do
      assert {:ok, _} = keep("one", "first")
      :ok = stop_supervised(Settings)
      File.write!(path, JSON.encode!(instances("", nil)))
      shut()
      start_supervised!(Settings)
      assert {_timer, _wait} = :sys.get_state(Settings)[:seal_retry]

      open()
      send(Settings, :seal_provider_settings)
      refute Map.has_key?(:sys.get_state(Settings), :seal_retry)
      assert [] = provider_files()
    end

    test "is left alone while settings.json cannot be read, and read again after", %{path: path} do
      assert {:ok, _} = keep("one", "first")
      document = File.read!(path)
      :ok = stop_supervised(Settings)
      File.write!(path, "{" <> document)
      start_supervised!(Settings)
      send(Settings, :seal_provider_settings)
      :sys.get_state(Settings)
      assert [_, _] = provider_files()

      File.write!(path, document)
      send(Settings, :check)
      :sys.get_state(Settings)
      assert kept() == {"one", "first"}
    end

    # An editor's save can be half done, so what a missing document named is not known.
    test "is left alone while there is no settings.json at a start", %{path: path} do
      assert {:ok, _} = keep("one", "first")
      document = File.read!(path)
      :ok = stop_supervised(Settings)
      File.rm!(path)
      start_supervised!(Settings)
      for message <- [:check, :check, :seal_provider_settings], do: send(Settings, message)
      :sys.get_state(Settings)
      assert [_, _] = provider_files()

      File.write!(path, document)
      send(Settings, :check)
      :sys.get_state(Settings)
      assert kept() == {"one", "first"}
    end

    # A release upgrade puts new code under the state an earlier release made.
    test "is kept and swept by a process from before there were asides" do
      :sys.replace_state(Settings, &Map.drop(&1, [:missing, :seal_retry]))
      assert {:ok, _} = keep("one", "first")
      :sys.replace_state(Settings, &Map.drop(&1, [:missing, :seal_retry]))
      shut()
      assert {:ok, _} = keep("", nil)
      :sys.replace_state(Settings, &Map.delete(&1, :missing))
      open()
      send(Settings, :seal_provider_settings)
      refute Map.has_key?(:sys.get_state(Settings), :seal_retry)
      assert [] = provider_files()
    end

    test "that was never there leaves no mark, whatever describes the setting", %{path: path} do
      for plugins <- [[], [__MODULE__.Acme]] do
        Application.put_env(:hal_c2, :bundled_plugins, plugins)
        :ok = stop_supervised(Settings)
        File.write!(path, JSON.encode!(instances(@marker, @marker)))
        start_supervised!(Settings)
        assert_unmarked()

        assert {:ok, _} = keep(@marker, @marker)
        assert_unmarked()
      end
    end

    defp assert_unmarked do
      work = Settings.settings()["providerInstances"]["work"]
      assert work["config"] == %{}
      assert [%{"name" => @hidden, "value" => ""} = variable] = work["environment"]
      refute Map.has_key?(variable, "valueRedacted")
    end

    test "is the only kind of file swept", %{path: path} do
      # What the store is full of: another module's files, asides and this one's own.
      names =
        ~w(usage-limit-source-aHVi.bin host-token-of.bin host-token-of.bin.1.aside
           mcp-connector-a.bin my-provider-env-a.bin note.txt)

      others = for name <- names, do: Path.join(secrets(), name)
      assert {:ok, _} = keep("one", "first")
      for file <- others, do: File.write!(file, "theirs")
      assert {:ok, _} = keep("", nil)
      assert [] = provider_files()
      for file <- others, do: assert(File.read!(file) == "theirs")

      # A start's too. There a host token no settings name goes by `HostTokens.sweep/1`.
      others = Enum.reject(others, &(&1 =~ "host-token"))
      assert {:ok, _} = keep("one", "first")
      :ok = stop_supervised(Settings)
      File.write!(path, JSON.encode!(instances("", nil)))
      start_supervised!(Settings)
      assert [] = provider_files()
      for file <- others, do: assert(File.read!(file) == "theirs")
    end
  end
end
