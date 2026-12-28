defmodule HalC2.EditorsTest do
  # Changes the :os_type app env and PATH, which every launch reads.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  # A fake `open` on PATH that reports its arguments to this test over TCP.
  setup %{tmp_dir: dir} do
    {:ok, socket} =
      :gen_tcp.listen(0, [:binary, packet: :line, active: false, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(socket)
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    script = Path.join(bin, "open")

    File.write!(script, """
    #!/usr/bin/env bash
    exec 3<>/dev/tcp/127.0.0.1/#{port}
    printf '%s\\x1f' "$@" >&3
    printf '\\n' >&3
    """)

    File.chmod!(script, 0o755)
    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    Application.put_env(:hal_c2, :os_type, {:unix, :darwin})

    on_exit(fn ->
      System.put_env("PATH", path)
      Application.delete_env(:hal_c2, :os_type)
    end)

    %{launches: socket}
  end

  defp file_manager(target, socket) do
    assert {:ok, nil} = HalC2.Editors.open(%{"cwd" => target, "editor" => "file-manager"})
    {:ok, conn} = :gen_tcp.accept(socket, 5_000)
    {:ok, line} = :gen_tcp.recv(conn, 0, 5_000)
    :gen_tcp.close(conn)
    line |> String.trim_trailing("\n") |> String.split("\x1f", trim: true)
  end

  test "a link to a folder is revealed, not followed", %{tmp_dir: dir, launches: socket} do
    real = Path.join(dir, "Tool.app")
    File.mkdir_p!(real)
    link = Path.join(dir, "docs")
    File.ln_s!(real, link)

    assert file_manager(link <> "/", socket) == ["-R", link]
  end

  test "a path through `..` is checked where it leads", %{tmp_dir: dir, launches: socket} do
    File.mkdir_p!(Path.join(dir, "Tool.app"))
    File.mkdir_p!(Path.join(dir, "project"))

    assert file_manager(Path.join(dir, "project/../Tool.app"), socket) ==
             ["-R", Path.join(dir, "Tool.app")]
  end

  test "a target that looks like a flag reaches the editor as an absolute path",
       %{tmp_dir: dir, launches: socket} do
    # A fake `code` on PATH (beside the fake `open`) reporting its arguments.
    {:ok, port} = :inet.port(socket)
    script = Path.join([dir, "bin", "code"])

    File.write!(script, """
    #!/usr/bin/env bash
    exec 3<>/dev/tcp/127.0.0.1/#{port}
    printf '%s\\x1f' "$@" >&3
    printf '\\n' >&3
    """)

    File.chmod!(script, 0o755)

    assert {:ok, nil} =
             HalC2.Editors.open(%{"cwd" => "--inspect=9229", "editor" => "vscode"})

    {:ok, conn} = :gen_tcp.accept(socket, 5_000)
    {:ok, line} = :gen_tcp.recv(conn, 0, 5_000)
    :gen_tcp.close(conn)
    args = line |> String.trim_trailing("\n") |> String.split("\x1f", trim: true)

    assert [target] = args
    assert Path.type(target) == :absolute
    assert String.ends_with?(target, "--inspect=9229")
  end

  test "an off-PATH editor the MC's user cannot run is not found", %{tmp_dir: dir} do
    home = System.get_env("HOME")
    System.put_env("HOME", dir)
    Application.put_env(:hal_c2, :os_type, {:unix, :linux})
    on_exit(fn -> System.put_env("HOME", home) end)

    cursor = Path.join(dir, ".local/bin/cursor")
    File.mkdir_p!(Path.dirname(cursor))
    File.write!(cursor, "#!/bin/sh\n")
    # An execute bit for others, not for the owner who runs the MC.
    File.chmod!(cursor, 0o641)

    {uid, 0} = System.cmd("id", ["-u"])

    if String.trim(uid) != "0" do
      assert {:error, %{"_tag" => "ExternalLauncherCommandNotFoundError"}} =
               HalC2.Editors.open(%{"cwd" => dir, "editor" => "cursor"})

      File.chmod!(cursor, 0o741)
      refute match?({:error, _}, HalC2.Editors.open(%{"cwd" => dir, "editor" => "cursor"}))
    end
  end

  # Agentic review on #3202: bundle names were sorted as text, so 2026.1.9 came before
  # 2026.1.10.
  test "the newest of several versioned app bundles is the one launched",
       %{tmp_dir: dir, launches: socket} do
    {:ok, port} = :inet.port(socket)
    apps = Path.join(dir, "Applications")

    for version <- ~w(2026.1.9 2026.1.10 2025.3.2) do
      macos = Path.join([apps, "IntelliJ IDEA #{version}.app", "Contents/MacOS"])
      File.mkdir_p!(macos)
      script = Path.join(macos, "idea")

      File.write!(script, """
      #!/usr/bin/env bash
      exec 3<>/dev/tcp/127.0.0.1/#{port}
      printf '%s\\x1f' "$0" >&3
      printf '\\n' >&3
      """)

      File.chmod!(script, 0o755)
    end

    Application.put_env(:hal_c2, :editor_app_dirs, [apps])
    on_exit(fn -> Application.delete_env(:hal_c2, :editor_app_dirs) end)

    assert {:ok, nil} = HalC2.Editors.open(%{"cwd" => dir, "editor" => "idea"})
    {:ok, conn} = :gen_tcp.accept(socket, 5_000)
    {:ok, line} = :gen_tcp.recv(conn, 0, 5_000)
    :gen_tcp.close(conn)

    assert [launched] = line |> String.trim_trailing("\n") |> String.split("\x1f", trim: true)
    assert launched =~ "IntelliJ IDEA 2026.1.10.app"
  end

  # Agentic review on #3202: an empty LOCALAPPDATA came back from the stable Zed lookup as
  # the command "", which listed Zed as installed.
  test "an empty LOCALAPPDATA does not make Zed look installed on Windows",
       %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :os_type, {:win32, :nt})
    local = System.get_env("LOCALAPPDATA")
    path = System.get_env("PATH")
    System.put_env("LOCALAPPDATA", "")
    System.put_env("PATH", Path.join(dir, "empty"))

    on_exit(fn ->
      if local, do: System.put_env("LOCALAPPDATA", local), else: System.delete_env("LOCALAPPDATA")
      System.put_env("PATH", path)
    end)

    refute "zed" in HalC2.Editors.available()
  end

  describe "on a Linux desktop, with only this test's programs on the PATH" do
    setup %{tmp_dir: dir} do
      before =
        Map.new(
          ~w(PATH HOME DISPLAY WAYLAND_DISPLAY XAUTHORITY VSCODE_IPC_HOOK_CLI
             DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR),
          &{&1, System.get_env(&1)}
        )

      apps = [:editor_system_dirs, :editor_systemctl, :editor_gdbus, :editor_lookup_ms]
      kept = Enum.map(apps, &{&1, Application.fetch_env(:hal_c2, &1)})
      tools = Path.join(dir, "tools")
      File.mkdir_p!(tools)

      for tool <- ~w(env bash setsid perl id sleep), path = System.find_executable(tool) do
        File.ln_s!(path, Path.join(tools, tool))
      end

      System.put_env("PATH", Path.join(dir, "bin") <> ":" <> tools)
      System.put_env("HOME", Path.join(dir, "home"))
      System.put_env("DISPLAY", ":0")
      System.delete_env("WAYLAND_DISPLAY")
      System.delete_env("XAUTHORITY")
      System.delete_env("VSCODE_IPC_HOOK_CLI")
      # No fake reaches this machine's own session bus.
      System.delete_env("DBUS_SESSION_BUS_ADDRESS")
      System.delete_env("XDG_RUNTIME_DIR")
      Application.put_env(:hal_c2, :os_type, {:unix, :linux})
      Application.put_env(:hal_c2, :editor_system_dirs, [])

      on_exit(fn ->
        for {name, value} <- before do
          if value, do: System.put_env(name, value), else: System.delete_env(name)
        end

        for {key, value} <- kept do
          case value do
            {:ok, value} -> Application.put_env(:hal_c2, key, value)
            :error -> Application.delete_env(:hal_c2, key)
          end
        end
      end)

      :ok
    end

    # Upstream #14044.
    test "a file is shown selected by the desktop's file manager",
         %{tmp_dir: dir, launches: socket} do
      file_manager_host(dir, socket)
      fake(dir, "bin/gdbus", socket, "gdbus", "$#")
      file = Path.join(dir, "a 'quoted' \"clip\" #100% ? é\\name.mp4")
      File.write!(file, "")

      for input <- [%{"reveal" => true}, %{}] do
        assert ["gdbus", "10", "call", "--session" | call] = show(file, input, socket)

        # The tenth is the empty startup id.
        assert [
                 "--dest",
                 "org.freedesktop.FileManager1",
                 "--object-path",
                 "/org/freedesktop/FileManager1",
                 "--method",
                 "org.freedesktop.FileManager1.ShowItems",
                 items
               ] = call

        assert [_, uri] = Regex.run(~r/\A\["([^"\\]+)"\]\z/, items)
        assert URI.decode(uri) == "file://" <> file
        assert uri =~ ~r{/a%20%27quoted%27%20%22clip%22%20%23100%25%20%3F%20%C3%A9%5Cname.mp4\z}
      end

      # A folder that is only opened is opened, not selected in the one above it.
      assert show(dir, %{}, socket) == ["xdg-open", dir]
      # The file manager took both files: nothing opened their folder as well.
      assert :gen_tcp.accept(socket, 0) == {:error, :timeout}
    end

    test "the file manager probe takes the session bus the MC lacks from systemd",
         %{tmp_dir: dir, launches: socket} do
      file_manager_host(dir, socket)

      fake(
        dir,
        "bin/gdbus",
        socket,
        "gdbus",
        ~s|"$DBUS_SESSION_BUS_ADDRESS" "$XDG_RUNTIME_DIR" "$HAL_C2_TEST_OTHER"|
      )

      systemd(
        dir,
        ~s|printf '%s\\n' DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/7/bus| <>
          ~s| XDG_RUNTIME_DIR=/run/user/7 HAL_C2_TEST_OTHER=leaked|
      )

      file = Path.join(dir, "app.ts")
      File.write!(file, "")

      # An MC started as a service, before the login: the bus comes from systemd, and
      # nothing else systemd keeps does.
      assert ["gdbus", "unix:path=/run/user/7/bus", "/run/user/7", "", "call" | _] =
               show(file, %{"reveal" => true}, socket)

      # What the MC has of its own stays its own.
      System.put_env("XDG_RUNTIME_DIR", "/mc/own")

      assert ["gdbus", "unix:path=/run/user/7/bus", "/mc/own", "", "call" | _] =
               show(file, %{"reveal" => true}, socket)

      # A systemd that cannot say leaves the probe with no bus rather than this machine's:
      # gdbus then reaches none, which is the fallback below.
      System.delete_env("XDG_RUNTIME_DIR")
      systemd(dir, "exit 1")
      assert ["gdbus", "", "", "", "call" | _] = show(file, %{"reveal" => true}, socket)
    end

    test "a file manager that cannot select a file opens its folder",
         %{tmp_dir: dir, launches: socket} do
      file_manager_host(dir, socket)
      file = Path.join(dir, "app.ts")
      File.write!(file, "")

      for body <- ["exit 1", "exec sleep 30"] do
        gdbus = Path.join(dir, "bin/gdbus")
        File.write!(gdbus, "#!/usr/bin/env bash\n" <> body <> "\n")
        File.chmod!(gdbus, 0o755)
        Application.put_env(:hal_c2, :editor_lookup_ms, 500)
        assert show(file, %{"reveal" => true}, socket) == ["xdg-open", dir]
      end

      File.rm!(Path.join(dir, "bin/gdbus"))
      assert show(file, %{"reveal" => true}, socket) == ["xdg-open", dir]
    end

    test "only a whole folder asks a VS Code build for a new window",
         %{tmp_dir: dir, launches: socket} do
      file = Path.join(dir, "app.ts")
      File.write!(file, "")

      for {editor, command} <- [
            {"vscode", "code"},
            {"vscode-insiders", "code-insiders"},
            {"vscodium", "codium"}
          ] do
        fake(dir, "bin/#{command}", socket)
        assert launch(editor, dir, socket) == [command, "--new-window", dir]
        assert launch(editor, file, socket) == [command, file]
        assert launch(editor, file <> ":3", socket) == [command, "--goto", file <> ":3"]
      end

      fake(dir, "bin/cursor", socket)
      assert launch("cursor", dir, socket) == ["cursor", "--classic", dir]
    end

    test "a colon and digits are a line unless a folder has that very name",
         %{tmp_dir: dir, launches: socket} do
      fake(dir, "bin/code", socket)
      fake(dir, "bin/idea", socket)
      file = Path.join(dir, "app.ts")
      File.write!(file, "")
      File.write!(file <> ":12", "")

      # Both `app.ts` and a file `app.ts:12` exist: clients send `path:line`, so line 12.
      assert launch("vscode", file <> ":12", socket) == ["code", "--goto", file <> ":12"]

      folder = Path.join(dir, "build:2026")
      File.mkdir_p!(folder)
      assert launch("vscode", folder, socket) == ["code", "--new-window", folder]
      assert launch("idea", folder, socket) == ["idea", folder]
    end

    test "the default editor gets an existing folder under its whole name",
         %{tmp_dir: dir, launches: socket} do
      Application.put_env(:hal_c2, :os_type, {:unix, :darwin})
      fake(dir, "bin/open", socket)
      folder = Path.join(dir, "build:2026")
      File.mkdir_p!(folder)

      assert launch("default", folder, socket) == ["open", "-t", folder]

      file = Path.join(dir, "app.ts")
      assert launch("default", file <> ":12", socket) == ["open", "-t", file]
    end

    test "zeditor comes before zed wherever each is installed",
         %{tmp_dir: dir, launches: socket} do
      fake(dir, "bin/zed", socket)
      fake(dir, "home/.local/bin/zeditor", socket)

      assert launch("zed", dir, socket) == ["zeditor", dir]
    end

    test "the OpenZFS zed is skipped for a later one, and a link to the editor is not it",
         %{tmp_dir: dir, launches: socket} do
      fake(dir, "usr/bin/zed", socket, "daemon")
      File.write!(Path.join(dir, "usr/bin/zpool"), "")
      fake(dir, "usr/sbin/zed", socket, "daemon")

      System.put_env(
        "PATH",
        Enum.join(
          [Path.join(dir, "usr/sbin"), Path.join(dir, "usr/bin"), System.get_env("PATH")],
          ":"
        )
      )

      assert {:error, %{"_tag" => "ExternalLauncherCommandNotFoundError"}} =
               HalC2.Editors.open(%{"cwd" => dir, "editor" => "zed"})

      # The editor's own CLI, linked into `~/.local/bin` as its installer does.
      fake(dir, "home/.local/zed.app/bin/zed", socket, "editor")
      local = Path.join(dir, "home/.local/bin")
      File.mkdir_p!(local)
      File.ln_s!("../zed.app/bin/zed", Path.join(local, "zed"))

      assert launch("zed", dir, socket) == ["editor", dir]

      # A link from elsewhere to the daemon is still the daemon.
      File.rm!(Path.join(local, "zed"))
      File.ln_s!(Path.join(dir, "usr/bin/zed"), Path.join(local, "zed"))
      refute "zed" in HalC2.Editors.available()
    end

    test "a launch takes the display variables the MC lacks from systemd, and no others",
         %{tmp_dir: dir, launches: socket} do
      fake(dir, "bin/code", socket, "code", ~s|"$DISPLAY" "$XAUTHORITY" "$HAL_C2_TEST_OTHER"|)

      systemd(
        dir,
        ~s|printf '%s\\n' DISPLAY=:7 XAUTHORITY=/run/session HAL_C2_TEST_OTHER=leaked|
      )

      # The MC's own display: systemd is not asked.
      assert launch("vscode", dir, socket) == ["code", ":0", "", "", "--new-window", dir]

      System.delete_env("DISPLAY")
      System.put_env("XAUTHORITY", "/mc/own")
      assert launch("vscode", dir, socket) == ["code", ":7", "/mc/own", "", "--new-window", dir]
    end

    test "a file manager opened after the login is on the session's bus",
         %{tmp_dir: dir, launches: socket} do
      file_manager_host(dir, socket)
      fake(dir, "bin/xdg-open", socket, "xdg-open", ~s|"$DISPLAY" "$DBUS_SESSION_BUS_ADDRESS"|)
      System.delete_env("DISPLAY")

      # The login keeps no display yet, only the bus every session has.
      systemd(dir, "echo DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/7/bus")
      refute "file-manager" in HalC2.Editors.available()

      systemd(
        dir,
        ~s|printf '%s\\n' DISPLAY=:7 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/7/bus|
      )

      assert "file-manager" in HalC2.Editors.available()
      assert show(dir, %{}, socket) == ["xdg-open", ":7", "unix:path=/run/user/7/bus", dir]
    end

    test "with nobody logged in to a desktop the editor is refused, not started",
         %{tmp_dir: dir, launches: socket} do
      fake(dir, "bin/code", socket)
      System.delete_env("DISPLAY")
      systemd(dir, "echo HOME=/home/sam")

      assert {:error,
              %{
                "_tag" => "ExternalLauncherEditorSpawnError",
                "editor" => "vscode",
                "target" => ^dir,
                "message" => message
              }} = HalC2.Editors.open(%{"cwd" => dir, "editor" => "vscode"})

      assert message =~ "nobody is logged in"
    end

    test "an MC started in VS Code's remote terminal still opens the window that terminal is in",
         %{tmp_dir: dir, launches: socket} do
      fake(dir, "bin/code", socket)
      System.delete_env("DISPLAY")
      systemd(dir, "echo HOME=/home/sam")
      System.put_env("VSCODE_IPC_HOOK_CLI", "/run/user/1000/vscode-ipc.sock")

      assert launch("vscode", dir, socket) == ["code", "--new-window", dir]
    end

    test "a systemd that does not answer in time leaves the launch as it was",
         %{tmp_dir: dir, launches: socket} do
      fake(dir, "bin/code", socket)
      System.delete_env("DISPLAY")
      systemd(dir, "exec sleep 30")
      Application.put_env(:hal_c2, :editor_lookup_ms, 100)

      assert launch("vscode", dir, socket) == ["code", "--new-window", dir]
    end
  end

  # A program at `path` under the test's folder that reports `name`, `extra` and its
  # arguments.
  defp fake(dir, path, socket, name \\ nil, extra \\ "") do
    {:ok, port} = :inet.port(socket)
    script = Path.join(dir, path)
    File.mkdir_p!(Path.dirname(script))

    File.write!(script, """
    #!/usr/bin/env bash
    exec 3<>/dev/tcp/127.0.0.1/#{port}
    printf '%s\\x1f' #{name || Path.basename(path)} #{extra} "$@" >&3
    printf '\\n' >&3
    """)

    File.chmod!(script, 0o755)
  end

  defp systemd(dir, body) do
    script = Path.join(dir, "bin/fake-systemctl")
    File.write!(script, "#!/usr/bin/env bash\n" <> body <> "\n")
    File.chmod!(script, 0o755)
    Application.put_env(:hal_c2, :editor_systemctl, "fake-systemctl")
  end

  # A desktop with something that opens folders, and `gdbus` asked for.
  defp file_manager_host(dir, socket) do
    fake(dir, "bin/xdg-open", socket)
    xdg_mime = Path.join(dir, "bin/xdg-mime")
    File.write!(xdg_mime, "#!/usr/bin/env bash\necho org.gnome.Nautilus.desktop\n")
    File.chmod!(xdg_mime, 0o755)
    Application.put_env(:hal_c2, :editor_gdbus, "gdbus")
  end

  defp show(target, input, socket), do: launch("file-manager", target, socket, input)

  defp launch(editor, target, socket, input \\ %{}) do
    input = Map.merge(input, %{"cwd" => target, "editor" => editor})
    assert {:ok, nil} = HalC2.Editors.open(input)
    {:ok, conn} = :gen_tcp.accept(socket, 5_000)
    {:ok, line} = :gen_tcp.recv(conn, 0, 5_000)
    :gen_tcp.close(conn)
    line |> String.trim_trailing("\n") |> String.trim_trailing("\x1f") |> String.split("\x1f")
  end
end
