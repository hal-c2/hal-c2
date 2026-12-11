defmodule HalC2.Test.TmpDir do
  @moduledoc """
  Exile binds a Unix socket at `Path.join(System.tmp_dir!(), <16 bytes>)`, and
  `sockaddr_un.sun_path` holds 104 bytes on macOS (108 on Linux): an inherited long
  `TMPDIR` fails every spawn (hal-c2/hal-c2#2091).
  """

  # Leaves the socket path, "/" and 16 bytes on top, at most 100 bytes.
  @max_bytes 83

  @doc "Points `TMPDIR` at a short directory for this run when the current one is too long."
  def ensure_short! do
    if byte_size(System.tmp_dir!()) > @max_bytes do
      runtime = System.get_env("XDG_RUNTIME_DIR", "")
      base = if runtime != "" and File.dir?(runtime), do: runtime, else: "/tmp"
      dir = Path.join(base, "hal-c2-test-#{System.pid()}")
      File.mkdir_p!(dir)
      # Only this user's: a run's scratch can hold copies of real data.
      File.chmod!(dir, 0o700)
      System.put_env("TMPDIR", dir)
      System.at_exit(fn _ -> File.rm_rf(dir) end)
    end

    :ok
  end
end
