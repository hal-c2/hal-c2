defmodule HalC2.Test.SingleFile do
  @moduledoc """
  The single-file MC (`rel/hal-c2-mc.sh`, packed by `mix hal_c2.bundle`) of a release that
  stands in for a built one: its `bin/hal-c2-service` only notes which version it would run,
  and with which arguments, in a log the test names.
  """
  import HalC2.Test.Shell

  alias HalC2.Test.Mc

  @data_dir Path.expand("../../rel/overlays/bin/hal-c2-data-dir", __DIR__)
  @launchers ~w(hal-c2-service hal_c2)

  @doc """
  Lays out at `root` a release of `version` on ERTS 17.0.5, as `mix release` does. Its
  wrapper logs to `log` the version bin/hal_c2 would run (`RELEASE_VSN`, else the one
  start_erl.data names) and its arguments. Its launchers say whose they are (`launchers/1`).
  """
  def release(root, version, log) do
    for dir <- ["bin", "lib/hal_c2-#{version}/ebin", "releases/#{version}", "erts-17.0.5/bin"],
        do: File.mkdir_p!(Path.join(root, dir))

    File.write!(Path.join(root, "releases/start_erl.data"), "17.0.5 #{version}\n")

    File.write!(
      Path.join([root, "releases", version, "upgrade.json"]),
      JSON.encode!(Mc.manifest(version))
    )

    File.cp!(@data_dir, Path.join(root, "bin/hal-c2-data-dir"))
    File.write!(Path.join(root, "bin/hal_c2"), "#!/bin/sh\n# launcher of #{sh(version)}\n")

    File.write!(Path.join(root, "bin/hal-c2-service"), """
    #!/bin/sh
    # launcher of #{sh(version)}
    here="$(cd "$(dirname "$0")" && pwd)"
    echo "${RELEASE_VSN:-$(cut -d' ' -f2 "$here/../releases/start_erl.data")} $*" >> #{sh(log)}
    """)

    for name <- @launchers, do: File.chmod!(Path.join([root, "bin", name]), 0o755)
    root
  end

  @doc "Packs the single file of `version` under `dir`, logging to `log`; its path."
  def build(dir, version, log) do
    root = release(Path.join(dir, "rel-#{version}"), version, log)
    bundle = Mix.Tasks.HalC2.Bundle.bundle(Path.join(dir, "out"), root)
    String.replace_suffix(bundle, ".tar.gz", "")
  end

  @doc """
  Runs the single file for the MC home `home`: `{output, exit status}`. With `stop_at: n`
  it is killed just before the `n`th file it would move, copy or remove, or runs to its end when it
  takes fewer.
  """
  def run(file, home, args, opts \\ []) do
    env =
      [{"HAL_C2_MC_HOME", home}] ++
        for(
          name <- ~w(HAL_C2_HOME T3_HOME T3CODE_HOME XDG_DATA_HOME RELEASE_ROOT RELEASE_VSN),
          do: {name, nil}
        )

    env = if opts[:stop_at], do: [stopping(home, opts[:stop_at]) | env], else: env
    System.cmd(file, args, env: env, stderr_to_stdout: true)
  end

  # A PATH whose mv, cp and rm count, and kill the script that called the `n`th instead
  # of doing it.
  defp stopping(home, n) do
    bin = home <> "-stopping"
    File.mkdir_p!(bin)
    count = Path.join(bin, "count")
    File.write!(count, "0")

    for tool <- ~w(mv cp rm) do
      path = Path.join(bin, tool)

      File.write!(path, """
      #!/bin/sh
      n=$(($(cat #{sh(count)}) + 1))
      echo "$n" > #{sh(count)}
      [ "$n" -ne #{sh(n)} ] || { kill -KILL "$PPID"; exit 1; }
      exec #{sh(System.find_executable(tool))} "$@"
      """)

      File.chmod!(path, 0o755)
    end

    {"PATH", bin <> ":" <> System.get_env("PATH")}
  end

  @doc "Where the single file unpacks itself for the MC home `home`."
  def root(home), do: Path.join([home, "data", "release"])

  @doc "What the wrapper was run as so far: a version and its arguments a line."
  def runs(log) do
    case File.read(log) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&String.trim/1)
      {:error, :enoent} -> []
    end
  end

  @doc "The version the next start in `home` runs."
  def next_start(home) do
    [_erts, version] =
      home |> root() |> Path.join("releases/start_erl.data") |> File.read!() |> String.split()

    version
  end

  @doc "The versions whose launchers `home`'s release has: one, unless they are mixed."
  def launchers(home) do
    for name <- @launchers, uniq: true do
      text = File.read!(Path.join([root(home), "bin", name]))
      [_, version] = Regex.run(~r/^# launcher of '(.*)'$/m, text)
      version
    end
  end
end
