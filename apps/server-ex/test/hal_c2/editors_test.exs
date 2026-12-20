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
    Application.put_env(:hal_c2, :editor_scan_cache_ms, 0)
    local = System.get_env("LOCALAPPDATA")
    path = System.get_env("PATH")
    System.put_env("LOCALAPPDATA", "")
    System.put_env("PATH", Path.join(dir, "empty"))

    on_exit(fn ->
      Application.delete_env(:hal_c2, :editor_scan_cache_ms)
      if local, do: System.put_env("LOCALAPPDATA", local), else: System.delete_env("LOCALAPPDATA")
      System.put_env("PATH", path)
    end)

    refute "zed" in HalC2.Editors.available()
  end
end
