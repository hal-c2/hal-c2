defmodule HalC2.EnvironmentThemesTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :theme_check_ms, nil)
    on_exit(fn -> Application.delete_env(:hal_c2, :theme_check_ms) end)
    themes = Path.join(dir, "themes")
    File.mkdir_p!(themes)
    %{themes: themes}
  end

  defp write(dir, name, content),
    do:
      File.write!(
        Path.join(dir, name),
        if(is_binary(content), do: content, else: JSON.encode!(content))
      )

  test "only small, well-formed, colored themes under their filename's id are published",
       %{themes: dir} do
    write(dir, "desk.json", %{
      "id" => "someone-else",
      "name" => "Desk",
      "appearance" => "dark",
      "canvas" => "#101010",
      "accent" => "#ff8800",
      "extra" => true
    })

    write(dir, "palette.json", %{
      "version" => 1,
      "name" => "Palette",
      "appearance" => "light",
      "colors" => %{"background" => "oklch(0.98 0 0)"}
    })

    # Colorless, a reserved id, a bad color, broken JSON, too big, and a symlink.
    write(dir, "plain.json", %{"name" => "Plain", "appearance" => "dark"})

    write(dir, "dark.json", %{
      "name" => "D",
      "appearance" => "dark",
      "canvas" => "#000",
      "accent" => "#fff"
    })

    write(dir, "bad.json", %{
      "name" => "B",
      "appearance" => "dark",
      "canvas" => "red",
      "accent" => "#fff"
    })

    write(dir, "broken.json", "{")
    write(dir, "huge.json", String.duplicate(" ", 40_000) <> "{}")
    File.ln_s!(Path.join(dir, "desk.json"), Path.join(dir, "link.json"))

    assert [
             %{"id" => "desk", "name" => "Desk", "canvas" => "#101010"} = desk,
             %{"id" => "palette", "colors" => %{"background" => _}}
           ] = HalC2.EnvironmentThemes.read()

    refute Map.has_key?(desk, "extra")
  end

  test "watchers of the MC's settings hear about a change", %{themes: dir} do
    start_supervised!(HalC2.Settings)
    start_supervised!(HalC2.EnvironmentThemes)
    :ok = HalC2.Settings.watch(self())
    assert HalC2.EnvironmentThemes.current() == []

    write(dir, "desk.json", %{
      "name" => "Desk",
      "appearance" => "dark",
      "canvas" => "#101010",
      "accent" => "#f80"
    })

    send(HalC2.EnvironmentThemes, :check)

    assert_receive {:hal_c2_themes, _, [%{"id" => "desk"}]}, 1_000
  end

  defp theme(name, extra \\ %{}),
    do:
      Map.merge(
        %{"name" => name, "appearance" => "dark", "canvas" => "#101010", "accent" => "#f80"},
        extra
      )

  # A theme file of exactly `bytes`.
  defp sized(bytes) do
    json = JSON.encode!(theme("Sized"))
    json <> String.duplicate(" ", bytes - byte_size(json))
  end

  defp source(dir, name, content) do
    path = Path.join(dir, "source")
    File.mkdir_p!(path)
    write(path, name, content)
    Path.join(path, name)
  end

  defp published, do: Enum.map(HalC2.EnvironmentThemes.read(), & &1["id"])

  test "a file that does not fit leaves a smaller one after it published", %{themes: dir} do
    for i <- 1..6, do: write(dir, "a#{i}.json", sized(31 * 1024))
    write(dir, "b.json", sized(31 * 1024))
    write(dir, "c.json", theme("C"))

    assert published() == ~w(a1 a2 a3 a4 a5 a6 c)
  end

  test "a theme with no room beside the published ones is refused and nothing changes",
       %{themes: dir, tmp_dir: tmp} do
    for i <- 1..6, do: write(dir, "a#{i}.json", sized(31 * 1024))

    assert {:error, message} =
             HalC2.EnvironmentThemes.publish(source(tmp, "z.json", sized(31 * 1024)))

    assert message =~ "192 KB"

    # Sorting first, it would push a published theme out, which is refused too.
    assert {:error, _} =
             HalC2.EnvironmentThemes.publish(source(tmp, "a0.json", sized(31 * 1024)))

    for i <- 1..26, do: write(dir, "n#{i}.json", "{}")

    assert {:error, message} =
             HalC2.EnvironmentThemes.publish(source(tmp, "z.json", theme("Z")))

    assert message =~ "32 theme files"
    assert length(File.ls!(dir)) == 32
    refute File.exists?(Path.join(tmp, "settings.json"))
    # Replacing one of the 32 needs no new room.
    assert {:ok, "a1"} = HalC2.EnvironmentThemes.publish(source(tmp, "a1.json", theme("New")))
  end

  test "a failure to set the default puts back what the folder held",
       %{themes: dir, tmp_dir: tmp} do
    write(dir, "desk.json", theme("Earlier"))
    write(tmp, "elsewhere.json", theme("Linked"))
    File.ln_s!(Path.join(tmp, "elsewhere.json"), Path.join(dir, "linked.json"))
    earlier = File.read!(Path.join(dir, "desk.json"))
    HalC2.Test.Env.put_app(:file_rename, fn _tmp, _path -> {:error, :eio} end)

    for id <- ~w(desk linked fresh) do
      assert {:error, message} =
               HalC2.EnvironmentThemes.publish(source(tmp, "new.json", theme("New")), id)

      assert message =~ "settings.json"
    end

    assert File.read!(Path.join(dir, "desk.json")) == earlier
    assert File.read_link!(Path.join(dir, "linked.json")) == Path.join(tmp, "elsewhere.json")
    assert Enum.sort(File.ls!(dir)) == ["desk.json", "linked.json"]
  end

  test "a file too large to be a theme is not read or replaced", %{themes: dir, tmp_dir: tmp} do
    large = sized(33 * 1024)
    write(dir, "desk.json", large)

    assert {:error, message} =
             HalC2.EnvironmentThemes.publish(source(tmp, "desk.json", theme("New")))

    assert message =~ "larger than 32 KB"
    assert File.read!(Path.join(dir, "desk.json")) == large
    refute File.exists?(Path.join(tmp, "settings.json"))
  end

  test "a command does not publish while another one is at it", %{themes: dir, tmp_dir: tmp} do
    file = source(tmp, "desk.json", theme("Desk"))

    # What another process running the command holds from its first look to its last write.
    assert {:error, message} =
             HalC2.HomeLock.with_lock(Path.join(tmp, "themes.lock"), fn ->
               HalC2.EnvironmentThemes.publish(file)
             end)

    assert message =~ "Another command is publishing a theme"
    assert File.ls!(dir) == []
    refute File.exists?(Path.join(tmp, "settings.json"))

    assert {:ok, "desk"} = HalC2.EnvironmentThemes.publish(file)
  end

  test "an id never leaves the themes folder, and a link there is replaced, not followed",
       %{themes: dir, tmp_dir: tmp} do
    file = source(tmp, "new.json", theme("New"))
    assert {:error, message} = HalC2.EnvironmentThemes.publish(file, "../x")
    assert message =~ "cannot be a theme id"
    refute File.exists?(Path.join(tmp, "x.json"))

    write(tmp, "kept.json", "mine")
    File.ln_s!(Path.join(tmp, "kept.json"), Path.join(dir, "new.json"))
    assert {:ok, "new"} = HalC2.EnvironmentThemes.publish(file)
    assert File.read!(Path.join(tmp, "kept.json")) == "mine"
    assert File.lstat!(Path.join(dir, "new.json")).type == :regular
  end

  test "a device is refused without being read", %{tmp_dir: tmp} do
    assert {:error, message} = HalC2.EnvironmentThemes.publish("/dev/zero", "zero")
    assert message =~ "not a regular file"
    refute File.exists?(Path.join(tmp, "themes/zero.json"))
  end

  test "the argument of `theme set` is a file by its spelling, never by what is in the folder",
       %{themes: dir, tmp_dir: tmp} do
    write(dir, "desk.json", theme("Desk"))
    cwd = Path.join(tmp, "cwd")
    File.mkdir_p!(cwd)
    write(cwd, "desk", "not a theme")
    write(cwd, "other.json", theme("Other"))

    assert {:ok, [~s(Environment theme set to "desk".)]} =
             HalC2.ThemeCommand.run(["set", "desk"], cwd, tmp)

    assert {:ok, [_, ~s(Environment theme set to "other".)]} =
             HalC2.ThemeCommand.run(["set", "other.json"], cwd, tmp)

    assert {:error, message} = HalC2.ThemeCommand.run(["set", "./desk"], cwd, tmp)
    assert message =~ "not valid JSON"

    assert {:error, message} = HalC2.ThemeCommand.run(["set", "desk", "--id", "x"], cwd, tmp)
    assert message =~ "was taken as a theme id"
  end

  test "watchers get a new theme before the default that names it", %{themes: dir, tmp_dir: tmp} do
    watch_settings()

    # As the command leaves them when neither of the MC's timers has fired yet.
    write(dir, "desk.json", theme("Desk"))
    write(tmp, "settings.json", %{"defaultTheme" => "desk"})
    send(HalC2.Settings, :check)

    assert_receive first, 1_000
    assert {:hal_c2_themes, _, [%{"id" => "desk"}]} = first
    assert_receive {:hal_c2_settings, _, %{"defaultTheme" => "desk"}}, 1_000
  end

  test "a theme found by its own check still comes before the default that names it",
       %{themes: dir, tmp_dir: tmp} do
    watch_settings()

    # Settings takes up the new default first, and the themes are checked before it is done.
    :sys.suspend(HalC2.Settings)
    write(tmp, "settings.json", %{"defaultTheme" => "desk"})
    send(HalC2.Settings, :check)
    write(dir, "desk.json", theme("Desk"))
    check_themes()
    :sys.resume(HalC2.Settings)

    assert_receive first, 1_000
    assert {:hal_c2_themes, _, [%{"id" => "desk"}]} = first
    assert_receive {:hal_c2_settings, _, %{"defaultTheme" => "desk"}}, 1_000
  end

  test "an older set never follows a newer one", %{themes: dir, tmp_dir: tmp} do
    watch_settings()

    # The first set is announced but not yet passed on when the file changes again, and
    # the default's own reading of the folder finds the second.
    :sys.suspend(HalC2.Settings)
    write(tmp, "settings.json", %{"defaultTheme" => "desk"})
    send(HalC2.Settings, :check)
    write(dir, "desk.json", theme("First"))
    check_themes()
    write(dir, "desk.json", theme("The second"))
    :sys.resume(HalC2.Settings)
    :sys.get_state(HalC2.Settings)

    names = for {:hal_c2_themes, _, [%{"name" => name}]} <- received(), do: name
    assert names != []
    assert Enum.uniq(names) == ["The second"]
  end

  test "watchers get themes that were read too late for whoever asked", %{themes: dir} do
    watch_settings()
    :sys.suspend(HalC2.EnvironmentThemes)
    write(dir, "desk.json", theme("Desk"))
    assert HalC2.EnvironmentThemes.refresh(20) == :error
    :sys.resume(HalC2.EnvironmentThemes)

    assert_receive {:hal_c2_themes, _, [%{"id" => "desk"}]}, 1_000
  end

  defp watch_settings do
    Application.put_env(:hal_c2, :settings_check_ms, nil)
    on_exit(fn -> Application.delete_env(:hal_c2, :settings_check_ms) end)
    start_supervised!(HalC2.Settings)
    start_supervised!(HalC2.EnvironmentThemes)
    :ok = HalC2.Settings.watch(self())
  end

  # The themes' own timer firing, and done with when this returns.
  defp check_themes do
    send(HalC2.EnvironmentThemes, :check)
    HalC2.EnvironmentThemes.current()
  end

  defp received do
    receive do
      message -> [message | received()]
    after
      0 -> []
    end
  end
end
