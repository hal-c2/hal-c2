defmodule HalC2.Test.FakeMicroVM do
  @moduledoc """
  A microVM image whose launcher boots no guest, for launches on a machine without KVM.
  It treats its run folder as a launcher does: a `:locking` one holds a lock on it and
  removes the request, naming the folder nowhere the MC could see; an `:earlier` one is a
  release's from before launchers locked, known only by its arguments. Either says `ready`,
  then runs until its stdin gives a line or closes, and takes its folder with it. A killed
  one takes nothing.
  """

  @doc "Puts this version's guest program in `image`, which `MicroVM.check/0` asks for."
  def put_guest(image) do
    File.cp!(
      Path.join([:code.priv_dir(:hal_c2), "agent-microvm", "guest_agent.py"]),
      Path.join(image, "guest_agent.py")
    )
  end

  @doc "Makes the image in `dir`; returns the `:agent_microvm` settings that use it."
  def image(dir, kind) do
    image = Path.join(dir, "image-#{kind}")
    File.mkdir_p!(image)
    script = Path.join(image, "launch.py")

    File.write!(script, """
    import fcntl, os, sys
    request = sys.argv[1]
    folder = os.path.dirname(request)
    lock = os.open(folder, os.O_RDONLY | os.O_DIRECTORY)
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    os.set_inheritable(lock, True)
    os.unlink(request)
    run = 'echo ready; read -r _; rm -rf "$FOLDER"'
    os.execve("/bin/sh", ["sh", "-c", run], {**os.environ, "FOLDER": folder})
    """)

    launcher =
      case kind do
        :locking -> "exec python3 #{HalC2.Test.Shell.sh(script)} \"$1\""
        :earlier -> "echo ready; read -r _; rm -rf \"${1%/*}\""
      end

    for name <- ~w(cloud-hypervisor vmlinux virtiofsd hal-c2-agent-microvm initramfs.cpio.gz) do
      path = Path.join(image, name)
      File.write!(path, "#!/bin/sh\n#{launcher}\n")
      File.chmod!(path, 0o755)
    end

    put_guest(image)

    # Any file that opens will do for the device.
    [image_dir: image, kvm: Path.join(image, "vmlinux")]
  end

  @doc "Starts what `MicroVM.wrap/3` answered, from the calling process; returns once it runs."
  def start([launcher, request]) do
    port =
      Port.open({:spawn_executable, launcher}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: [request]
      ])

    receive do
      {^port, {:data, "ready\n"}} -> port
      {^port, other} -> raise "the launcher did not start: #{inspect(other)}"
    after
      10_000 -> raise "the launcher did not start"
    end
  end

  @doc "Has a launcher `:end` by itself, or `:kill`s it, and waits until it is gone."
  def stop(port, how) do
    {:os_pid, pid} = Port.info(port, :os_pid)

    case how do
      :end -> Port.command(port, "\n")
      :kill -> {_, 0} = System.cmd("kill", ["-9", "#{pid}"])
    end

    receive do
      {^port, {:exit_status, _}} -> :ok
    after
      10_000 -> raise "the launcher #{pid} did not end"
    end
  end

  @doc "Makes everything in the root of the run folders look untouched for an hour."
  def age(root) do
    past = System.os_time(:second) - 3600
    # Not through a link, whose target is another's.
    for name <- File.ls!(root),
        path = Path.join(root, name),
        File.lstat!(path).type != :symlink,
        do: File.touch!(path, past)

    :ok
  end
end
