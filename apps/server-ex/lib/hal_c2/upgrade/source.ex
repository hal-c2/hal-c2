defmodule HalC2.Upgrade.Source do
  @moduledoc """
  Where an MC gets the bundle for a version (`HalC2.Upgrade`), checked against its
  SHA-256 and, for a published version, its minisign release signature
  (`HalC2.Minisign`) before use:

    1. its own cache, `<home>/upgrades/<version>/`, where `mix hal_c2.upgrade` also
       leaves bundles it built;
    2. a cluster peer that already has it, over the peer's HTTP port with a
       one-time link the peer hands out over distribution, or, when that port is out
       of reach (an MC that listens on loopback behind Tailscale Serve), in small
       pieces over distribution (never in one message, which would stall it);
    3. the release artifact at `HAL_C2_UPGRADE_URL` (`{version}` and `{platform}` are
       filled in), with its `.sha256` and `.minisig` beside it;
    4. its cache or a peer again, for a bundle of any platform.

  A published version's bundle must carry a valid release signature however
  it arrived — from the URL, from a peer (peers forward the `.minisig` with
  the archive), or already in the cache that came from either — and the
  signature must name this version's and platform's bundle file in its
  trusted comment, so a genuinely signed older bundle cannot be served
  under a newer version's name. The one
  exception is a bundle this MC's operator put here (`put/3`,
  `receive_part/3`, `ensure_own/1`): whoever did that already holds the
  access token or Erlang distribution, which is code execution, so such a
  bundle is marked local-only (`<archive>.local`, holding its SHA-256): it
  installs here and is never handed to a peer as if it were signed.
  Versions built from a checkout carry a `-local.` suffix and need no
  signature at all, for the same reason. A `.minisig` that is present must
  always verify, local-only or not.

  Downloads are capped: a checksum or signature is at most 4 KiB, an
  archive at most 1 GiB, refused early on its Content-Length where there
  is one and counted as it streams, peer pulls included. A release location whose
  gateway says it is away for a moment is asked twice more.

  Bundles are per platform, since native libraries and ERTS are. HAL-C2's own code in
  one is not, and is all a version that changes nothing else is installed from, so
  another platform's bundle is better than none.
  """

  require Logger

  @part 256 * 1024
  @default_url "https://github.com/hal-c2/hal-c2/releases/download/v{version}/hal-c2-mc-{version}-{platform}.tar.gz"
  @link_ttl_ms :timer.minutes(10)
  @max_archive_bytes 1_073_741_824
  @max_small_bytes 4_096
  # What a gateway answers while the release location behind it is out of reach.
  @away [502, 503, 504]

  @doc """
  Whether `version` was built from a checkout (`<version>-local.…`, what
  `mix hal_c2.upgrade` and the reload tasks build), so no release
  signature exists for it and none is asked for.
  """
  def local_version?(version),
    do: is_binary(version) and String.contains?(version, "-local.")

  @doc "The file name of a version's bundle for a platform."
  def file_name(version, platform), do: "hal-c2-mc-#{version}-#{platform}.tar.gz"

  @doc """
  The unpacked bundle directory, of `platform` when there is one:
  `{:ok, dir}` or `{:error, ServerSelfUpdateError}`.
  """
  def fetch(version, platform) do
    found =
      with {:error, _} <- cached(version, platform),
           {:error, _} <- from_peers(version, platform),
           {:error, reason} <- from_url(version, platform),
           {:error, _} <- cached(version, :any),
           {:error, _} <- from_peers(version, :any),
           do: {:error, reason}

    case found do
      {:ok, platform} -> unpack(version, platform)
      {:error, reason} -> {:error, %{"_tag" => "ServerSelfUpdateError", "reason" => reason}}
    end
  end

  # Version and platform become path components under the cache, and arrive
  # over distribution: only the shapes this MC itself generates may reach
  # the disk (an exact SemVer, an `os-arch` platform).
  defp check_bundle_name!(version, platform) do
    unless is_binary(version) and match?({:ok, _}, Version.parse(version)) and
             is_binary(platform) and Regex.match?(~r/^[a-z0-9]+(-[a-z0-9]+)+$/, platform) do
      raise ArgumentError, "invalid bundle version or platform: #{inspect({version, platform})}"
    end

    :ok
  end

  @doc """
  Adds a bundle archive for `version` to this MC's cache, so it can update from
  it (`mix hal_c2.upgrade`). A `.minisig` beside `source_path` is kept beside
  the cached archive, so a signed release bundle stays signed (and
  forwardable to peers); without one the bundle is the operator's own and
  stays local-only (see the moduledoc).
  """
  def put(version, platform, source_path) do
    :ok = check_bundle_name!(version, platform)
    target = archive_path(version, platform)
    File.mkdir_p!(Path.dirname(target))
    # Copy beside the archive and rename, like `receive_part/3` and
    # `download/2`: a fetch hashing mid-copy otherwise sees a torn archive,
    # drops the good unpack, and fails until retried. A stopped copy leaves
    # only the temp file; the previous archive stays whole.
    temp = target <> ".put-#{System.unique_integer([:positive])}"

    try do
      File.cp!(source_path, temp)
      File.rename!(temp, target)
    rescue
      error ->
        # A failed copy must not leak a bundle-sized temp per retry (the
        # disk-full copy that failed is the likeliest retry); a hard kill
        # can still leave one, which fetch ignores.
        File.rm(temp)
        reraise error, __STACKTRACE__
    end

    sum = sha256(target)
    File.write!(target <> ".sha256", sum)

    case File.read(source_path <> ".minisig") do
      {:ok, signature} when byte_size(signature) <= @max_small_bytes ->
        File.write!(target <> ".minisig", signature)

      _ ->
        File.rm(target <> ".minisig")
    end

    File.write!(target <> ".local", sum)
    :ok
  end

  @doc """
  Receives a bundle archive in pieces over distribution (`mix hal_c2.upgrade`): `:begin`,
  then each `{:chunk, binary}`, then `{:finish, sha256}`, which checks it and adds it
  to the cache. Pieces are small, so they never hold up the distribution link.
  `{:minisig, text}` before the finish carries the bundle's release
  signature, for a signed bundle an operator sends this way; an older
  sender simply never sends it, and the bundle stays local-only.
  """
  def receive_part(version, platform, :begin) do
    :ok = check_bundle_name!(version, platform)
    path = archive_path(version, platform) <> ".incoming"
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "")
    File.rm(path <> ".minisig")
    :ok
  end

  def receive_part(version, platform, {:chunk, data}) do
    :ok = check_bundle_name!(version, platform)
    path = archive_path(version, platform) <> ".incoming"
    File.write!(path, data, [:append])

    if File.stat!(path).size > max_archive_bytes() do
      File.rm(path)
      File.rm(path <> ".minisig")
      {:error, "the bundle is larger than #{max_archive_bytes()} bytes"}
    else
      :ok
    end
  end

  def receive_part(version, platform, {:minisig, signature}) do
    :ok = check_bundle_name!(version, platform)

    if is_binary(signature) and byte_size(signature) <= max_small_bytes() do
      File.write!(archive_path(version, platform) <> ".incoming.minisig", signature)
      :ok
    else
      {:error, "the bundle's signature is larger than #{max_small_bytes()} bytes"}
    end
  end

  def receive_part(version, platform, {:finish, sum}) do
    :ok = check_bundle_name!(version, platform)
    target = archive_path(version, platform)
    incoming = target <> ".incoming"

    if sha256(incoming) == sum do
      File.rename!(incoming, target)
      File.write!(target <> ".sha256", sum)
      File.write!(target <> ".local", sum)

      case File.rename(incoming <> ".minisig", target <> ".minisig") do
        :ok ->
          check_received_signature(version, target)

        _ ->
          File.rm(target <> ".minisig")
          :ok
      end
    else
      File.rm(incoming)
      File.rm(incoming <> ".minisig")
      {:error, "the bundle arrived damaged"}
    end
  end

  # A signature a sender bothered to send must verify for a published
  # version; a bad one takes the just-received bundle back out of the cache.
  defp check_received_signature(version, target) do
    if local_version?(version) do
      :ok
    else
      case verify_minisig(target) do
        :ok ->
          :ok

        {:error, reason} ->
          for suffix <- ["", ".sha256", ".minisig", ".local"], do: File.rm(target <> suffix)
          {:error, reason}
      end
    end
  end

  @doc """
  Offered to a peer over distribution: a one-time HTTP link to this MC's copy of
  the bundle, with its SHA-256, or nil when it has none. `:any` offers the bundle of
  whichever platform it has. A published version is offered only with a
  release signature that verifies here first (and again at the receiver):
  a local-only bundle — an unsigned repack — is never passed on as if it
  were the signed release.
  """
  def offer(version, :any) do
    with [platform | _] <- platforms(version), do: offer(version, platform), else: (_ -> nil)
  end

  def offer(version, platform) do
    path = archive_path(version, platform)

    with {:ok, sum} <- File.read(path <> ".sha256"),
         true <- File.regular?(path),
         :ok <- forwardable(version, path) do
      token = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
      HalC2.PersistentTerm.put({__MODULE__, token}, {path, System.monotonic_time(:millisecond)})

      offer = %{
        "port" => HalC2.Web.port(),
        "path" => "/api/upgrade/#{token}",
        "sha256" => String.trim(sum),
        "platform" => platform
      }

      if local_version?(version),
        do: offer,
        else: Map.put(offer, "minisig", File.read!(path <> ".minisig"))
    else
      _ -> nil
    end
  end

  @doc """
  Packs the release at `root` into the bundle of the version it starts, at `path`:
  its `bin`, `lib`, that version's `releases/` and its ERTS (`mix hal_c2.bundle`).
  `version:` packs that version instead, with the ERTS its `upgrade.json` names, and
  `lib: :listed` only the applications its release names: an installed release
  (`ensure_own/1`) keeps those of other versions too, and may start another next.
  """
  def pack(root, path, opts \\ []) do
    [start_erts, start_version] =
      root |> Path.join("releases/start_erl.data") |> File.read!() |> String.split()

    version = opts[:version] || start_version

    manifest =
      case File.read(Path.join([root, "releases", version, "upgrade.json"])) do
        {:ok, text} -> JSON.decode!(text)
        _ -> %{}
      end

    erts = if opts[:version], do: manifest["erts"] || start_erts, else: start_erts

    apps = if opts[:lib] == :listed, do: listed(root, version, manifest)

    lib =
      if apps,
        do: for({name, vsn} <- apps, do: Path.join("lib", "#{name}-#{vsn}")),
        else: ["lib"]

    files =
      for entry <- ["bin" | lib] ++ [Path.join("releases", version), "erts-#{erts}"],
          File.exists?(Path.join(root, entry)),
          do: {String.to_charlist(entry), String.to_charlist(Path.join(root, entry))}

    File.mkdir_p!(Path.dirname(path))
    # The bundle goes to other machines: a link to a file on this one (an OTP library a
    # release links in, a dev build's `priv`) carries what it points to instead, and
    # an unpacker refuses a link out of the bundle (`unsafe_symlink`).
    :ok = :erl_tar.create(String.to_charlist(path), files, [:compressed, :dereference])
  end

  # The applications of release `version` as its release file names them (a
  # dependency rebuilt at its version is `<vsn>+<build>` there, `HalC2.Upgrade`), or
  # as its manifest does. The release file is this MC's own release's, written by
  # `mix release` or an update it installed.
  # sobelow_skip ["DOS.Consult"]
  defp listed(root, version, manifest) do
    rel = HalC2.Upgrade.Release.rel_file(Path.join(root, "releases"), version)

    case :file.consult(String.to_charlist(rel)) do
      {:ok, [{:release, _name, _erts, apps}]} -> for app <- apps, do: {elem(app, 0), elem(app, 1)}
      _ -> manifest["applications"]
    end
  end

  @doc """
  Puts the bundle of `version`, the one this MC runs, in its cache, packed from its
  release when it has none (an MC installed without one, or started from a desktop app's
  copy of the release), so members moving to that version can take it.
  """
  def ensure_own(version) do
    platform = HalC2.Upgrade.platform()

    # One packing at a time: another `cluster.update` may be packing the same bundle.
    :global.trans({{__MODULE__, version}, self()}, fn -> pack_own(version, platform) end, [node()])
  end

  # A whole archive already cached is kept as it is — a signed original
  # stays the copy peers can take — and only a missing or damaged one is
  # repacked from the running release. A repack is no longer the signed
  # release's bytes, so it is marked local-only and its predecessor's
  # signature goes with it: peers fall back to the release URL rather than
  # take an unsigned repack of a published version from here.
  defp pack_own(version, platform) do
    path = archive_path(version, platform)

    unless whole?(path) do
      pack(HalC2.Upgrade.release_root(), path <> ".packing", version: version, lib: :listed)
      File.rename!(path <> ".packing", path)
      sum = sha256(path)
      File.write!(path <> ".sha256", sum)
      File.write!(path <> ".local", sum)
      File.rm(path <> ".minisig")
    end

    :ok
  end

  # An archive and the checksum beside it agreeing, whatever their origin.
  defp whole?(path) do
    case File.read(path <> ".sha256") do
      {:ok, sum} -> File.regular?(path) and sha256(path) == String.trim(sum)
      _ -> false
    end
  rescue
    File.Error -> false
  end

  @doc """
  Up to `length` bytes from `offset` of this MC's copy of a bundle, for a peer that
  cannot reach its HTTP port: `{:ok, data}`, or `:eof` past its end.
  """
  def read_part(version, platform, offset, length) do
    path = archive_path(version, platform)

    # The pull path `offer/2` gates, checked again where the bytes leave:
    # a published bundle without its signature beside it is local-only and
    # is not handed out in pieces either. The receiver verifies the
    # signature over the pulled bytes, so presence is all this checks.
    if not local_version?(version) and not File.regular?(path <> ".minisig") do
      {:error, "the bundle of #{version} has no release signature"}
    else
      case File.open(path, [:read, :binary], &:file.pread(&1, offset, length)) do
        {:ok, result} -> result
        error -> error
      end
    end
  end

  @doc "The file a one-time link names, once (`GET /api/upgrade/:token`)."
  def take(token) do
    case :persistent_term.get({__MODULE__, token}, nil) do
      {path, at} ->
        :persistent_term.erase({__MODULE__, token})
        if System.monotonic_time(:millisecond) - at < @link_ttl_ms, do: {:ok, path}, else: :error

      nil ->
        :error
    end
  end

  # --- sources -------------------------------------------------------------------

  # Each source answers `{:ok, platform}`, the platform of the bundle now in the cache.
  defp cached(version, :any) do
    Enum.find_value(platforms(version), {:error, "not cached"}, fn platform ->
      with {:error, _} <- cached(version, platform), do: nil
    end)
  end

  defp cached(version, platform) do
    path = archive_path(version, platform)

    with {:ok, sum} <- File.read(path <> ".sha256"),
         sum = String.trim(sum),
         true <- File.regular?(path),
         true <- within_archive_cap?(path),
         true <- sha256(path) == sum,
         :ok <- verify_cached(version, path, sum) do
      {:ok, platform}
    else
      _ -> {:error, "not cached"}
    end
  end

  # --- signatures -----------------------------------------------------------------

  defp max_archive_bytes,
    do: Application.get_env(:hal_c2, :upgrade_max_archive_bytes, @max_archive_bytes)

  defp max_small_bytes,
    do: Application.get_env(:hal_c2, :upgrade_max_small_bytes, @max_small_bytes)

  defp within_archive_cap?(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> size <= max_archive_bytes()
      _ -> false
    end
  end

  # What a cached published bundle must show (see the moduledoc): a
  # signature beside it that verifies, or this MC's own local-only mark
  # over the very bytes cached. A signature present but bad refuses the
  # bundle however it got there, mark or not.
  defp verify_cached(version, archive, sum) do
    cond do
      local_version?(version) ->
        :ok

      File.regular?(archive <> ".minisig") ->
        refuse_unless_verified(version, archive)

      local_only?(archive, sum) ->
        :ok

      true ->
        Logger.warning(
          "upgrade bundle #{version} in the cache has no release signature; refusing it"
        )

        {:error, "the bundle of #{version} has no release signature"}
    end
  end

  defp refuse_unless_verified(version, archive) do
    case verify_minisig(archive) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("upgrade bundle #{version} in the cache is refused: #{reason}")
        {:error, reason}
    end
  end

  # The mark `put/3`, `receive_part/3` and `pack_own/2` leave over the
  # bytes they cached; another archive swapped in under it is not theirs.
  defp local_only?(archive, sum) do
    case File.read(archive <> ".local") do
      {:ok, marked} -> String.trim(marked) == sum
      _ -> false
    end
  end

  # A published bundle may leave this MC only under a valid signature.
  defp forwardable(version, archive) do
    if local_version?(version), do: :ok, else: verify_minisig(archive)
  end

  defp verify_minisig(archive) do
    path = archive <> ".minisig"

    with {:ok, %{size: size}} <- File.stat(path),
         true <-
           size <= max_small_bytes() ||
             {:error, "the bundle's signature is larger than #{max_small_bytes()} bytes"},
         {:ok, signature} <- File.read(path) do
      # The archive's name is the published name for the version and
      # platform being fetched or handed out (`archive_path/2`), and the
      # signature must name that very file in its trusted comment: a
      # genuinely signed older bundle is not this version's bundle.
      HalC2.Minisign.verify_file(archive, signature, expect_file: Path.basename(archive))
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      _ -> {:error, "the bundle has no release signature beside it"}
    end
  end

  # Keeps a signature fetched or forwarded with `archive` beside it and
  # verifies it (published versions only; local ones ask for none).
  defp accept_signature(version, archive, signature) do
    cond do
      local_version?(version) ->
        File.rm(archive <> ".minisig")
        :ok

      is_binary(signature) and byte_size(signature) <= max_small_bytes() ->
        File.write!(archive <> ".minisig", signature)
        verify_minisig(archive)

      is_binary(signature) ->
        {:error, "the bundle's signature is larger than #{max_small_bytes()} bytes"}

      true ->
        {:error, "no release signature came with the bundle of #{version}"}
    end
  end

  # The platforms this MC has an archive of `version` for.
  defp platforms(version) do
    [prefix, suffix] = String.split(file_name(version, "{platform}"), "{platform}")

    for name <- File.ls(cache_dir(version)) |> elem(1) |> List.wrap(),
        is_binary(name) and String.starts_with?(name, prefix) and String.ends_with?(name, suffix),
        do: name |> String.replace_prefix(prefix, "") |> String.replace_suffix(suffix, "")
  end

  defp from_peers(version, platform) do
    Enum.reduce_while(Node.list(), {:error, "no peer has it"}, fn peer, acc ->
      with %{"port" => port, "path" => path, "sha256" => sum} = offer <-
             safe_erpc(peer, __MODULE__, :offer, [version, platform]),
           platform when is_binary(platform) <- offer["platform"] || platform,
           archive = archive_path(version, platform),
           :ok <- from_peer(peer, "http://#{peer_host(peer)}:#{port}#{path}", version, platform),
           :ok <- accept_peer_copy(version, peer, archive, sum, offer["minisig"]) do
        File.write!(archive <> ".sha256", sum)
        # A peer's copy is not this MC's local bundle, whatever stood here before.
        File.rm(archive <> ".local")
        Logger.info("upgrade bundle #{version} came from #{peer}")
        {:halt, {:ok, platform}}
      else
        {:error, reason} ->
          Logger.warning("upgrade bundle from #{peer} failed: #{inspect(reason)}")
          {:cont, acc}

        _ ->
          {:cont, acc}
      end
    end)
  end

  # The copy a peer sent is checked before it may stand in the cache: its
  # checksum, and for a published version the signature the peer forwarded
  # with its offer. A copy that fails either does not stay behind.
  defp accept_peer_copy(version, peer, archive, sum, signature) do
    cond do
      sha256(archive) != sum ->
        drop_copy(archive)
        {:error, "the copy from #{peer} does not match"}

      true ->
        case accept_signature(version, archive, signature) do
          :ok ->
            :ok

          {:error, reason} ->
            drop_copy(archive)
            {:error, "the copy from #{peer} is refused: #{reason}"}
        end
    end
  end

  defp drop_copy(archive) do
    File.rm(archive)
    File.rm(archive <> ".minisig")
  end

  defp from_peer(peer, url, version, platform) do
    archive = archive_path(version, platform)

    with {failed, reason} when failed in [:error, :away] <- download(url, archive) do
      Logger.info("upgrade bundle over HTTP failed (#{reason}); taking it from #{peer} in pieces")
      pull(peer, version, platform, archive)
    end
  end

  defp pull(peer, version, platform, archive) do
    part = archive <> ".part"
    File.write!(part, "")

    case pull(peer, version, platform, part, 0) do
      :ok ->
        File.rename!(part, archive)
        :ok

      error ->
        File.rm(part)
        error
    end
  end

  defp pull(peer, version, platform, part, offset) do
    case safe_erpc(peer, __MODULE__, :read_part, [version, platform, offset, @part]) do
      {:ok, data} when byte_size(data) > 0 ->
        if offset + byte_size(data) > max_archive_bytes() do
          {:error, "the bundle from #{peer} is larger than #{max_archive_bytes()} bytes"}
        else
          File.write!(part, data, [:append])
          pull(peer, version, platform, part, offset + byte_size(data))
        end

      :eof ->
        :ok

      _ ->
        {:error, "#{peer} stopped handing out the bundle"}
    end
  end

  defp from_url(version, platform) do
    archive = archive_path(version, platform)

    url =
      (System.get_env("HAL_C2_UPGRADE_URL") ||
         Application.get_env(:hal_c2, :upgrade_url, @default_url))
      |> String.replace("{version}", version)
      |> String.replace("{platform}", platform)

    # The small files first: a release location without a checksum, or
    # (for a published version) without a signature, fails before a
    # bundle-sized download. Both are checked against the downloaded
    # archive before it may stand in the cache — before any unpacking.
    with {:ok, sum} <- retried(fn -> fetch_small(url <> ".sha256", "checksum") end),
         sum = sum |> String.split() |> List.first(),
         true <- is_binary(sum) || {:error, "no checksum at #{url}.sha256"},
         {:ok, signature} <- fetch_signature(version, url),
         :ok <- retried(fn -> download(url, archive) end),
         true <- sha256(archive) == sum || {:error, "#{url} does not match its checksum"},
         :ok <- accept_signature(version, archive, signature) do
      File.write!(archive <> ".sha256", sum)
      File.rm(archive <> ".local")
      {:ok, platform}
    else
      {:error, reason} ->
        drop_copy(archive)
        File.rm(archive <> ".local")
        {:error, "#{version} is not available for #{platform}: #{reason}"}
    end
  end

  defp fetch_signature(version, url) do
    if local_version?(version),
      do: {:ok, nil},
      else: retried(fn -> fetch_small(url <> ".minisig", "signature") end)
  end

  # A gateway in front of the release location that says it cannot reach it right now
  # (`{:away, reason}`) is asked again after each of the waits; anything else, a file
  # that is not there or a refusal, is the answer.
  defp retried(request, waits \\ Application.get_env(:hal_c2, :upgrade_retry_ms, [1_000, 4_000])) do
    case {request.(), waits} do
      {{:away, reason}, [wait | waits]} ->
        Logger.info("asking the release location again in #{wait} ms: #{reason}")
        Process.sleep(wait)
        retried(request, waits)

      {{:away, reason}, []} ->
        {:error, reason}

      {answer, _waits} ->
        answer
    end
  end

  # An unpacked bundle is the archive's only while the stamp beside it holds the archive's
  # SHA-256 and the archive still hashes to it: whichever source replaced the archive,
  # and wherever an unpack or a writer stopped, a bundle of the same version built again
  # is unpacked again. Hashing on the fast path too closes the window where a writer
  # replaced the archive but not yet its checksum after the source checked it.
  # The source checked the archive just before, but a writer outside `HalC2.Upgrade` (or
  # a cleanup) may have taken its checksum since.
  defp unpack(version, platform) do
    checksum = archive_path(version, platform) <> ".sha256"

    case File.read(checksum) do
      {:ok, sum} ->
        unpack(version, platform, String.trim(sum))

      {:error, reason} ->
        {:error,
         %{
           "_tag" => "ServerSelfUpdateError",
           "reason" =>
             "The bundle's checksum #{checksum} could not be read: #{:file.format_error(reason)}"
         }}
    end
  end

  defp unpack(version, platform, sum) do
    dir = unpacked_dir(version, platform)
    stamp = dir <> ".sha256"

    archive = archive_path(version, platform)

    if File.read(stamp) == {:ok, sum} and File.regular?(archive) and
         sha256_if_present(archive) == sum and HalC2.Upgrade.manifest(dir) != nil do
      {:ok, dir}
    else
      File.rm(stamp)
      File.rm_rf!(dir)
      File.mkdir_p!(dir)

      case :erl_tar.extract(String.to_charlist(archive_path(version, platform)), [
             :compressed,
             {:cwd, String.to_charlist(dir)}
           ]) do
        :ok ->
          # A writer outside the upgrade server may have replaced the archive since
          # its checksum was read; only stamp what was actually checked.
          if sha256_if_present(archive_path(version, platform)) == sum do
            File.write!(stamp, sum)
            {:ok, dir}
          else
            File.rm_rf!(dir)

            {:error,
             %{
               "_tag" => "ServerSelfUpdateError",
               "reason" => "The bundle changed while it was unpacked; update again."
             }}
          end

        {:error, reason} ->
          {:error,
           %{
             "_tag" => "ServerSelfUpdateError",
             "reason" => "The bundle could not be unpacked: #{inspect(reason)}"
           }}
      end
    end
  end

  # --- HTTP ------------------------------------------------------------------------

  # Streamed into `<path>.part` and renamed once whole, so a download cut off leaves
  # nothing that looks like a bundle. It may take as long as it keeps receiving; one
  # that receives nothing for `:upgrade_download_idle_ms` (a minute) fails.
  # sobelow_skip ["Traversal.FileModule"]
  defp download(url, path) do
    File.mkdir_p!(Path.dirname(path))
    part = path <> ".part"
    {:ok, file} = File.open(part, [:write, :binary, :raw])

    result =
      try do
        case :httpc.request(
               :get,
               {String.to_charlist(url), []},
               Keyword.put(http_options(), :timeout, :infinity),
               sync: false,
               stream: :self
             ) do
          {:ok, ref} -> receive_body(ref, file, url, download_idle_ms(), 0)
          {:error, reason} -> {:error, "#{url}: #{inspect(reason)}"}
        end
      after
        File.close(file)
      end

    case result do
      :ok ->
        File.rename!(part, path)
        :ok

      error ->
        File.rm(part)
        error
    end
  end

  # The archive cap is refused on the Content-Length the answer opens
  # with, and counted as the body streams for answers without one (or
  # lying about it).
  defp receive_body(ref, file, url, idle, received) do
    receive do
      {:http, {^ref, :stream_start, headers}} ->
        case content_length(headers) do
          length when is_integer(length) and length > 0 ->
            if length > max_archive_bytes() do
              :httpc.cancel_request(ref)
              {:error, "#{url} is larger than #{max_archive_bytes()} bytes"}
            else
              receive_body(ref, file, url, idle, received)
            end

          _ ->
            receive_body(ref, file, url, idle, received)
        end

      {:http, {^ref, :stream, chunk}} ->
        if received + byte_size(chunk) > max_archive_bytes() do
          :httpc.cancel_request(ref)
          {:error, "#{url} is larger than #{max_archive_bytes()} bytes"}
        else
          :ok = :file.write(file, chunk)
          receive_body(ref, file, url, idle, received + byte_size(chunk))
        end

      {:http, {^ref, :stream_end, _headers}} ->
        :ok

      {:http, {^ref, {{_, status, _}, _headers, _body}}} ->
        reason = "#{url} answered #{status}"
        if status in @away, do: {:away, reason}, else: {:error, reason}

      {:http, {^ref, {:error, reason}}} ->
        {:error, "#{url}: #{inspect(reason)}"}
    after
      idle ->
        :httpc.cancel_request(ref)
        {:error, "#{url} sent nothing for #{idle} ms"}
    end
  end

  defp content_length(headers) do
    Enum.find_value(headers, fn {name, value} ->
      if String.downcase(to_string(name)) == "content-length" do
        case Integer.parse(to_string(value)) do
          {length, _} -> length
          _ -> nil
        end
      end
    end)
  end

  defp download_idle_ms, do: Application.get_env(:hal_c2, :upgrade_download_idle_ms, 60_000)

  # A checksum or a signature: small, and refused over the small cap on
  # its Content-Length or, failing that, the body that arrived. It is
  # fetched before the bundle, so a stalled answer gets the download's
  # idle budget, not a minute of its own.
  defp fetch_small(url, what) do
    options = Keyword.put(http_options(), :timeout, download_idle_ms())

    case :httpc.request(:get, {String.to_charlist(url), []}, options, body_format: :binary) do
      {:ok, {{_, 200, _}, headers, body}} ->
        length = content_length(headers)

        if (is_integer(length) and length > max_small_bytes()) or
             byte_size(body) > max_small_bytes() do
          {:error, "the #{what} at #{url} is larger than #{max_small_bytes()} bytes"}
        else
          {:ok, body}
        end

      {:ok, {{_, status, _}, _headers, _body}} when status in @away ->
        {:away, "#{url} answered #{status}"}

      _ ->
        {:error, "no #{what} at #{url}"}
    end
  end

  defp http_options do
    [
      timeout: :timer.minutes(1),
      connect_timeout: 15_000,
      autoredirect: true,
      ssl: [verify: :verify_peer, cacerts: :public_key.cacerts_get(), depth: 4]
    ]
  end

  # The address the distribution connection reached the peer at; its name's host
  # part need not resolve (short names).
  defp peer_host(peer) do
    case :net_kernel.node_info(peer) do
      {:ok, info} ->
        case info[:address] do
          {:net_address, {{_, _, _, _} = ip, _port}, _, _, _} -> :inet.ntoa(ip) |> to_string()
          {:net_address, {{_, _, _, _, _, _, _, _} = ip, _port}, _, _, _} -> "[#{:inet.ntoa(ip)}]"
          _ -> name_host(peer)
        end

      _ ->
        name_host(peer)
    end
  end

  defp name_host(peer), do: peer |> Atom.to_string() |> String.split("@") |> List.last()

  defp safe_erpc(mc, mod, fun, args) do
    :erpc.call(mc, mod, fun, args, 10_000)
  catch
    _, _ -> nil
  end

  # --- paths ---------------------------------------------------------------------------

  @doc false
  def cache_dir(version),
    do: Path.join([HalC2.Paths.data_dir(), "upgrades", version])

  defp archive_path(version, platform),
    do: Path.join(cache_dir(version), file_name(version, platform))

  defp unpacked_dir(version, platform),
    do: Path.join(cache_dir(version), "bundle-#{platform}")

  # An archive a writer outside the upgrade server took mid-unpack is simply
  # not the sum: the unpack answers "the bundle changed" instead of raising.
  defp sha256_if_present(path) do
    sha256(path)
  rescue
    File.Error -> nil
  end

  defp sha256(path) do
    path
    |> File.stream!(65_536)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end
end
