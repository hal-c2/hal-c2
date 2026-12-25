defmodule HalC2.KeybindingsTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)
    on_exit(fn -> Application.put_env(:hal_c2, :home, previous) end)
    # Edits are made by the settings server, in turn with a member's rules.
    start_supervised!(HalC2.Settings)
    %{path: Path.join(dir, "keybindings.json")}
  end

  test "rules are added, replaced, and removed in the user's file", %{path: path} do
    assert HalC2.Keybindings.rules() == []

    {:ok, _} = HalC2.Keybindings.upsert(%{"key" => "mod+j", "command" => "terminal.toggle"})

    {:ok, %{"rules" => rules}} =
      HalC2.Keybindings.upsert(%{
        "key" => "mod+shift+j",
        "command" => "terminal.toggle",
        "replace" => %{"key" => "mod+j", "command" => "terminal.toggle"}
      })

    assert rules == [%{"key" => "mod+shift+j", "command" => "terminal.toggle"}]
    assert JSON.decode!(File.read!(path)) == rules
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600

    {:ok, %{"rules" => []}} =
      HalC2.Keybindings.remove(%{"key" => "mod+shift+j", "command" => "terminal.toggle"})
  end

  test "a file saved with a byte-order mark keeps its rules through an edit", %{path: path} do
    File.write!(path, "\uFEFF" <> ~s([{"key": "mod+j", "command": "terminal.toggle"}]))
    assert [%{"key" => "mod+j"}] = HalC2.Keybindings.rules()

    {:ok, %{"rules" => rules}} =
      HalC2.Keybindings.upsert(%{"key" => "mod+k", "command" => "commandPalette.toggle"})

    assert ["mod+j", "mod+k"] = rules |> Enum.map(& &1["key"]) |> Enum.sort()
  end

  # keybindings.json kept in a dotfiles repository and linked into place stays a link:
  # an edit writes where the link leads, as a save of settings.json does.
  test "a linked rules file stays a link through an upsert and a remove", %{
    tmp_dir: dir,
    path: path
  } do
    target = Path.join([dir, "dotfiles", "keybindings.json"])
    File.mkdir_p!(Path.dirname(target))
    File.write!(target, "[]")
    File.ln_s!(target, path)
    rule = %{"key" => "mod+j", "command" => "terminal.toggle"}

    assert {:ok, %{"rules" => [^rule]}} = HalC2.Keybindings.upsert(rule)
    assert {:ok, %{type: :symlink}} = File.lstat(path)
    assert JSON.decode!(File.read!(target)) == [rule]
    assert Bitwise.band(File.stat!(target).mode, 0o777) == 0o600

    assert {:ok, %{"rules" => []}} = HalC2.Keybindings.remove(rule)
    assert {:ok, %{type: :symlink}} = File.lstat(path)
    assert JSON.decode!(File.read!(target)) == []
    refute File.exists?(target <> ".hal-c2.tmp")
    refute File.exists?(path <> ".hal-c2.tmp")
  end

  test "a rules file that cannot be written fails the edit, and the settings server stays up",
       %{path: path} do
    {_, version} = HalC2.Settings.get()
    server = Process.whereis(HalC2.Settings)
    :ok = HalC2.Settings.watch(self())
    # The rules are written to `<path>.hal-c2.tmp` first; a directory there refuses them.
    File.mkdir_p!(path <> ".hal-c2.tmp")

    assert {:error, message} =
             HalC2.Keybindings.upsert(%{"key" => "mod+j", "command" => "terminal.toggle"})

    assert message =~ "keybindings.json.hal-c2.tmp"
    assert Process.whereis(HalC2.Settings) == server
    assert {_, ^version} = HalC2.Settings.get()
    assert HalC2.Keybindings.rules() == []
    refute_received {:hal_c2_keybindings, _, _}

    File.rmdir!(path <> ".hal-c2.tmp")
    rule = %{"key" => "mod+j", "command" => "terminal.toggle"}
    assert {:ok, %{"rules" => [^rule]}} = HalC2.Keybindings.upsert(rule)
    # The watch survived the failed edit.
    assert_received {:hal_c2_keybindings, _, [^rule]}
  end

  test "an edit whose record cannot be saved stands and is stamped, and the next one saves it",
       %{path: path} do
    rule = %{"key" => "mod+j", "command" => "terminal.toggle"}
    other = %{"key" => "mod+k", "command" => "commandPalette.toggle"}
    server = Process.whereis(HalC2.Settings)
    # The records are written to `settings-shared.json.hal-c2.tmp` first.
    tmp = Path.join(HalC2.Paths.config_dir(), "settings-shared.json.hal-c2.tmp")
    File.mkdir_p!(tmp)

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:ok, %{"rules" => [^rule]}} = HalC2.Keybindings.upsert(rule)
    end)

    assert JSON.decode!(File.read!(path)) == [rule]
    assert Process.whereis(HalC2.Settings) == server
    assert %{"keybindings" => %{"value" => [^rule]}} = HalC2.Settings.shared_records()
    refute File.exists?(Path.join(HalC2.Paths.config_dir(), "settings-shared.json"))

    File.rmdir!(tmp)
    {:ok, _} = HalC2.Keybindings.upsert(other)
    assert %{"keybindings" => %{"value" => [^rule, ^other]}} = HalC2.Settings.shared_records()

    assert %{"keybindings" => %{"value" => [^rule, ^other]}} =
             JSON.decode!(File.read!(Path.join(HalC2.Paths.config_dir(), "settings-shared.json")))
  end

  test "entries that are not rules are skipped", %{path: path} do
    File.write!(path, ~s([{"key": "mod+k", "command": "commandPalette.toggle"}, 3, {"key": 1}]))

    assert HalC2.Keybindings.rules() == [
             %{"key" => "mod+k", "command" => "commandPalette.toggle"}
           ]
  end

  # A program holding the file makes the rename fail on Windows: the save waits it out
  # for a bounded number of tries, then gives up and leaves the file as it was.
  describe "on Windows, a program holding the file" do
    setup do
      put_env(:os_type, {:win32, :nt})
      put_env(:hold_wait_ms, 0)
      :ok
    end

    defp put_env(key, value) do
      previous = Application.fetch_env(:hal_c2, key)
      Application.put_env(:hal_c2, key, value)

      on_exit(fn ->
        case previous do
          {:ok, old} -> Application.put_env(:hal_c2, key, old)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end)
    end

    defp hold(count) do
      holds = :counters.new(1, [])
      :counters.put(holds, 1, count)

      put_env(:file_rename, fn tmp, path ->
        :counters.add(holds, 1, -1)
        if :counters.get(holds, 1) >= 0, do: {:error, :ebusy}, else: File.rename(tmp, path)
      end)
    end

    @rule %{"key" => "mod+j", "command" => "terminal.toggle"}

    test "the save is made once it lets go", %{path: path} do
      hold(20)
      assert {:ok, %{"rules" => [@rule]}} = HalC2.Keybindings.upsert(@rule)
      assert JSON.decode!(File.read!(path)) == [@rule]
    end

    test "the save gives up after about two seconds and leaves no file behind", %{path: path} do
      hold(21)
      assert {:error, _} = HalC2.Settings.edit_keybindings(&(&1 ++ [@rule]))
      refute File.exists?(path)
      assert File.ls!(Path.dirname(path)) |> Enum.filter(&(&1 =~ "keybindings")) == []
    end

    test "a file saved by someone else meanwhile is kept", %{path: path} do
      theirs = %{"key" => "mod+k", "command" => "commandPalette.toggle"}

      put_env(:file_rename, fn _tmp, _path ->
        File.write!(path, JSON.encode!([theirs]))
        {:error, :eacces}
      end)

      assert {:error, message} = HalC2.Settings.edit_keybindings(&(&1 ++ [@rule]))
      assert message =~ "changed meanwhile"
      assert JSON.decode!(File.read!(path)) == [theirs]
    end

    test "a holder that blocks reads too is waited out, not taken for a change", %{path: path} do
      File.write!(path, "[]")
      on_exit(fn -> File.chmod(path, 0o600) end)

      put_env(:file_rename, fn _tmp, path ->
        File.chmod!(path, 0o000)
        {:error, :eacces}
      end)

      assert {:error, message} = HalC2.Settings.edit_keybindings(&(&1 ++ [@rule]))
      refute message =~ "changed meanwhile"
      assert message =~ "permission denied"
      File.chmod!(path, 0o600)
      assert File.read!(path) == "[]"
    end
  end

  test "on any other system a held file fails the save at once", %{path: path} do
    tries = :counters.new(1, [])
    previous = Application.fetch_env(:hal_c2, :file_rename)

    Application.put_env(:hal_c2, :file_rename, fn _tmp, _path ->
      :counters.add(tries, 1, 1)
      {:error, :eacces}
    end)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:hal_c2, :file_rename, old)
        :error -> Application.delete_env(:hal_c2, :file_rename)
      end
    end)

    assert {:error, _} =
             HalC2.Settings.edit_keybindings(&(&1 ++ [%{"key" => "a", "command" => "b"}]))

    assert :counters.get(tries, 1) == 1
    refute File.exists?(path)
  end
end
