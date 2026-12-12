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
      dir = create!()
      System.put_env("TMPDIR", dir)
      System.at_exit(fn _ -> File.rm_rf(dir) end)
    end

    :ok
  end

  # A directory this run made itself: one already there, or a link to one, is never
  # taken over. Under the user's runtime directory when it leaves room, else /tmp.
  # Only this user's, as a run's scratch can hold copies of real data.
  defp create! do
    name = "hal-c2-test-#{System.pid()}-#{System.unique_integer([:positive])}"
    runtime = System.get_env("XDG_RUNTIME_DIR", "")
    in_runtime = Path.join(runtime, name)

    dir =
      if runtime != "" and File.dir?(runtime) and byte_size(in_runtime) <= @max_bytes,
        do: in_runtime,
        else: Path.join("/tmp", name)

    case File.mkdir(dir) do
      :ok ->
        File.chmod!(dir, 0o700)
        dir

      {:error, :eexist} ->
        create!()

      {:error, reason} ->
        raise File.Error, reason: reason, action: "make directory", path: dir
    end
  end
end
