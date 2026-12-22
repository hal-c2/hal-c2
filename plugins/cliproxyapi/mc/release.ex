defmodule HalC2Plugins.CliProxyApi.Release do
  @moduledoc """
  The CLIProxyAPI release the plugin runs when no `cli-proxy-api` is set or on PATH.
  `@version` is the one this version of the plugin was tested with, and runs unless
  the user chose a newer release on the page (`choose/2`): the choice is kept in the
  data folder's `release` file, so it survives restarts, and is dropped once the
  plugin is updated to a tested release at least as new. Each release is downloaded
  once into the data folder, `bin/<version>/cli-proxy-api`, and only after its
  archive's SHA-256 matches the release's `checksums.txt`. Nothing is downloaded
  unless the proxy needs it or the user asks for it.

  `config :hal_c2, :cliproxyapi, releases: url, path: dirs` points the download and
  the PATH lookup somewhere else, as the tests do: `url/v<version>/<file>`.
  """

  @version "8.1.35"
  @releases "https://github.com/router-for-me/CLIProxyAPI/releases/download"

  @doc "The release this version of the plugin was tested with."
  def version, do: @version

  @doc "The binary's name on this OS."
  def binary_name,
    do: if(match?({:win32, _}, :os.type()), do: "cli-proxy-api.exe", else: "cli-proxy-api")

  @doc "Where release `version`'s binary lives in the data folder `dir`."
  def installed(dir, version), do: Path.join([dir, "bin", version, binary_name()])

  @doc """
  The release the plugin runs from `dir`: the one the user chose when it is newer
  than the tested one, else the tested one.
  """
  def current(dir) do
    with {:ok, text} <- File.read(choice(dir)),
         chosen = String.trim(text),
         true <- newer?(chosen, @version) do
      chosen
    else
      _ -> @version
    end
  end

  @doc """
  Remembers `version` as the release to run from `dir`: the tested one forgets the
  choice. Releases other than the tested and the chosen one are removed.
  """
  def choose(dir, version) do
    if version == @version,
      do: File.rm(choice(dir)),
      else: File.write!(choice(dir), version <> "\n")

    keep = Enum.uniq([@version, version])

    case File.ls(Path.join(dir, "bin")) do
      {:ok, versions} ->
        for old <- versions, old not in keep, do: File.rm_rf(Path.join([dir, "bin", old]))

      {:error, _} ->
        :ok
    end

    :ok
  end

  defp choice(dir), do: Path.join(dir, "release")

  @doc """
  Whether `a` is a plain release version (`8.1.35`) newer than `b`. Only plain ones
  are offered, run or put in a path.
  """
  def newer?(a, b) do
    with true <- plain?(a) and plain?(b),
         :gt <- Version.compare(a, b) do
      true
    else
      _ -> false
    end
  end

  @doc """
  Whether `version` is a plain release version, such as `8.1.35`. No leading zeros:
  `Version.compare/2` raises on them.
  """
  def plain?(version),
    do:
      is_binary(version) and
        version =~ ~r/\A(0|[1-9]\d{0,3})\.(0|[1-9]\d{0,3})\.(0|[1-9]\d{0,5})\z/

  @doc """
  The binary to run for release `version`: `{:ok, path, source}` with `source`
  `"setting"`, `"path"` or `"download"`, `{:download, path}` when it has to be
  downloaded first, or `{:error, message}` when the one set cannot run.
  """
  def locate(setting, dir, version) do
    cond do
      setting not in [nil, ""] ->
        if executable?(setting),
          do: {:ok, setting, "setting"},
          else:
            {:error,
             "#{setting} (cli-proxy-api binary, in the plugin's settings) is not a file this machine can run."}

      found = on_path() ->
        {:ok, found, "path"}

      executable?(installed(dir, version)) ->
        {:ok, installed(dir, version), "download"}

      true ->
        {:download, installed(dir, version)}
    end
  end

  @doc "Whether release `version` is downloaded in `dir`, ready to run."
  def installed?(dir, version), do: executable?(installed(dir, version))

  @doc """
  Release `version`'s archive for this machine, such as
  `CLIProxyAPI_8.1.35_linux_amd64.tar.gz`, or `{:error, message}` on one the release
  has no build for.
  """
  def asset(version), do: asset(:os.type(), :erlang.system_info(:system_architecture), version)

  def asset(os, architecture, version) do
    arch = architecture |> to_string() |> String.split("-") |> hd()

    arch =
      cond do
        arch in ["x86_64", "amd64"] -> "amd64"
        arch in ["aarch64", "arm64"] -> "aarch64"
        true -> nil
      end

    case {os, arch} do
      {_, nil} ->
        {:error, "CLIProxyAPI has no release for #{architecture}."}

      {{:unix, :linux}, arch} ->
        {:ok, "CLIProxyAPI_#{version}_linux_#{arch}.tar.gz"}

      {{:unix, :darwin}, arch} ->
        {:ok, "CLIProxyAPI_#{version}_darwin_#{arch}.tar.gz"}

      {{:unix, :freebsd}, "amd64"} ->
        {:ok, "CLIProxyAPI_#{version}_freebsd_amd64.tar.gz"}

      {{:unix, :freebsd}, arch} ->
        {:ok, "CLIProxyAPI_#{version}_freebsd_#{arch}_no-plugin.tar.gz"}

      {{:win32, _}, arch} ->
        {:ok, "CLIProxyAPI_#{version}_windows_#{arch}.zip"}

      {os, _} ->
        {:error, "CLIProxyAPI has no release for #{inspect(os)}."}
    end
  end

  @doc """
  Downloads release `version`'s archive for this machine and its `checksums.txt`
  into `dir`, checks one against the other and puts the binary at
  `installed(dir, version)`: `{:ok, path}` or `{:error, message}`. Nothing is left
  behind when it fails, and a binary already there is replaced only by one that
  passed.
  """
  def download(dir, version) do
    if plain?(version),
      do: fetch_release(dir, version),
      else: {:error, "#{inspect(version)} is not a CLIProxyAPI release."}
  end

  defp fetch_release(dir, version) do
    downloads = Path.join(dir, "download")
    work = Path.join(downloads, version)
    File.rm_rf!(work)
    File.mkdir_p!(work)

    try do
      with {:ok, name} <- asset(version),
           {:ok, sums} <- fetch(url(version, "checksums.txt")),
           {:ok, expected} <- expected(sums, name),
           archive = Path.join(work, name),
           :ok <- fetch_to(url(version, name), archive),
           :ok <- check(archive, expected, name),
           {:ok, binary} <- extract(archive, work) do
        dest = installed(dir, version)
        File.mkdir_p!(Path.dirname(dest))
        File.chmod!(binary, 0o755)
        File.rename!(binary, dest)
        {:ok, dest}
      end
    after
      File.rm_rf(work)
      # Gone once no other download uses it.
      File.rmdir(downloads)
    end
  end

  defp expected(sums, name) do
    found =
      for line <- String.split(sums, "\n"),
          [hex, file] <- [String.split(String.trim(line), ~r/\s+\*?/, parts: 2)],
          file == name,
          do: String.downcase(hex)

    case found do
      [hex | _] -> {:ok, hex}
      [] -> {:error, "The release's checksums.txt does not list #{name}."}
    end
  end

  defp check(archive, expected, name) do
    actual =
      File.stream!(archive, 65_536)
      |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)

    if actual == expected,
      do: :ok,
      else:
        {:error,
         "#{name} does not match the release's checksum (expected #{expected}, got #{actual}); it was not installed."}
  end

  defp extract(archive, work) do
    out = Path.join(work, "out")
    File.mkdir_p!(out)
    file = to_charlist(binary_name())

    result =
      if String.ends_with?(archive, ".zip"),
        do: :zip.extract(to_charlist(archive), [{:file_list, [file]}, {:cwd, to_charlist(out)}]),
        else:
          :erl_tar.extract(to_charlist(archive), [
            :compressed,
            {:files, [file]},
            {:cwd, to_charlist(out)}
          ])

    binary = Path.join(out, binary_name())

    case result do
      ok when ok == :ok or elem(ok, 0) == :ok ->
        if File.regular?(binary),
          do: {:ok, binary},
          else: {:error, "#{Path.basename(archive)} has no #{binary_name()}."}

      {:error, reason} ->
        {:error, "#{Path.basename(archive)} could not be unpacked: #{inspect(reason)}."}
    end
  end

  defp fetch(url) do
    case :httpc.request(:get, {to_charlist(url), []}, http_options(), body_format: :binary) do
      {:ok, {{_, 200, _}, _, body}} -> {:ok, body}
      {:ok, {{_, status, _}, _, _}} -> {:error, "#{url} answered #{status}."}
      {:error, reason} -> {:error, "#{url} could not be reached: #{inspect(reason)}."}
    end
  end

  defp fetch_to(url, path) do
    case :httpc.request(:get, {to_charlist(url), []}, http_options(), stream: to_charlist(path)) do
      {:ok, :saved_to_file} -> :ok
      {:ok, {{_, status, _}, _, _}} -> {:error, "#{url} answered #{status}."}
      {:error, reason} -> {:error, "#{url} could not be reached: #{inspect(reason)}."}
    end
  end

  defp http_options,
    do: [timeout: 300_000, connect_timeout: 15_000, ssl: :httpc.ssl_verify_host_options(true)]

  defp url(version, file),
    do: String.trim_trailing(env(:releases, @releases), "/") <> "/v#{version}/" <> file

  defp on_path do
    env(:path, System.get_env("PATH", ""))
    |> String.split(if(match?({:win32, _}, :os.type()), do: ";", else: ":"), trim: true)
    |> Enum.map(&Path.join(&1, binary_name()))
    |> Enum.find(&executable?/1)
  end

  defp executable?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  defp env(key, default),
    do: Keyword.get(Application.get_env(:hal_c2, :cliproxyapi, []), key, default)
end
