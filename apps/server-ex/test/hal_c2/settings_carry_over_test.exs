defmodule HalC2.Settings.CarryOverTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias HalC2.{Settings, Store}
  alias HalC2.Settings.CarryOver

  @moduletag :tmp_dir
  @mark "settings:used-providers-kept"

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    start_supervised!({Store, path: Path.join(dir, "hal-c2.sqlite")})
    %{path: Path.join(dir, "settings.json")}
  end

  # The settings as this MC starts on `document` (nil for none).
  defp settings(path, document) do
    if document, do: File.write!(path, JSON.encode!(document))
    start_supervised!(Settings)
  end

  defp restart(path, document \\ nil) do
    :ok = stop_supervised(Settings)
    settings(path, document)
  end

  defp saved(path), do: path |> File.read!() |> JSON.decode!()

  # A thread with the sidebar row that names what it ran on.
  defp thread(id, used) do
    thread_without_row(id)
    row = %{"id" => id, "providerInstanceHistory" => used}
    :ok = Store.put_shell(id, 1, {"thread", row})
  end

  defp thread_without_row(id),
    do: {:ok, _} = Store.append([{:thread, id, [{"thread", id, %{"s" => %{"id" => id}}}]}])

  defp mark, do: Store.meta(Store.path(), @mark)

  describe "an agent threads already used" do
    test "is turned on once, beside what the user wrote", %{path: path} do
      thread("t1", ["codex", "grok"])
      thread("t2", ["grok"])
      document = %{"future" => 1, "providers" => %{"grok" => %{"customModels" => ["m"]}}}
      settings(path, document)

      assert CarryOver.run() == :ok
      kept = put_in(document, ["providers", "grok", "enabled"], true)
      assert saved(path) == kept
      assert mark() == "1"

      # Reset by the user since: threads that used it do not turn it on again.
      restart(path, document)
      assert CarryOver.run() == :ok
      assert saved(path) == document
    end

    test "is turned on as the instance it was added as", %{path: path} do
      thread("t1", ["grok_work"])
      settings(path, %{"providerInstances" => %{"grok_work" => %{"driver" => "grok"}}})
      assert CarryOver.run() == :ok

      assert saved(path) == %{
               "providerInstances" => %{"grok_work" => %{"driver" => "grok", "enabled" => true}}
             }
    end

    test "stays as chosen, wherever the choice is", %{path: path} do
      thread("t1", ["grok"])

      settings(path, %{})

      for choice <- [
            %{"providers" => %{"grok" => %{"enabled" => false}}},
            %{"providerInstances" => %{"grok" => %{"driver" => "grok", "enabled" => false}}},
            %{
              "providerInstances" => %{
                "grok" => %{"driver" => "grok", "config" => %{"enabled" => false}}
              }
            },
            %{
              "projectSettingsOverrides" => %{
                "p" => %{"providerInstances" => %{"grok" => %{"enabled" => false}}}
              }
            }
          ] do
        :ok = Store.delete_meta(@mark)
        restart(path, choice)
        assert CarryOver.run() == :ok
        assert saved(path) == choice
        assert mark() == "1"
      end
    end

    test "leaves a fresh install, and agents that are not optional, alone", %{path: path} do
      thread("t1", ["codex", "claudeAgent", "gone_instance"])
      settings(path, nil)
      assert CarryOver.run() == :ok
      refute File.exists?(path)
      assert mark() == "1"
    end

    test "is asked about again while a thread has no row to say", %{path: path} do
      thread_without_row("t1")
      settings(path, nil)
      assert CarryOver.run() == :ok
      assert mark() == nil

      :ok =
        Store.put_shell("t1", 1, {"thread", %{"id" => "t1", "providerInstanceHistory" => ["pi"]}})

      assert CarryOver.run() == :ok
      assert saved(path) == %{"providers" => %{"pi" => %{"enabled" => true}}}
      assert mark() == "1"
    end

    # An unread store is not one no thread used the agent in.
    test "is asked about again when the store could not be read", %{path: path} do
      thread("t1", ["grok"])
      settings(path, nil)
      :ok = stop_supervised(Store)
      assert capture_log(fn -> assert CarryOver.run() == :ok end) =~ "at the next start"
      refute File.exists?(path)

      start_supervised!({Store, path: Path.join(Path.dirname(path), "hal-c2.sqlite")})
      assert mark() == nil
      assert CarryOver.run() == :ok
      assert saved(path)["providers"] == %{"grok" => %{"enabled" => true}}
    end

    test "is asked about again when the settings could not be saved", %{path: path} do
      thread("t1", ["grok"])
      settings(path, %{"timestampFormat" => "24-hour"})
      File.mkdir!(path <> ".hal-c2.tmp")
      assert capture_log(fn -> assert CarryOver.run() == :ok end) =~ "at the next start"
      assert saved(path) == %{"timestampFormat" => "24-hour"}
      assert mark() == nil

      File.rmdir!(path <> ".hal-c2.tmp")
      assert CarryOver.run() == :ok
      assert saved(path)["providers"] == %{"grok" => %{"enabled" => true}}
      assert mark() == "1"
    end

    test "is found already on by the start after an MC killed before the mark", %{path: path} do
      thread("t1", ["grok"])
      settings(path, nil)
      assert CarryOver.run() == :ok
      once = File.read!(path)
      :ok = Store.delete_meta(@mark)

      restart(path)
      assert CarryOver.run() == :ok
      assert File.read!(path) == once
      assert mark() == "1"
    end
  end

  describe "settings an older version kept per project" do
    test "become overrides, where one already there wins" do
      assert CarryOver.fold(%{
               "future" => 1,
               "projectAutoPullOverrides" => %{"a" => true, "b" => false},
               "projectAgentBrowserAccessOverrides" => %{"a" => false},
               "projectSettingsOverrides" => %{"a" => %{"defaultAutoPull" => false, "new" => 1}}
             }) == %{
               "future" => 1,
               "projectSettingsOverrides" => %{
                 "a" => %{
                   "defaultAutoPull" => false,
                   "enableAgentBrowserAccess" => false,
                   "new" => 1
                 },
                 "b" => %{"defaultAutoPull" => false}
               }
             }
    end

    test "keep a project's choice of the default scripts" do
      settings = %{"projectScriptOverrides" => %{"a" => nil, "b" => []}}

      assert CarryOver.fold(settings) == %{
               "projectScriptOverrides" => %{"a" => nil},
               "projectSettingsOverrides" => %{"b" => %{"defaultProjectScripts" => []}}
             }
    end

    test "are not taken from a document that has the overrides beside them" do
      settings = %{
        "projectSettingsFolded" => false,
        "projectAutoPullOverrides" => %{"a" => true},
        "projectSettingsOverrides" => %{}
      }

      assert CarryOver.fold(settings) == settings
    end

    test "leave their map in the write that carries them", %{path: path} do
      settings(path, %{"projectAutoPullOverrides" => %{"a" => true}})
      File.mkdir!(path <> ".hal-c2.tmp")
      capture_log(fn -> assert CarryOver.run() == :ok end)
      assert saved(path) == %{"projectAutoPullOverrides" => %{"a" => true}}

      File.rmdir!(path <> ".hal-c2.tmp")
      assert CarryOver.run() == :ok

      assert saved(path) == %{
               "projectSettingsOverrides" => %{"a" => %{"defaultAutoPull" => true}}
             }
    end
  end
end
