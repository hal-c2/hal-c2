defmodule HalC2.SettingsSharedTest do
  use ExUnit.Case, async: false

  alias HalC2.Settings
  alias HalC2.Settings.Shared
  alias HalC2.Test.AfterRead

  @moduletag :tmp_dir

  defp record(at, by, value), do: %{"at" => at, "by" => by, "value" => value}

  describe "merge" do
    test "keeps the newer record per unit, and the same one whichever side it is on" do
      ours = %{
        "defaultRuntimeMode" => record(5, "a", "full-access"),
        "worktreeSubmodules" => record(9, "a", true)
      }

      theirs = %{
        "defaultRuntimeMode" => record(7, "b", "approval-required"),
        "worktreeSubmodules" => record(3, "b", false)
      }

      merged = Shared.merge(ours, theirs)
      assert merged["defaultRuntimeMode"]["value"] == "approval-required"
      assert merged["worktreeSubmodules"]["value"] == true
      assert merged == Shared.merge(theirs, ours)
      assert Shared.merge(merged, theirs) == merged
    end

    test "breaks a tie in time by writer, so both sides pick the same one" do
      a = %{"pullRequestMergeMethod" => record(5, "a", "squash")}
      b = %{"pullRequestMergeMethod" => record(5, "b", "rebase")}

      assert Shared.merge(a, b) == b
      assert Shared.merge(b, a) == b
    end

    test "a reset is a record like any other, so an older value does not come back" do
      reset = %{"responseStreamingMode" => %{"at" => 8, "by" => "a"}}
      older = %{"responseStreamingMode" => record(6, "b", "paragraph")}

      assert Shared.merge(reset, older) == reset
      assert Shared.apply(%{"responseStreamingMode" => "paragraph"}, reset) == %{}
    end
  end

  test "only the allowlist is shared, never a key whose secrets the MC seals" do
    for key <- Shared.sealed_keys(), do: refute(key in Shared.units())

    incoming = %{
      "defaultRuntimeMode" => record(1, "b", "full-access"),
      "providerInstances" => record(1, "b", %{"codex" => %{"binaryPath" => "/opt/codex"}}),
      "usageLimitSources" => record(1, "b", %{}),
      "plugins" => record(1, "b", %{}),
      "somethingNew" => record(1, "b", 1),
      "worktreeSubmodules" => %{"at" => -1, "by" => "b", "value" => true},
      "worktreeCleanup" => %{"at" => 1, "by" => :b},
      "sidebarAutoSettleOnMerge" => record(1, "b", {:not, :json}),
      "keybindings" => record(1, "b", [%{"key" => "mod+k", "command" => "x", "extra" => 1}])
    }

    assert Shared.sanitize(incoming) == %{"defaultRuntimeMode" => record(1, "b", "full-access")}
    assert Shared.sanitize(:garbage) == %{}
  end

  test "an empty rule list arrives as an unset, as this MC records no rules" do
    assert Shared.sanitize(%{"keybindings" => record(1, "b", [])}) ==
             %{"keybindings" => %{"at" => 1, "by" => "b"}}
  end

  # Review of hal-c2#3641: every client reads a held list as at least one option, so a
  # member's list no client can read is not taken up, and a hand-edited one is not shared.
  # An option kind a newer version adds, which this one doesn't know.
  @unknown %{"kind" => "every", "weekday" => "friday", "time" => "17:00"}

  test "snooze options no client can read are neither taken from a member nor shared" do
    options = [%{"kind" => "after", "minutes" => 120}]
    someday = %{"kind" => "at", "day" => "someday", "time" => "09:00"}

    for bad <- [[], [someday], [@unknown, someday], "soon", %{"kind" => "after"}] do
      assert Shared.sanitize(%{"snoozeOptions" => record(1, "b", bad)}) == %{}

      held = %{"snoozeOptions" => record(1, "b", options)}
      assert Shared.local(held, %{"snoozeOptions" => bad}, ["snoozeOptions"], 2, "a") == held
    end

    assert Shared.sanitize(%{"snoozeOptions" => record(1, "b", options)}) ==
             %{"snoozeOptions" => record(1, "b", options)}

    assert Shared.sanitize(%{"snoozeOptions" => %{"at" => 1, "by" => "b"}}) ==
             %{"snoozeOptions" => %{"at" => 1, "by" => "b"}}
  end

  test "a member's snooze list with options this version doesn't know is taken up whole" do
    known = %{"kind" => "after", "minutes" => 120}
    nine = List.duplicate(%{"kind" => "after", "minutes" => 60}, 9)

    for options <- [[@unknown, known], nine] do
      theirs = %{"snoozeOptions" => record(2, "b", options)}
      assert Shared.sanitize(theirs) == theirs
      assert Shared.merge(%{"snoozeOptions" => record(1, "a", [known])}, theirs) == theirs

      # This member shares it on whole, as it holds it.
      held = %{"snoozeOptions" => record(1, "a", [known])}
      ours = Shared.local(held, %{"snoozeOptions" => options}, ["snoozeOptions"], 3, "a")
      assert ours == %{"snoozeOptions" => record(3, "a", options)}
      assert Shared.sanitize(ours) == ours
    end
  end

  test "a local write is stamped after everything seen, and only where the value changed" do
    records = %{"defaultRuntimeMode" => record(100, "b", "full-access")}
    assert Shared.stamp(records, 50) == 101
    assert Shared.stamp(records, 500) == 500

    values = %{"defaultRuntimeMode" => "full-access", "providers" => %{}}
    assert Shared.local(records, values, Shared.document_keys(), 101, "a") == records

    assert Shared.local(records, %{}, Shared.document_keys(), 101, "a") ==
             %{"defaultRuntimeMode" => %{"at" => 101, "by" => "a"}}
  end

  describe "the settings server" do
    setup %{tmp_dir: dir} do
      Application.put_env(:hal_c2, :home, dir)
      Application.put_env(:hal_c2, :settings_check_ms, nil)
      on_exit(fn -> Application.delete_env(:hal_c2, :settings_check_ms) end)
      start_supervised!(Settings)

      %{
        path: Path.join(dir, "settings.json"),
        records: Path.join(dir, "settings-shared.json"),
        id: HalC2.Environment.id()
      }
    end

    test "stamps a change to a shared key, not to a machine's", %{records: records, id: id} do
      doc = %{
        "defaultRuntimeMode" => "full-access",
        "providers" => %{"codex" => %{"binaryPath" => "/x"}}
      }

      {:ok, 1} = Settings.put(doc, 0)

      assert %{"defaultRuntimeMode" => %{"by" => ^id, "value" => "full-access"}} =
               shared = Settings.shared_records()

      assert Map.keys(shared) == ["defaultRuntimeMode"]
      assert JSON.decode!(File.read!(records)) == shared
      assert Bitwise.band(File.stat!(records).mode, 0o777) == 0o600
    end

    test "a member's newer change is saved like a put; an older one changes nothing", %{
      path: path
    } do
      {:ok, 1} =
        Settings.put(%{"defaultRuntimeMode" => "full-access", "environmentIcon" => "laptop"}, 0)

      :ok = Settings.watch(self())
      %{"defaultRuntimeMode" => %{"at" => at}} = Settings.shared_records()

      Settings.merge_shared(%{
        "defaultRuntimeMode" => record(at + 1, "zz", "approval-required"),
        "environmentIcon" => record(at + 1, "zz", "desktop")
      })

      expected = %{"defaultRuntimeMode" => "approval-required", "environmentIcon" => "laptop"}
      assert_receive {:hal_c2_settings, _, ^expected}
      assert {^expected, 2} = Settings.get()
      assert JSON.decode!(File.read!(path)) == expected
      # A client that read version 1 has to read again.
      assert {:error, :stale} = Settings.put(%{}, 1)

      Settings.merge_shared(%{"defaultRuntimeMode" => record(at, "zz", "full-access")})
      assert {^expected, 2} = Settings.get()
      refute_received {:hal_c2_settings, _, _}
    end

    test "a member's snooze list with an unknown option is kept whole, and editing it saves", %{
      path: path
    } do
      known = %{"kind" => "after", "minutes" => 120}
      {:ok, 1} = Settings.put(%{"defaultRuntimeMode" => "full-access"}, 0)
      :ok = Settings.watch(self())

      Settings.merge_shared(%{
        "snoozeOptions" =>
          record(Shared.stamp(Settings.shared_records(), 0), "zz", [@unknown, known])
      })

      assert_receive {:hal_c2_settings, _, %{"snoozeOptions" => [@unknown, ^known]}}

      assert %{"snoozeOptions" => %{"by" => "zz", "value" => [@unknown, ^known]}} =
               Settings.shared_records()

      assert JSON.decode!(File.read!(path))["snoozeOptions"] == [@unknown, known]

      # A client writes back only the options it reads: the unknown one is let go, and the
      # write is not refused. Saving the held list unchanged is no error either.
      {settings, version} = Settings.get()
      assert Settings.validate(settings) == :ok
      edited = Map.put(settings, "snoozeOptions", [known, %{"kind" => "after", "minutes" => 30}])
      assert Settings.validate(edited) == :ok
      assert {:ok, _} = Settings.put(edited, version)

      assert %{"snoozeOptions" => %{"value" => [^known, %{"minutes" => 30}]}} =
               Settings.shared_records()

      # What this MC saves itself still holds only options it knows.
      assert {:error, %{"_tag" => "ServerSettingsError"}} =
               Settings.validate(Map.put(edited, "snoozeOptions", [@unknown, known]))
    end

    test "a member's records that cannot be written are let go, and its next gossip brings them",
         %{records: records} do
      server = Process.whereis(Settings)
      :ok = Settings.watch(self())
      theirs = [%{"key" => "mod+j", "command" => "terminal.toggle"}]
      incoming = %{"keybindings" => record(1, "zz", theirs)}
      # The rules are written to `keybindings.json.hal-c2.tmp` first.
      tmp = HalC2.Keybindings.path() <> ".hal-c2.tmp"
      File.mkdir_p!(tmp)

      ExUnit.CaptureLog.capture_log(fn ->
        Settings.merge_shared(incoming)
        _ = :sys.get_state(Settings)
      end)

      assert Process.whereis(Settings) == server
      assert HalC2.Keybindings.rules() == []
      assert Settings.shared_records() == %{}
      refute File.exists?(records)

      File.rmdir!(tmp)
      Settings.merge_shared(incoming)
      _ = :sys.get_state(Settings)

      assert HalC2.Keybindings.rules() == theirs
      # Owner-only, as a local edit leaves it.
      assert Bitwise.band(File.stat!(HalC2.Keybindings.path()).mode, 0o777) == 0o600
      assert Settings.shared_records() == incoming
      # The watch survived the merge that failed.
      assert_received {:hal_c2_keybindings, _, ^theirs}
    end

    test "a member's value in place stays the member's when its records do not follow",
         %{path: path, records: records} do
      {:ok, 1} = Settings.put(%{"defaultRuntimeMode" => "full-access"}, 0)
      %{"defaultRuntimeMode" => %{"at" => at}} = Settings.shared_records()
      incoming = %{"defaultRuntimeMode" => record(at + 1, "zz", "approval-required")}
      # The records are written beside their file, and then cannot take its place.
      File.rm!(records)
      File.mkdir!(records)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Settings.merge_shared(incoming)
          _ = :sys.get_state(Settings)
        end)

      assert log =~ "shared settings not saved"
      assert JSON.decode!(File.read!(path)) == %{"defaultRuntimeMode" => "approval-required"}
      assert {%{"defaultRuntimeMode" => "approval-required"}, 2} = Settings.get()
      assert Settings.shared_records() == incoming
      refute File.exists?(records <> ".hal-c2.tmp")

      # The next check does not stamp the value as this MC's own edit, made now.
      File.rmdir!(records)
      send(Settings, :check)
      _ = :sys.get_state(Settings)
      assert Settings.shared_records() == incoming

      # And the next save of the records writes them.
      {:ok, 3} =
        Settings.put(
          %{"defaultRuntimeMode" => "approval-required", "worktreeSubmodules" => "none"},
          2
        )

      assert %{"defaultRuntimeMode" => saved} = JSON.decode!(File.read!(records))
      assert saved == incoming["defaultRuntimeMode"]
    end

    test "a member's merge whose records cannot be written changes nothing, not even later",
         %{path: path, records: records} do
      {:ok, 1} = Settings.put(%{"defaultRuntimeMode" => "full-access"}, 0)
      ours = Settings.shared_records()
      %{"defaultRuntimeMode" => %{"at" => at}} = ours
      incoming = %{"defaultRuntimeMode" => record(at + 1, "zz", "approval-required")}
      # The records are written to `settings-shared.json.hal-c2.tmp` first.
      tmp = records <> ".hal-c2.tmp"
      File.mkdir_p!(tmp)

      ExUnit.CaptureLog.capture_log(fn ->
        Settings.merge_shared(incoming)
        _ = :sys.get_state(Settings)
      end)

      assert {%{"defaultRuntimeMode" => "full-access"}, 1} = Settings.get()
      assert JSON.decode!(File.read!(path)) == %{"defaultRuntimeMode" => "full-access"}
      assert Settings.shared_records() == ours
      # The document written beside it before the records failed is not left there.
      refute File.exists?(path <> ".hal-c2.tmp")

      # A later save does not stamp the member's value as this MC's edit, made now.
      File.rmdir!(tmp)

      {:ok, 2} =
        Settings.put(%{"defaultRuntimeMode" => "full-access", "environmentIcon" => "x"}, 1)

      assert Settings.shared_records() == ours
      assert JSON.decode!(File.read!(records)) == ours

      Settings.merge_shared(incoming)
      _ = :sys.get_state(Settings)

      assert {%{"defaultRuntimeMode" => "approval-required"}, 3} = Settings.get()
      assert Settings.shared_records() == incoming
    end

    test "a save whose records cannot be written is still made and stamped when it was",
         %{path: path, records: records, id: id} do
      # The records are written to `settings-shared.json.hal-c2.tmp` first.
      tmp = records <> ".hal-c2.tmp"
      File.mkdir_p!(tmp)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, 1} = Settings.put(%{"defaultRuntimeMode" => "full-access"}, 0)
      end)

      assert {%{"defaultRuntimeMode" => "full-access"}, 1} = Settings.get()
      assert JSON.decode!(File.read!(path)) == %{"defaultRuntimeMode" => "full-access"}

      assert %{"defaultRuntimeMode" => %{"by" => ^id, "value" => "full-access"}} =
               made = Settings.shared_records()

      refute File.exists?(records)

      # The next records written bring the file up, with the stamp as it was made.
      File.rmdir!(tmp)

      {:ok, 2} =
        Settings.put(%{"defaultRuntimeMode" => "full-access", "worktreeSubmodules" => true}, 1)

      assert JSON.decode!(File.read!(records))["defaultRuntimeMode"] == made["defaultRuntimeMode"]
    end

    test "a reset from a member removes the key, and nothing older brings it back" do
      {:ok, 1} = Settings.put(%{"responseStreamingMode" => "paragraph"}, 0)
      %{"responseStreamingMode" => %{"at" => at}} = Settings.shared_records()

      Settings.merge_shared(%{"responseStreamingMode" => %{"at" => at + 10, "by" => "zz"}})
      Settings.merge_shared(%{"responseStreamingMode" => record(at + 5, "zz", "turn")})
      _ = :sys.get_state(Settings)

      assert {%{}, 2} = Settings.get()
    end

    # The value stands for the retired one, with the stamp the choice was made at.
    test "a retired value is read as its nearest, here and from a member, and not restamped",
         %{path: path, records: records} do
      {:ok, 1} = Settings.put(%{"responseStreamingMode" => "turn"}, 0)
      %{"responseStreamingMode" => made} = Settings.shared_records()
      :ok = stop_supervised(Settings)
      retired = %{made | "value" => "token"}
      File.write!(path, JSON.encode!(%{"responseStreamingMode" => "token"}))
      File.touch!(path, div(made["at"], 1000) + 3600)
      File.write!(records, JSON.encode!(%{"responseStreamingMode" => retired}))
      start_supervised!(Settings)

      assert Settings.shared_records() == %{
               "responseStreamingMode" => %{made | "value" => "paragraph"}
             }

      later = %{"at" => made["at"] + 10, "by" => "zz", "value" => "token"}
      Settings.merge_shared(%{"responseStreamingMode" => later})
      _ = :sys.get_state(Settings)
      assert {%{"responseStreamingMode" => "paragraph"}, _} = Settings.get()

      assert Settings.shared_records() == %{
               "responseStreamingMode" => %{later | "value" => "paragraph"}
             }
    end

    test "keybindings travel as one unit", %{id: id} do
      :ok = Settings.watch(self())
      rules = [%{"key" => "mod+k", "command" => "commandPalette.toggle"}]
      {:ok, _} = HalC2.Keybindings.upsert(hd(rules))
      assert_receive {:hal_c2_keybindings, _, ^rules}
      _ = :sys.get_state(Settings)

      assert %{"keybindings" => %{"at" => at, "by" => ^id, "value" => ^rules}} =
               Settings.shared_records()

      theirs = [%{"key" => "mod+j", "command" => "terminal.toggle", "when" => "terminalFocus"}]
      Settings.merge_shared(%{"keybindings" => record(at + 1, "zz", theirs)})

      assert_receive {:hal_c2_keybindings, _, ^theirs}
      assert HalC2.Keybindings.rules() == theirs
      _ = :sys.get_state(Settings)
      assert %{"keybindings" => %{"by" => "zz"}} = Settings.shared_records()
    end

    test "an edit made while the MC was down is stamped at the file's time", %{path: path, id: id} do
      {:ok, 1} = Settings.put(%{"defaultRuntimeMode" => "full-access"}, 0)
      %{"defaultRuntimeMode" => %{"at" => at}} = Settings.shared_records()
      :ok = stop_supervised(Settings)

      # As an MC without stamps (or a person) would: the document only.
      File.write!(path, JSON.encode!(%{"defaultRuntimeMode" => "approval-required"}))
      later = div(at, 1000) + 3600
      File.touch!(path, later)
      start_supervised!(Settings)

      assert %{
               "defaultRuntimeMode" => %{
                 "at" => stamped,
                 "by" => ^id,
                 "value" => "approval-required"
               }
             } =
               Settings.shared_records()

      assert stamped == later * 1000
      # The document itself never carries a stamp.
      assert JSON.decode!(File.read!(path)) == %{"defaultRuntimeMode" => "approval-required"}
    end

    test "a startup cleanup write does not restamp an edit made while the MC was down", %{
      path: path,
      id: id
    } do
      {:ok, 1} = Settings.put(%{"defaultRuntimeMode" => "full-access"}, 0)
      %{"defaultRuntimeMode" => %{"at" => at}} = Settings.shared_records()
      :ok = stop_supervised(Settings)

      # The offline edit, with a plugin record the startup write ends (its instance
      # was deleted by hand while the MC was down).
      File.write!(
        path,
        JSON.encode!(%{
          "defaultRuntimeMode" => "approval-required",
          "plugins" => %{"probe" => %{"providerInstances" => ["plugin_probe_work"]}}
        })
      )

      later = div(at, 1000) + 3600
      File.touch!(path, later)
      start_supervised!(Settings)

      assert get_in(JSON.decode!(File.read!(path)), ["plugins", "probe", "providerInstances"]) ==
               []

      assert %{
               "defaultRuntimeMode" => %{
                 "at" => stamped,
                 "by" => ^id,
                 "value" => "approval-required"
               }
             } = Settings.shared_records()

      assert stamped == later * 1000
    end

    test "settings from before stamps keep every value and are stamped once", %{
      path: path,
      records: records
    } do
      :ok = stop_supervised(Settings)
      doc = %{"defaultRuntimeMode" => "full-access", "providers" => %{"codex" => %{}}}
      File.write!(path, JSON.encode!(doc))
      File.rm(records)
      start_supervised!(Settings)

      assert {^doc, 0} = Settings.get()
      shared = Settings.shared_records()
      assert Map.keys(shared) == ["defaultRuntimeMode"]

      :ok = stop_supervised(Settings)
      start_supervised!(Settings)
      assert Settings.shared_records() == shared
    end

    test "a document that cannot be read is not written over by a member", %{path: path} do
      :ok = stop_supervised(Settings)
      File.write!(path, "{not json")
      start_supervised!(Settings)

      Settings.merge_shared(%{"defaultRuntimeMode" => record(1, "zz", "full-access")})
      _ = :sys.get_state(Settings)

      assert File.read!(path) == "{not json"
      assert {%{}, 0} = Settings.get()
    end

    test "a write while the document cannot be read is refused and leaves the file and records",
         %{path: path, records: records} do
      :ok = stop_supervised(Settings)
      seeded = %{"defaultRuntimeMode" => record(5, "zz", "full-access")}
      File.write!(records, JSON.encode!(seeded))
      File.write!(path, "{not json")
      start_supervised!(Settings)

      # The shared settings stand in for the document a client reads and writes back.
      assert {%{"defaultRuntimeMode" => "full-access"} = doc, 0} = Settings.get()
      assert {:error, _} = Settings.update(&Map.put(&1, "defaultTheme", "x"))

      assert {:error, %{"_tag" => "ServerSettingsError"}} =
               HalC2.Rpc.handle("hal-c2.writeSettings", %{"settings" => doc, "version" => 0})

      assert File.read!(path) == "{not json"
      assert Settings.shared_records() == seeded
      assert JSON.decode!(File.read!(records)) == seeded

      # Repaired by hand, the file is read again and saves work.
      File.write!(path, JSON.encode!(%{"defaultTheme" => "y"}))
      send(Settings, :check)
      _ = :sys.get_state(Settings)
      assert {%{"defaultTheme" => "y"} = doc, _} = Settings.get()

      assert {:ok, _} =
               Settings.put(Map.put(doc, "environmentIcon", "laptop"), elem(Settings.get(), 1))

      assert JSON.decode!(File.read!(path))["defaultTheme"] == "y"
    end

    test "a member's newer setting is not written over a document broken while the MC runs", %{
      path: path
    } do
      ours = %{"defaultRuntimeMode" => "approval-required", "environmentIcon" => "laptop"}
      {:ok, 1} = Settings.put(ours, 0)
      held = Settings.shared_records()
      :ok = Settings.watch(self())
      rules = [%{"key" => "mod+j", "command" => "terminal.toggle"}]
      ahead = System.os_time(:millisecond) + 3_600_000

      incoming = %{
        "defaultRuntimeMode" => record(ahead, "zz", "full-access"),
        "keybindings" => record(ahead, "zz", rules)
      }

      for broken <- [~s({"defaultRuntimeMode": "auto-accept-edits",), "", "[]"],
          check? <- [false, true] do
        File.write!(path, broken)
        if check?, do: send(Settings, :check)
        Settings.merge_shared(incoming)
        _ = :sys.get_state(Settings)

        assert File.read!(path) == broken
        # The MC runs on, no looser than before, and tells the members what it told them.
        assert {^ours, 1} = Settings.get()
        refute Settings.unreadable?()
        assert Map.delete(Settings.shared_records(), "keybindings") == held
      end

      # The rules, whose own file is fine, are taken up.
      assert HalC2.Keybindings.rules() == rules
      assert Settings.shared_records()["keybindings"] == incoming["keybindings"]
      refute_received {:hal_c2_settings, _, _}

      # Repaired without a change, it takes the member's newer setting at its next gossip.
      File.write!(path, JSON.encode!(ours))
      Settings.merge_shared(incoming)
      _ = :sys.get_state(Settings)
      expected = %{ours | "defaultRuntimeMode" => "full-access"}
      assert {^expected, 2} = Settings.get()
      assert JSON.decode!(File.read!(path)) == expected
      assert Settings.shared_records() == incoming
    end

    test "a member's rules are taken up while the document cannot be read since the start", %{
      path: path,
      records: records
    } do
      :ok = stop_supervised(Settings)
      seeded = %{"defaultRuntimeMode" => record(5, "zz", "approval-required")}
      File.write!(records, JSON.encode!(seeded))
      File.write!(path, "{not json")
      start_supervised!(Settings)

      rules = [%{"key" => "mod+j", "command" => "terminal.toggle"}]

      Settings.merge_shared(%{
        "defaultRuntimeMode" => record(6, "zz", "full-access"),
        "keybindings" => record(6, "zz", rules)
      })

      _ = :sys.get_state(Settings)

      assert HalC2.Keybindings.rules() == rules
      assert File.read!(path) == "{not json"
      assert Settings.unreadable?()
      assert {%{"defaultRuntimeMode" => "approval-required"}, 0} = Settings.get()
      expected = Map.put(seeded, "keybindings", record(6, "zz", rules))
      assert Settings.shared_records() == expected
      assert JSON.decode!(File.read!(records)) == expected
    end

    test "a hand edit to the document is weighed against a member's older setting, not written over",
         %{path: path, id: id} do
      {:ok, 1} = Settings.put(%{"worktreeSubmodules" => true}, 0)
      hand = %{"defaultRuntimeMode" => "approval-required", "environmentIcon" => "laptop"}
      File.write!(path, JSON.encode!(hand))

      # Newer than nothing this MC holds, but older than the edit; the other is newer.
      ahead = System.os_time(:millisecond) + 3_600_000

      Settings.merge_shared(%{
        "defaultRuntimeMode" => record(1, "zz", "full-access"),
        "defaultThreadEnvMode" => record(ahead, "zz", "worktree")
      })

      _ = :sys.get_state(Settings)

      expected = Map.put(hand, "defaultThreadEnvMode", "worktree")
      assert Settings.settings() == expected
      assert JSON.decode!(File.read!(path)) == expected

      assert %{
               "defaultRuntimeMode" => %{"by" => ^id, "value" => "approval-required"},
               "worktreeSubmodules" => %{"by" => ^id} = reset
             } = Settings.shared_records()

      refute Map.has_key?(reset, "value")
    end

    test "a hand edit of the document made while a member's setting is taken up is kept", %{
      path: path,
      records: records,
      id: id
    } do
      ours = %{"defaultRuntimeMode" => "approval-required"}
      {:ok, 1} = Settings.put(ours, 0)
      held = Settings.shared_records()
      :ok = Settings.watch(self())
      ahead = System.os_time(:millisecond) + 3_600_000
      incoming = %{"defaultRuntimeMode" => record(ahead, "zz", "full-access")}

      # Saved by hand after the merge read the file and before it writes.
      edited = JSON.encode!(Map.put(ours, "environmentIcon", "laptop"))
      edit = AfterRead.write(Process.whereis(Settings), path, edited)

      ExUnit.CaptureLog.capture_log(fn ->
        Settings.merge_shared(incoming)
        _ = :sys.get_state(Settings)
      end)

      assert AfterRead.made?(edit)
      assert File.read!(path) == edited
      assert {^ours, 1} = Settings.get()
      assert Settings.shared_records() == held
      assert JSON.decode!(File.read!(records)) == held
      assert Path.wildcard(Path.join(Path.dirname(path), "*.tmp"), match_dot: true) == []
      refute_received {:hal_c2_settings, _, _}

      # A client's save at such a moment is refused with a reason, and leaves the edit too.
      again = JSON.encode!(Map.put(ours, "environmentIcon", "desktop"))
      edit = AfterRead.write(Process.whereis(Settings), path, again)
      assert {:error, message} = Settings.update(&Map.put(&1, "defaultTheme", "x"))
      assert AfterRead.made?(edit)
      assert message =~ "changed meanwhile"
      assert File.read!(path) == again

      # The edit is taken up as any other, and the member's next gossip merged with it.
      Settings.merge_shared(incoming)
      _ = :sys.get_state(Settings)
      expected = %{"defaultRuntimeMode" => "full-access", "environmentIcon" => "desktop"}
      assert Settings.settings() == expected
      assert JSON.decode!(File.read!(path)) == expected
      assert Settings.shared_records() == incoming
      assert Settings.shared_records()["defaultRuntimeMode"]["by"] != id
    end

    test "a hand edit made while another is taken up with a secret in it is kept", %{path: path} do
      with_key = fn icon ->
        JSON.encode!(%{
          "environmentIcon" => icon,
          "providerInstances" => %{
            "codex" => %{
              "driver" => "codex",
              "environment" => [
                %{"name" => "OPENAI_API_KEY", "value" => "sk-" <> icon, "sensitive" => true}
              ]
            }
          }
        })
      end

      server = Process.whereis(Settings)
      File.write!(path, with_key.("laptop"))
      edit = AfterRead.write(server, path, with_key.("desktop"))

      ExUnit.CaptureLog.capture_log(fn ->
        send(Settings, :check)
        _ = :sys.get_state(Settings)
      end)

      assert AfterRead.made?(edit)
      assert File.read!(path) == with_key.("desktop")
      assert Process.whereis(Settings) == server
      assert {%{}, 0} = Settings.get()

      # The next check takes the later one up, its secret sealed out of the file.
      send(Settings, :check)
      _ = :sys.get_state(Settings)
      assert Settings.settings()["environmentIcon"] == "desktop"
      refute File.read!(path) =~ "sk-"
      assert HalC2.ProviderSecrets.value("codex", "OPENAI_API_KEY") == "sk-desktop"
    end

    test "a hand edit made as the MC starts is not written over", %{path: path} do
      :ok = stop_supervised(Settings)
      # The start ends the record of an instance deleted by hand, so it writes the file.
      plugins = %{"probe" => %{"providerInstances" => ["plugin_probe_work"]}}
      File.write!(path, JSON.encode!(%{"plugins" => plugins}))
      edited = JSON.encode!(%{"plugins" => plugins, "environmentIcon" => "laptop"})

      ExUnit.CaptureLog.capture_log(fn ->
        start = fn ->
          edit = AfterRead.write(self(), path, edited)
          {:ok, state, _} = Settings.init(nil)
          {AfterRead.made?(edit), state}
        end

        # The start reads the document again, and writes the edit cleaned up.
        assert {true, state} = start |> Task.async() |> Task.await()
        assert state.settings["environmentIcon"] == "laptop"
        assert JSON.decode!(File.read!(path)) == state.settings
        assert state.stamp == :erlang.md5(File.read!(path))
      end)

      start_supervised!(Settings)
      assert Settings.settings()["environmentIcon"] == "laptop"
      assert Settings.settings()["plugins"]["probe"]["providerInstances"] == []
    end

    test "a document put back as the MC starts keeps the secrets it stands for", %{path: path} do
      plain = &%{"name" => "TOKEN", "value" => &1, "sensitive" => true}

      doc = fn entry, password ->
        %{
          "providers" => %{"opencode" => %{"serverPassword" => password}},
          "providerInstances" => %{"work" => %{"driver" => "codex", "environment" => [entry]}},
          "mcpConnectors" => [
            %{"id" => "c1", "name" => "docs", "command" => "docs", "env" => [entry]}
          ]
        }
      end

      {:ok, 1} = Settings.put(doc.(plain.("kept"), "kept"), 0)
      :ok = stop_supervised(Settings)
      redacted = File.read!(path)
      refute redacted =~ "kept"

      # Other secrets typed into the file, taken back by hand as the MC starts with them.
      File.write!(path, JSON.encode!(doc.(plain.("typed"), "typed")))

      start = fn ->
        edit = AfterRead.write(self(), path, redacted)
        {:ok, state, _} = Settings.init(nil)
        {AfterRead.made?(edit), state}
      end

      assert {true, state} = start |> Task.async() |> Task.await()
      assert File.read!(path) == redacted
      assert state.settings == JSON.decode!(redacted)

      assert HalC2.ProviderSecrets.value("work", "TOKEN") == "kept"
      password = state.settings["providers"]["opencode"]["serverPassword"]

      assert HalC2.ProviderSecrets.setting({:provider, "opencode"}, "serverPassword", password) ==
               "kept"

      [id, name] = Enum.map(["c1", "TOKEN"], &Base.url_encode64(&1, padding: false))
      assert HalC2.Secrets.get("mcp-connector-#{id}-env-#{name}") == "kept"
    end

    test "a command's save beside the MC does not touch what the MC is writing", %{path: path} do
      :ok = stop_supervised(Settings)
      File.write!(path, JSON.encode!(%{"environmentIcon" => "laptop"}))
      # The MC's own next document, not in place yet.
      File.write!(path <> ".hal-c2.tmp", "the MC's")

      assert :ok = Settings.update(&Map.put(&1, "environmentIcon", "desktop"))
      assert JSON.decode!(File.read!(path)) == %{"environmentIcon" => "desktop"}
      assert File.read!(path <> ".hal-c2.tmp") == "the MC's"

      # One that fails leaves nothing of its own either.
      HalC2.Test.Env.put_app(:file_rename, fn _tmp, _path -> {:error, :eio} end)
      assert {:error, message} = Settings.update(&Map.put(&1, "environmentIcon", "x"))
      assert message =~ "settings.json"
      assert Path.wildcard(path <> ".*", match_dot: true) == [path <> ".hal-c2.tmp"]
    end

    test "a document an editor moved aside for a moment resets nothing", %{path: path} do
      ours = %{"defaultRuntimeMode" => "approval-required", "environmentIcon" => "laptop"}
      {:ok, 1} = Settings.put(ours, 0)
      held = Settings.shared_records()
      :ok = Settings.watch(self())
      ahead = System.os_time(:millisecond) + 3_600_000
      incoming = %{"defaultRuntimeMode" => record(ahead, "zz", "full-access")}
      text = File.read!(path)

      # Gone, half written and back, with a check and a member's change at each moment.
      for moment <- [:gone, "", binary_part(text, 0, 9), :gone] do
        if moment == :gone, do: File.rm!(path), else: File.write!(path, moment)
        Settings.merge_shared(incoming)
        send(Settings, :check)
        _ = :sys.get_state(Settings)

        assert File.read(path) == if(moment == :gone, do: {:error, :enoent}, else: {:ok, moment})
        assert {^ours, 1} = Settings.get()
        assert Settings.shared_records() == held
      end

      File.write!(path, text)
      send(Settings, :check)
      _ = :sys.get_state(Settings)
      assert {^ours, 1} = Settings.get()
      assert Settings.shared_records() == held
      refute_received {:hal_c2_settings, _, _}
    end

    test "a member's change leaves a hand-typed value no member could take up", %{path: path} do
      {:ok, 1} = Settings.put(%{"snoozeOptions" => [%{"kind" => "after", "minutes" => 60}]}, 0)
      held = Settings.shared_records()["snoozeOptions"]
      File.write!(path, JSON.encode!(%{"snoozeOptions" => "an hour"}))
      send(Settings, :check)
      ahead = System.os_time(:millisecond) + 3_600_000

      Settings.merge_shared(%{"defaultRuntimeMode" => record(ahead, "zz", "full-access")})
      _ = :sys.get_state(Settings)

      assert JSON.decode!(File.read!(path)) ==
               %{"snoozeOptions" => "an hour", "defaultRuntimeMode" => "full-access"}

      assert Settings.shared_records()["snoozeOptions"] == held
    end

    test "a server from before the merge read the document takes up what changed by hand", %{
      path: path
    } do
      {:ok, 1} = Settings.put(%{"defaultRuntimeMode" => "approval-required"}, 0)
      held = Settings.shared_records()
      ahead = System.os_time(:millisecond) + 3_600_000
      incoming = %{"defaultRuntimeMode" => record(ahead, "zz", "full-access")}

      :sys.replace_state(Settings, &Map.delete(&1, :gone))
      :ok = :sys.suspend(Settings)
      :ok = :sys.change_code(Settings, Settings, nil, :hot)
      :ok = :sys.resume(Settings)

      File.write!(path, "{not json")
      Settings.merge_shared(incoming)
      send(Settings, :check)
      _ = :sys.get_state(Settings)
      assert File.read!(path) == "{not json"
      assert Settings.shared_records() == held

      File.write!(path, JSON.encode!(%{"environmentIcon" => "laptop"}))
      Settings.merge_shared(incoming)
      _ = :sys.get_state(Settings)

      assert Settings.settings() ==
               %{"environmentIcon" => "laptop", "defaultRuntimeMode" => "full-access"}
    end

    test "a client's edit queued behind a member's rules is made on top of them", %{id: id} do
      :ok = Settings.watch(self())
      ours = %{"key" => "mod+k", "command" => "commandPalette.toggle"}
      theirs = [%{"key" => "mod+j", "command" => "terminal.toggle"}]
      ahead = System.os_time(:millisecond) + 3_600_000

      # The edit reads the rules only once the member's are in the file.
      :ok = :sys.suspend(Settings)
      Settings.merge_shared(%{"keybindings" => record(ahead, "zz", theirs)})
      edit = Task.async(fn -> HalC2.Keybindings.upsert(ours) end)
      :ok = :sys.resume(Settings)
      both = theirs ++ [ours]
      assert {:ok, %{"rules" => ^both}} = Task.await(edit)

      assert HalC2.Keybindings.rules() == both

      assert %{"keybindings" => %{"at" => at, "by" => ^id, "value" => ^both}} =
               Settings.shared_records()

      assert at > ahead
      assert_received {:hal_c2_keybindings, _, ^theirs}
      assert_received {:hal_c2_keybindings, _, ^both}
    end

    test "a hand edit to the rules file is weighed against a member's older rules, not written over",
         %{id: id} do
      ours = [%{"key" => "mod+k", "command" => "commandPalette.toggle"}]
      theirs = [%{"key" => "mod+j", "command" => "terminal.toggle"}]
      File.write!(HalC2.Keybindings.path(), JSON.encode!(ours))

      Settings.merge_shared(%{"keybindings" => record(1, "zz", theirs)})
      _ = :sys.get_state(Settings)

      assert HalC2.Keybindings.rules() == ours
      assert %{"keybindings" => %{"by" => ^id, "value" => ^ours}} = Settings.shared_records()
    end

    test "a member's newer rules are not written over a rules file that cannot be used", %{
      path: path
    } do
      ours = %{"key" => "mod+k", "command" => "commandPalette.toggle"}
      {:ok, _} = HalC2.Keybindings.upsert(ours)
      held = Settings.shared_records()["keybindings"]
      file = HalC2.Keybindings.path()
      theirs = [%{"key" => "mod+j", "command" => "terminal.toggle"}]
      ahead = System.os_time(:millisecond) + 3_600_000

      incoming = %{
        "keybindings" => record(ahead, "zz", theirs),
        "defaultRuntimeMode" => record(ahead, "zz", "full-access")
      }

      broken = ~s([{"key": "mod+k", "command": "commandPalette.toggle"},)

      ExUnit.CaptureLog.capture_log(fn ->
        File.write!(file, broken)
        Settings.merge_shared(incoming)
        _ = :sys.get_state(Settings)
      end)

      # The rest of what the member sent is taken up, and the members are still told the
      # rules this MC last read.
      assert File.read!(file) == broken
      assert JSON.decode!(File.read!(path)) == %{"defaultRuntimeMode" => "full-access"}
      assert Settings.shared_records()["keybindings"] == held

      # A restart on the broken file forgets nothing either.
      ExUnit.CaptureLog.capture_log(fn ->
        :ok = stop_supervised(Settings)
        start_supervised!(Settings)
      end)

      assert Settings.shared_records()["keybindings"] == held

      # Repaired without a change, it takes the member's newer rules at its next gossip.
      File.write!(file, JSON.encode!([ours]))
      Settings.merge_shared(incoming)
      _ = :sys.get_state(Settings)
      assert HalC2.Keybindings.rules() == theirs
      assert Settings.shared_records() == incoming
    end

    test "a hand edit made while a member's rules are taken up lets the rules go, not the rest",
         %{
           path: path,
           records: records,
           id: id
         } do
      ours = %{"key" => "mod+k", "command" => "commandPalette.toggle"}
      hand = %{"key" => "mod+p", "command" => "diff.toggle"}
      theirs = [%{"key" => "mod+j", "command" => "terminal.toggle"}]
      {:ok, _} = HalC2.Keybindings.upsert(ours)
      held = Settings.shared_records()
      :ok = Settings.watch(self())
      file = HalC2.Keybindings.path()
      ahead = System.os_time(:millisecond) + 3_600_000

      incoming = %{
        "keybindings" => record(ahead, "zz", theirs),
        "defaultRuntimeMode" => record(ahead, "zz", "full-access")
      }

      # Saved by hand after the merge read the file and before it writes.
      edited = JSON.encode!([ours, hand])
      edit = AfterRead.write(Process.whereis(Settings), file, edited)

      ExUnit.CaptureLog.capture_log(fn ->
        Settings.merge_shared(incoming)
        _ = :sys.get_state(Settings)
      end)

      assert AfterRead.made?(edit)
      assert File.read!(file) == edited
      assert JSON.decode!(File.read!(path)) == %{"defaultRuntimeMode" => "full-access"}
      left = Map.put(held, "defaultRuntimeMode", incoming["defaultRuntimeMode"])
      assert Settings.shared_records() == left
      assert JSON.decode!(File.read!(records)) == left
      assert {%{"defaultRuntimeMode" => "full-access"}, 1} = Settings.get()
      assert Path.wildcard(Path.join(Path.dirname(file), "*.tmp"), match_dot: true) == []
      refute_received {:hal_c2_keybindings, _, _}

      # The edit is taken up as any other, and the member's next gossip weighed against it.
      send(Settings, :check)
      _ = :sys.get_state(Settings)
      assert_received {:hal_c2_keybindings, _, [^ours, ^hand]}

      assert %{"keybindings" => %{"by" => ^id, "value" => [^ours, ^hand]}} =
               Settings.shared_records()

      Settings.merge_shared(incoming)
      _ = :sys.get_state(Settings)
      assert HalC2.Keybindings.rules() == [ours, hand]

      # The edit is the newer one; what the member changes after it is taken up.
      later = %{"keybindings" => record(ahead + 3_600_000, "zz", theirs)}
      Settings.merge_shared(later)
      _ = :sys.get_state(Settings)
      assert HalC2.Keybindings.rules() == theirs
      assert Settings.shared_records() == Map.merge(incoming, later)
      assert JSON.decode!(File.read!(path)) == %{"defaultRuntimeMode" => "full-access"}
    end

    test "a member's rules are not written over a rules file an editor just emptied" do
      ours = %{"key" => "mod+k", "command" => "commandPalette.toggle"}
      {:ok, _} = HalC2.Keybindings.upsert(ours)
      held = Settings.shared_records()
      theirs = [%{"key" => "mod+j", "command" => "terminal.toggle"}]
      ahead = System.os_time(:millisecond) + 3_600_000

      File.write!(HalC2.Keybindings.path(), "")
      Settings.merge_shared(%{"keybindings" => record(ahead, "zz", theirs)})
      _ = :sys.get_state(Settings)

      assert File.read!(HalC2.Keybindings.path()) == ""
      assert Settings.shared_records() == held
    end

    test "a member's rules leave what else the user wrote in the file" do
      ours = %{"key" => "mod+k", "command" => "commandPalette.toggle"}
      theirs = %{"key" => "mod+j", "command" => "terminal.toggle"}
      commented = Map.put(ours, "comment", "mine")
      File.write!(HalC2.Keybindings.path(), JSON.encode!(["// mine", commented]))
      ahead = System.os_time(:millisecond) + 3_600_000

      Settings.merge_shared(%{"keybindings" => record(ahead, "zz", [ours, theirs])})
      _ = :sys.get_state(Settings)

      assert JSON.decode!(File.read!(HalC2.Keybindings.path())) == ["// mine", commented, theirs]
    end

    test "a server from before the check read the rules file takes up what changed by hand" do
      :ok = Settings.watch(self())
      ours = %{"key" => "mod+k", "command" => "commandPalette.toggle"}
      {:ok, _} = HalC2.Keybindings.upsert(ours)
      assert_received {:hal_c2_keybindings, _, [^ours]}

      upgrade = fn ->
        :sys.replace_state(Settings, &Map.delete(&1, :keybindings))
        :ok = :sys.suspend(Settings)
        :ok = :sys.change_code(Settings, Settings, nil, :hot)
        :ok = :sys.resume(Settings)
        send(Settings, :check)
        _ = :sys.get_state(Settings)
      end

      # The rules its watchers were told are the record's, so nothing is said of them again.
      upgrade.()
      refute_received {:hal_c2_keybindings, _, _}

      theirs = %{"key" => "mod+j", "command" => "terminal.toggle"}
      File.write!(HalC2.Keybindings.path(), JSON.encode!([ours, theirs]))
      upgrade.()
      assert_received {:hal_c2_keybindings, _, [^ours, ^theirs]}
      assert %{"keybindings" => %{"value" => [^ours, ^theirs]}} = Settings.shared_records()
    end

    test "a hand edit is announced and stamped once, however often members gossip", %{id: id} do
      :ok = Settings.watch(self())
      ours = [%{"key" => "mod+k", "command" => "commandPalette.toggle"}]
      File.write!(HalC2.Keybindings.path(), JSON.encode!(ours))
      send(Settings, :check)
      _ = :sys.get_state(Settings)

      assert %{"keybindings" => %{"by" => ^id, "value" => ^ours}} =
               shared = Settings.shared_records()

      assert_received {:hal_c2_keybindings, _, ^ours}

      # What a member that took the edit up sends back.
      for _ <- 1..2 do
        Settings.merge_shared(shared)
        send(Settings, :check)
        _ = :sys.get_state(Settings)
      end

      assert Settings.shared_records() == shared
      refute_received {:hal_c2_keybindings, _, _}
    end

    test "a member's empty rule list is kept as it arrived, not stamped over by the file" do
      {:ok, _} = HalC2.Keybindings.upsert(%{"key" => "mod+k", "command" => "x"})
      _ = :sys.get_state(Settings)
      ahead = System.os_time(:millisecond) + 3_600_000

      Settings.merge_shared(%{"keybindings" => record(ahead, "zz", [])})
      _ = :sys.get_state(Settings)
      _ = :sys.get_state(Settings)

      assert HalC2.Keybindings.rules() == []
      assert Settings.shared_records()["keybindings"] == %{"at" => ahead, "by" => "zz"}
    end

    test "a rule written with a null condition is shared without one" do
      :ok = stop_supervised(Settings)
      rules = [%{"key" => "mod+k", "command" => "commandPalette.toggle", "when" => nil}]
      File.write!(HalC2.Keybindings.path(), JSON.encode!(rules))
      start_supervised!(Settings)

      bare = [%{"key" => "mod+k", "command" => "commandPalette.toggle"}]
      assert HalC2.Keybindings.rules() == bare
      shared = Settings.shared_records()
      assert %{"keybindings" => %{"value" => ^bare}} = shared
      assert Shared.sanitize(shared) == shared
    end

    test "a deleted document is learned again from the members, not shared as a reset", %{
      path: path
    } do
      {:ok, 1} = Settings.put(%{"defaultRuntimeMode" => "full-access"}, 0)
      %{"defaultRuntimeMode" => %{"at" => at}} = Settings.shared_records()
      held = Settings.shared_records()
      File.rm!(path)
      send(Settings, :check)
      _ = :sys.get_state(Settings)

      # Gone at one check, it can be an editor's save half done; gone at the next, it is not.
      assert Settings.shared_records() == held
      send(Settings, :check)
      _ = :sys.get_state(Settings)
      assert Settings.shared_records() == %{}

      Settings.merge_shared(%{"defaultRuntimeMode" => record(at - 1, "zz", "approval-required")})
      _ = :sys.get_state(Settings)
      assert {%{"defaultRuntimeMode" => "approval-required"}, _} = Settings.get()
    end

    test "sensitive provider variables never reach the shared records" do
      doc = %{
        "defaultRuntimeMode" => "full-access",
        "providerInstances" => %{
          "codex" => %{
            "driver" => "codex",
            "environment" => [
              %{"name" => "OPENAI_API_KEY", "value" => "sk-secret", "sensitive" => true}
            ]
          }
        }
      }

      {:ok, 1} = Settings.put(doc, 0)
      refute inspect(Settings.shared_records()) =~ "sk-secret"
      assert Map.keys(Settings.shared_records()) == ["defaultRuntimeMode"]
    end

    test "a settings server updated in place from before takes up the records", %{id: id} do
      {:ok, 1} = Settings.put(%{"worktreeSubmodules" => true}, 0)
      :sys.replace_state(Settings, &Map.drop(&1, [:id, :shared, :held]))

      :ok = :sys.suspend(Settings)
      :ok = :sys.change_code(Settings, Settings, nil, :hot)
      :ok = :sys.resume(Settings)

      assert %{id: ^id, held: false, shared: %{"worktreeSubmodules" => %{"value" => true}}} =
               :sys.get_state(Settings)
    end

    test "a settings server updated in place reads the values this version retired" do
      {:ok, 1} = Settings.put(%{"responseStreamingMode" => "final"}, 0)
      %{"responseStreamingMode" => %{"at" => at}} = Settings.shared_records()

      # The release before kept "token" as it was, in the file and in its state.
      path = Path.join(HalC2.Paths.config_dir(), "settings.json")
      File.write!(path, JSON.encode!(%{"responseStreamingMode" => "token"}))

      :sys.replace_state(Settings, fn state ->
        %{
          state
          | settings: %{"responseStreamingMode" => "token"},
            shared: put_in(state.shared, ["responseStreamingMode", "value"], "token")
        }
      end)

      :ok = :sys.suspend(Settings)
      :ok = :sys.change_code(Settings, Settings, nil, :hot)
      :ok = :sys.resume(Settings)
      send(Settings, :check)
      :sys.get_state(Settings)

      assert %{"responseStreamingMode" => "paragraph"} = Settings.settings()

      assert %{"responseStreamingMode" => %{"value" => "paragraph", "at" => ^at}} =
               Settings.shared_records()
    end
  end
end
