defmodule HalC2.Test.ServiceWrapper do
  @moduledoc """
  The real `bin/hal-c2-service` around stand-ins: a `bin/hal_c2` that ends as `ends/2`
  said, and a `df` and a `sleep` in front of the PATH. `df` answers for each place from
  `free/3`; `sleep` waits for nothing, and runs what `on_sleep/2` gave it. `events/1` is
  what ran, in order: `"start"` and `"sleep 30"`.
  """
  import HalC2.Test.Shell

  def new(dir) do
    bin = Path.join(dir, "release/bin")
    tools = Path.join(dir, "tools")
    for made <- [bin, tools, Path.join(dir, "free")], do: File.mkdir_p!(made)
    overlays = Path.expand("rel/overlays/bin")

    for name <- ~w(hal-c2-service hal-c2-data-dir),
        do: File.cp!(Path.join(overlays, name), Path.join(bin, name))

    wrapper = %{dir: dir, bin: bin, tools: tools, log: Path.join(dir, "events.log")}
    on_sleep(wrapper, ":")
    ends(wrapper, "exit 0")

    # What `df -Pk <place>` prints, its free kilobytes from the file named for the place's
    # own path. A place no file names is one whose space cannot be read.
    script(Path.join(tools, "df"), """
    for place; do :; done
    for named in #{sh(Path.join(dir, "free"))}/*; do
      [ -f "$named" ] || continue
      { read -r at; read -r free; } < "$named"
      [ "$at" = "$place" ] || continue
      echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
      echo "/dev/a disk 100000000 1 $free 50% /mnt/a disk"
      exit 0
    done
    echo "df: $place: No such file or directory" >&2
    exit 1
    """)

    wrapper
  end

  @doc "`place`, a path, has `kib` free."
  def free(wrapper, place, kib) do
    name = Path.join([wrapper.dir, "free", "#{:erlang.phash2(place)}"])
    File.write!(name, "#{place}\n#{kib}\n")
    wrapper
  end

  @doc "The shell line that gives `place` `kib` free, for `on_sleep/2` and `ends/2`."
  def free_script(wrapper, place, kib) do
    name = Path.join([wrapper.dir, "free", "#{:erlang.phash2(place)}"])
    "printf '%s\\n%s\\n' #{sh(place)} #{sh("#{kib}")} > #{sh(name)}"
  end

  @doc "Runs `script` at each sleep, with `$count` how many there have been."
  def on_sleep(wrapper, script) do
    script(Path.join(wrapper.tools, "sleep"), """
    echo "sleep $*" >> #{sh(wrapper.log)}
    count="$(grep -c '^sleep' #{sh(wrapper.log)})"
    #{script}
    """)

    wrapper
  end

  @doc "Runs `script` as the MC, with `$count` how many starts there have been."
  def ends(wrapper, script) do
    script(Path.join(wrapper.bin, "hal_c2"), """
    echo start >> #{sh(wrapper.log)}
    count="$(grep -c '^start' #{sh(wrapper.log)})"
    #{script}
    """)

    wrapper
  end

  def path(wrapper), do: Path.join(wrapper.bin, "hal-c2-service")

  def env(wrapper) do
    [
      {"PATH", wrapper.tools <> ":" <> System.get_env("PATH")},
      {"HAL_C2_SERVICE", nil},
      {"HAL_C2_HOME", nil},
      {"HAL_C2_MC_HOME", nil}
    ]
  end

  @doc "Runs the wrapper until it ends: `{output, status}`."
  def run(wrapper, args),
    do: System.cmd("sh", [path(wrapper) | args], env: env(wrapper), stderr_to_stdout: true)

  def events(wrapper) do
    case File.read(wrapper.log) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  defp script(path, text) do
    File.write!(path, "#!/bin/sh\n" <> text)
    File.chmod!(path, 0o755)
  end
end
