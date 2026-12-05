defmodule Mix.Tasks.HalC2.Bundle do
  @shortdoc "Packs the built release into an upgrade bundle"
  @moduledoc """
  Packs `_build/prod/rel/hal_c2` (build it first with `MIX_ENV=prod mix release`) into
  the bundle MCs install to move to its version (`HalC2.Upgrade`):

      mix hal_c2.bundle [OUT_DIR]

  Writes `hal-c2-mc-<version>-<platform>.tar.gz` and its `.sha256` to `OUT_DIR`
  (default `_build/prod`), the names release artifacts are published under. Beside it
  goes the single-file MC, `hal-c2-mc-<version>-<platform>` and its `.sha256`: the
  bundle behind a shell script (`rel/hal-c2-mc.sh`) that unpacks it into the MC's
  data directory and starts it, for machines without Elixir or Erlang.
  Prints the bundle's path.

  With `RELEASE_MINISIGN_KEY_FILE` set (a minisign secret key file), each
  artifact is also signed to its `.minisig` beside it — the standard
  prehashed minisign format MCs verify (`HalC2.Minisign`). A passwordless
  key signs natively; a password-protected one is signed with the
  `minisign` command, with `RELEASE_MINISIGN_PASSWORD` as its password.
  Without the key file, nothing is signed, as before.
  """

  use Mix.Task

  @stub_path Path.expand("../../../rel/hal-c2-mc.sh", __DIR__)
  @external_resource @stub_path
  @stub File.read!(@stub_path)

  @impl true
  def run(args) do
    Mix.shell().info(bundle(List.first(args)))
  end

  @doc "Builds the bundle from the prod release (or the release at `root`); returns its path."
  def bundle(out_dir \\ nil, root \\ "_build/prod/rel/hal_c2") do
    root = Path.expand(root)

    [erts, version] =
      root |> Path.join("releases/start_erl.data") |> File.read!() |> String.split()

    manifest = Path.join([root, "releases", version, "upgrade.json"])

    File.exists?(manifest) ||
      Mix.raise("#{manifest} is missing; build the release with MIX_ENV=prod mix release")

    platform = manifest |> File.read!() |> JSON.decode!() |> Map.fetch!("platform")
    out_dir = Path.expand(out_dir || "_build/prod")
    File.mkdir_p!(out_dir)
    path = Path.join(out_dir, HalC2.Upgrade.Source.file_name(version, platform))

    :ok = HalC2.Upgrade.Source.pack(root, path)
    write_sum(path)
    maybe_sign(path)

    single = String.replace_suffix(path, ".tar.gz", "")
    File.write!(single, [stub(root, version, erts), File.read!(path)])
    File.chmod!(single, 0o755)
    write_sum(single)
    maybe_sign(single)
    path
  end

  # Signs `path` to `path.minisig` when a release key is provided (see the
  # moduledoc); asking for a signature and not getting one is an error,
  # never a silent unsigned release.
  @doc false
  def maybe_sign(path, env \\ System.get_env()) do
    case env["RELEASE_MINISIGN_KEY_FILE"] do
      nil -> :ok
      "" -> :ok
      key_file -> sign(path, key_file, env["RELEASE_MINISIGN_PASSWORD"])
    end
  end

  defp sign(path, key_file, password) do
    text =
      case File.read(key_file) do
        {:ok, text} -> text
        {:error, reason} -> Mix.raise("Could not read #{key_file}: #{:file.format_error(reason)}")
      end

    case HalC2.Minisign.parse_secret_key(text) do
      {:ok, key} ->
        comment = "timestamp:#{System.os_time(:second)}\tfile:#{Path.basename(path)}"
        File.write!(path <> ".minisig", HalC2.Minisign.sign_file(path, key, comment))
        :ok

      {:error, :password_protected} ->
        sign_with_minisign(path, key_file, password)

      {:error, reason} ->
        Mix.raise("#{key_file}: #{reason}")
    end
  end

  # A password-protected key's scrypt is libsodium's, so the `minisign`
  # command signs with it. The password travels in the environment and on
  # its stdin, never in an argument list.
  defp sign_with_minisign(path, key_file, password) do
    minisign =
      System.find_executable("minisign") ||
        Mix.raise(
          "RELEASE_MINISIGN_KEY_FILE names a password-protected key, which this " <>
            "task cannot unlock itself, and no `minisign` command is on PATH to sign with"
        )

    password =
      password ||
        Mix.raise(
          "RELEASE_MINISIGN_KEY_FILE names a password-protected key: " <>
            "set RELEASE_MINISIGN_PASSWORD to sign with it"
        )

    command =
      ~s(printf '%s\n' "$RELEASE_MINISIGN_PASSWORD" | exec "$1" -S -H -s "$2" -m "$3" -x "$4")

    case System.cmd(
           "sh",
           ["-c", command, "hal-c2-bundle", minisign, key_file, path, path <> ".minisig"],
           env: [{"RELEASE_MINISIGN_PASSWORD", password}],
           stderr_to_stdout: true
         ) do
      {_, 0} -> :ok
      {output, status} -> Mix.raise("`minisign` failed (#{status}) signing #{path}: #{output}")
    end
  end

  # The script the single-file MC starts with; the bundle follows its last line.
  defp stub(root, version, erts) do
    data_dir = File.read!(Path.join([root, "bin", "hal-c2-data-dir"]))

    script =
      @stub
      |> String.replace("@VERSION@", version)
      |> String.replace("@ERTS@", erts)
      |> String.replace("@DATA_DIR@\n", data_dir)

    lines = length(String.split(script, "\n")) - 1
    String.replace(script, "@PAYLOAD_LINE@", Integer.to_string(lines + 1))
  end

  defp write_sum(path) do
    sum = :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)
    File.write!(path <> ".sha256", "#{sum}  #{Path.basename(path)}\n")
  end
end
