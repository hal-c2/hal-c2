defmodule HalC2.ExileSpawnFailureTest do
  # hal-c2/hal-c2#1682: Exile's spawner handshake can fail after `start_link` returned
  # (`startup failed during accept`), when its process ends before it ever ran the
  # program. TMPDIR is process-wide, so the tests here run alone.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  # A TMPDIR whose socket paths are past a unix socket's 108 bytes makes the handshake
  # fail at its bind, every time, in the same place an accept fails under load.
  setup %{tmp_dir: dir} do
    long = Path.join(dir, String.duplicate("d", 120))
    File.mkdir_p!(long)
    tmpdir = System.get_env("TMPDIR")
    System.put_env("TMPDIR", long)

    on_exit(fn ->
      if tmpdir, do: System.put_env("TMPDIR", tmpdir), else: System.delete_env("TMPDIR")
    end)

    :ok
  end

  # Whichever comes first, the owner's call or the end of Exile's process, the start
  # fails with what the spawner said, and nothing is left for the owner to wait on.
  @tag :capture_log
  test "a program whose spawner handshake failed is a failed start" do
    test = self()

    spawn(fn ->
      Process.flag(:trap_exit, true)
      send(test, {:started, HalC2.Subprocess.start(["/bin/cat"], scope: false)})
    end)

    assert_receive {:started, {:error, {:spawn_failed, message}}}, 10_000
    assert message =~ "startup failed during bind"
  end

  # Codex's entry reads its version through Exile, in a task linked to the caller.
  @tag :capture_log
  test "a Codex whose version read could not start is listed, its version unknown",
       %{tmp_dir: dir} do
    codex = Path.join(dir, "codex-#{System.unique_integer([:positive])}")
    File.write!(codex, "#!/bin/sh\necho codex-cli 9.9.9\n")
    File.chmod!(codex, 0o755)
    command = Application.get_env(:hal_c2, :codex_command)
    Application.put_env(:hal_c2, :codex_command, [codex, "app-server"])
    on_exit(fn -> Application.put_env(:hal_c2, :codex_command, command) end)

    test = self()
    spawn(fn -> send(test, {:entry, HalC2.Codex.Provider.entry("codex")}) end)

    assert_receive {:entry, %{"installed" => true, "version" => "unknown"}}, 10_000
  end
end
