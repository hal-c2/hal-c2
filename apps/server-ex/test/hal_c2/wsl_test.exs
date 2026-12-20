defmodule HalC2.WslTest do
  use ExUnit.Case, async: false

  alias HalC2.Wsl

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    path = System.get_env("PATH")
    Application.put_env(:hal_c2, :wsl, true)
    System.put_env("PATH", dir <> ":" <> path)

    on_exit(fn ->
      Application.delete_env(:hal_c2, :wsl)
      System.put_env("PATH", path)
    end)
  end

  defp fake(dir, name, body) do
    File.write!(Path.join(dir, name), "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(Path.join(dir, name), 0o755)
  end

  test "the windows ports are the listening TCP ones", %{tmp_dir: dir} do
    fake(dir, "netstat.exe", """
    printf '  Proto  Local Address  Foreign Address  State\\r\\n'
    printf '  TCP    0.0.0.0:135   0.0.0.0:0   LISTENING\\r\\n'
    printf '  TCP    [::]:3790   [::]:0   LISTENING\\r\\n'
    printf '  TCP    10.0.0.2:51000   1.2.3.4:443   ESTABLISHED\\r\\n'
    """)

    assert Enum.sort(Wsl.windows_ports()) == [135, 3790]
  end

  test "a default port Windows holds gives way to a free one above it", %{tmp_dir: dir} do
    fake(dir, "netstat.exe", "printf '  TCP    0.0.0.0:3790   0.0.0.0:0   LISTENING\\r\\n'")
    port = Wsl.serve_port(3790)
    assert port > 3790
    refute port == 3790
  end

  test "a default port Windows does not hold, or no answer from Windows, is kept", %{tmp_dir: dir} do
    fake(dir, "netstat.exe", "printf '  TCP    0.0.0.0:135   0.0.0.0:0   LISTENING\\r\\n'")
    assert Wsl.serve_port(3790) == 3790
    File.rm!(Path.join(dir, "netstat.exe"))
    assert Wsl.serve_port(3790) == 3790
  end

  test "outside WSL the port is the default and nothing is asked of Windows", %{tmp_dir: dir} do
    fake(dir, "netstat.exe", "printf '  TCP    0.0.0.0:3790   0.0.0.0:0   LISTENING\\r\\n'")
    Application.put_env(:hal_c2, :wsl, false)
    assert Wsl.serve_port(3790) == 3790
    assert Wsl.label() == nil
  end

  test "the label names the Windows host and the distro", %{tmp_dir: dir} do
    fake(dir, "cmd.exe", "printf 'WINBOX\\r\\n'")
    System.put_env("WSL_DISTRO_NAME", "Debian")
    on_exit(fn -> System.delete_env("WSL_DISTRO_NAME") end)
    assert Wsl.label() == "WINBOX (WSL: Debian)"
    System.delete_env("WSL_DISTRO_NAME")
    assert Wsl.label() == "WINBOX (WSL)"
  end

  test "a Windows host that does not answer leaves no label", %{tmp_dir: dir} do
    fake(dir, "cmd.exe", "exit 1")
    assert Wsl.label() == nil
  end
end
