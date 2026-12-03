defmodule HalC2.Upgrade.SourceSignatureTest do
  @moduledoc """
  Published bundles are only taken from any source — cache, release URL,
  peer hand-outs, an operator's pieces — under a valid release signature,
  except a bundle this MC's operator put here, which stays local-only,
  and `-local.` versions, which ask for none (`HalC2.Upgrade.Source`).
  """

  use ExUnit.Case, async: false

  alias HalC2.Minisign
  alias HalC2.Upgrade
  alias HalC2.Upgrade.Source

  @moduletag :tmp_dir
  @platform "darwin-arm64"
  @version "2.0.0"

  setup %{tmp_dir: dir} do
    {:ok, _} = Application.ensure_all_started(:inets)
    Application.put_env(:hal_c2, :home, dir)

    key = Minisign.generate_key()
    public = %{key_id: key.key_id, public_key: key.public_key}
    Application.put_env(:hal_c2, :minisign_public_key, Minisign.public_key_file(public))

    url = Application.get_env(:hal_c2, :upgrade_url)
    Application.put_env(:hal_c2, :upgrade_url, "http://127.0.0.1:1/{version}/{platform}")
    system_url = System.get_env("HAL_C2_UPGRADE_URL")
    System.delete_env("HAL_C2_UPGRADE_URL")

    on_exit(fn ->
      Application.delete_env(:hal_c2, :minisign_public_key)
      Application.delete_env(:hal_c2, :upgrade_max_archive_bytes)

      if url,
        do: Application.put_env(:hal_c2, :upgrade_url, url),
        else: Application.delete_env(:hal_c2, :upgrade_url)

      if system_url, do: System.put_env("HAL_C2_UPGRADE_URL", system_url)
    end)

    %{key: key, public: public}
  end

  # --- the cache ---------------------------------------------------------------------

  test "a signed published bundle put with its signature is fetched and offered",
       %{tmp_dir: dir, key: key} do
    archive = tarball(dir, "signed", @version, key, :valid)
    :ok = Source.put(@version, @platform, archive)

    assert {:ok, unpacked} = Source.fetch(@version, @platform)
    assert Upgrade.manifest(unpacked)["marker"] == "signed"

    cached = cached_archive(@version)
    assert File.regular?(cached <> ".minisig")
    assert %{"minisig" => signature} = Source.offer(@version, @platform)
    assert signature == File.read!(archive <> ".minisig")
  end

  test "an unsigned published bundle standing in the cache is refused everywhere",
       %{tmp_dir: dir, key: key} do
    archive = tarball(dir, "plain", @version, key, :none)
    place_in_cache(@version, archive)

    assert {:error, %{"_tag" => "ServerSelfUpdateError"}} = Source.fetch(@version, @platform)
    assert Source.offer(@version, @platform) == nil
    assert {:error, _} = Source.read_part(@version, @platform, 0, 10)
  end

  test "a published bundle whose signature does not verify is refused everywhere",
       %{tmp_dir: dir, key: key} do
    archive = tarball(dir, "forged", @version, key, :wrong)
    place_in_cache(@version, archive)

    assert {:error, %{"_tag" => "ServerSelfUpdateError"}} = Source.fetch(@version, @platform)
    assert Source.offer(@version, @platform) == nil
  end

  test "a bundle genuinely signed for another version is refused everywhere",
       %{tmp_dir: dir, key: key} do
    archive = tarball(dir, "rolled-back", @version, key, :other_version)
    place_in_cache(@version, archive)

    # Offered first: a refused fetch drops the archive it refused.
    assert Source.offer(@version, @platform) == nil
    assert {:error, %{"_tag" => "ServerSelfUpdateError"}} = Source.fetch(@version, @platform)

    # The operator's way in changes nothing: a signature that is present
    # must verify for this version, local-only mark or not.
    :ok = Source.put(@version, @platform, archive)
    assert Source.offer(@version, @platform) == nil
    assert {:error, %{"_tag" => "ServerSelfUpdateError"}} = Source.fetch(@version, @platform)
  end

  test "a bundle whose signature names no file is refused everywhere",
       %{tmp_dir: dir, key: key} do
    archive = tarball(dir, "unnamed", @version, key, :no_name)
    place_in_cache(@version, archive)

    assert Source.offer(@version, @platform) == nil
    assert {:error, %{"_tag" => "ServerSelfUpdateError"}} = Source.fetch(@version, @platform)
  end

  test "with the placeholder release key a signed published bundle is unverifiable",
       %{tmp_dir: dir, key: key} do
    Application.delete_env(:hal_c2, :minisign_public_key)
    archive = tarball(dir, "signed", @version, key, :valid)
    place_in_cache(@version, archive)

    assert {:error, %{"_tag" => "ServerSelfUpdateError"}} = Source.fetch(@version, @platform)
    assert Source.offer(@version, @platform) == nil
  end

  test "an operator's unsigned published bundle installs here and goes no further",
       %{tmp_dir: dir, key: key} do
    archive = tarball(dir, "mine", @version, key, :none)
    :ok = Source.put(@version, @platform, archive)

    assert {:ok, unpacked} = Source.fetch(@version, @platform)
    assert Upgrade.manifest(unpacked)["marker"] == "mine"

    # Local-only: never offered to a peer, never handed out in pieces.
    assert Source.offer(@version, @platform) == nil
    assert {:error, _} = Source.read_part(@version, @platform, 0, 10)

    # Swapping another archive in under the operator's mark loses it the mark.
    other = tarball(dir, "other", @version, key, :none)
    cached = cached_archive(@version)
    File.cp!(other, cached)
    File.write!(cached <> ".sha256", sha256(other))
    assert {:error, %{"_tag" => "ServerSelfUpdateError"}} = Source.fetch(@version, @platform)
  end

  test "a checkout-built version needs no signature anywhere", %{tmp_dir: dir, key: key} do
    version = "2.0.0-local.test"
    archive = tarball(dir, "dev", version, key, :none)
    place_in_cache(version, archive)

    assert {:ok, unpacked} = Source.fetch(version, @platform)
    assert Upgrade.manifest(unpacked)["marker"] == "dev"

    assert %{"sha256" => _} = offer = Source.offer(version, @platform)
    refute Map.has_key?(offer, "minisig")
    assert {:ok, _} = Source.read_part(version, @platform, 0, 10)
  end

  test "a cached archive over the size cap is refused", %{tmp_dir: dir, key: key} do
    archive = tarball(dir, "dev", "2.0.0-local.test", key, :none)
    place_in_cache("2.0.0-local.test", archive)
    Application.put_env(:hal_c2, :upgrade_max_archive_bytes, 10)

    assert {:error, %{"_tag" => "ServerSelfUpdateError"}} =
             Source.fetch("2.0.0-local.test", @platform)
  end

  # --- pieces over distribution --------------------------------------------------------

  test "a published bundle received with its signature is fetched and offered",
       %{tmp_dir: dir, key: key} do
    archive = tarball(dir, "signed", @version, key, :valid)
    receive(archive, File.read!(archive <> ".minisig"))

    assert {:ok, _} = Source.fetch(@version, @platform)
    assert %{"minisig" => _} = Source.offer(@version, @platform)
  end

  test "a published bundle received signed for another version is refused at the finish",
       %{tmp_dir: dir, key: key} do
    archive = tarball(dir, "rolled-back", @version, key, :other_version)

    assert {:error, reason} = receive(archive, File.read!(archive <> ".minisig"))
    assert reason =~ "was made for #{Source.file_name("1.0.0", @platform)}"
    refute File.exists?(cached_archive(@version))
  end

  test "a published bundle received with a bad signature is refused at the finish",
       %{tmp_dir: dir, key: key} do
    archive = tarball(dir, "forged", @version, key, :wrong)

    assert {:error, reason} = receive(archive, File.read!(archive <> ".minisig"))
    assert reason =~ "does not match"
    refute File.exists?(cached_archive(@version))
  end

  defp receive(archive, signature) do
    :ok = Source.receive_part(@version, @platform, :begin)
    :ok = Source.receive_part(@version, @platform, {:chunk, File.read!(archive)})
    :ok = Source.receive_part(@version, @platform, {:minisig, signature})
    Source.receive_part(@version, @platform, {:finish, sha256(archive)})
  end

  # --- the release URL -------------------------------------------------------------------

  test "a signed published bundle downloads with its signature kept beside it",
       %{tmp_dir: dir, key: key} do
    serve_release(tarball(dir, "signed", @version, key, :valid))

    assert {:ok, unpacked} = Source.fetch(@version, @platform)
    assert Upgrade.manifest(unpacked)["marker"] == "signed"
    assert File.regular?(cached_archive(@version) <> ".minisig")
    assert %{"minisig" => _} = Source.offer(@version, @platform)
  end

  test "a download with no signature at the release location is refused",
       %{tmp_dir: dir, key: key} do
    serve_release(tarball(dir, "plain", @version, key, :none), signature: :missing)

    assert {:error, %{"reason" => reason}} = Source.fetch(@version, @platform)
    assert reason =~ "no signature"
    refute File.exists?(cached_archive(@version))
  end

  test "a download genuinely signed for another version is refused",
       %{tmp_dir: dir, key: key} do
    serve_release(tarball(dir, "rolled-back", @version, key, :other_version))

    assert {:error, %{"reason" => reason}} = Source.fetch(@version, @platform)
    assert reason =~ "was made for #{Source.file_name("1.0.0", @platform)}"
    refute File.exists?(cached_archive(@version))
  end

  test "a download whose signature names no file is refused", %{tmp_dir: dir, key: key} do
    serve_release(tarball(dir, "unnamed", @version, key, :no_name))

    assert {:error, %{"reason" => reason}} = Source.fetch(@version, @platform)
    assert reason =~ "does not name the file"
    refute File.exists?(cached_archive(@version))
  end

  test "a download whose signature does not verify is refused", %{tmp_dir: dir, key: key} do
    serve_release(tarball(dir, "forged", @version, key, :wrong))

    assert {:error, %{"reason" => reason}} = Source.fetch(@version, @platform)
    assert reason =~ "does not match"
    refute File.exists?(cached_archive(@version))
  end

  test "an overlarge signature at the release location is refused", %{tmp_dir: dir, key: key} do
    serve_release(tarball(dir, "signed", @version, key, :valid),
      signature: String.duplicate("x", 4_097)
    )

    assert {:error, %{"reason" => reason}} = Source.fetch(@version, @platform)
    assert reason =~ "larger than 4096"
  end

  test "an overlarge archive is refused on its Content-Length and while streaming",
       %{tmp_dir: dir, key: key} do
    archive = tarball(dir, "signed", @version, key, :valid)
    Application.put_env(:hal_c2, :upgrade_max_archive_bytes, 10)

    serve_release(archive)
    assert {:error, %{"reason" => reason}} = Source.fetch(@version, @platform)
    assert reason =~ "larger than 10 bytes"
    refute File.exists?(cached_archive(@version))

    # No Content-Length to refuse on: the streamed bytes are counted instead.
    serve_release(archive, content_length: false)
    assert {:error, %{"reason" => reason}} = Source.fetch(@version, @platform)
    assert reason =~ "larger than 10 bytes"
    refute File.exists?(cached_archive(@version))
  end

  test "a checkout-built version downloads without a signature", %{tmp_dir: dir, key: key} do
    version = "2.0.0-local.test"
    serve_release(tarball(dir, "dev", version, key, :none), version: version)

    assert {:ok, unpacked} = Source.fetch(version, @platform)
    assert Upgrade.manifest(unpacked)["marker"] == "dev"
  end

  # --- the bundle task's signing -----------------------------------------------------------

  test "mix hal_c2.bundle signs only when a key file is provided", %{
    tmp_dir: dir,
    key: key,
    public: public
  } do
    artifact = Path.join(dir, "hal-c2-mc-test.tar.gz")
    File.write!(artifact, "artifact bytes")

    :ok = Mix.Tasks.HalC2.Bundle.maybe_sign(artifact, %{})
    refute File.exists?(artifact <> ".minisig")

    key_file = Path.join(dir, "minisign.key")
    File.write!(key_file, Minisign.secret_key_file(key))
    :ok = Mix.Tasks.HalC2.Bundle.maybe_sign(artifact, %{"RELEASE_MINISIGN_KEY_FILE" => key_file})

    assert :ok =
             Minisign.verify_file(artifact, File.read!(artifact <> ".minisig"), public)

    assert_raise Mix.Error, ~r/Could not read/, fn ->
      Mix.Tasks.HalC2.Bundle.maybe_sign(artifact, %{
        "RELEASE_MINISIGN_KEY_FILE" => Path.join(dir, "missing.key")
      })
    end
  end

  # --- helpers -----------------------------------------------------------------------------

  # A bundle archive holding only its upgrade manifest, signed with `key`
  # as `sign` says: correctly, over other bytes, for another version's
  # file, naming no file, or not at all. The signature, when any, stands
  # beside the archive as downloads keep it.
  defp tarball(dir, name, version, key, sign) do
    archive = Path.join([dir, name, Source.file_name(version, @platform)])
    File.mkdir_p!(Path.dirname(archive))
    manifest = %{"version" => version, "marker" => name}
    entry = {~c"releases/#{version}/upgrade.json", JSON.encode!(manifest)}
    :ok = :erl_tar.create(String.to_charlist(archive), [entry], [:compressed])

    {signed, named} =
      case sign do
        :valid ->
          {archive, Path.basename(archive)}

        :wrong ->
          other = Path.join([dir, name, "other-bytes"])
          File.write!(other, "not the bundle")
          {other, Path.basename(archive)}

        :other_version ->
          {archive, Source.file_name("1.0.0", @platform)}

        :no_name ->
          {archive, nil}

        :none ->
          {nil, nil}
      end

    if signed do
      comment =
        if named,
          do: "timestamp:1735689600\tfile:#{named}",
          else: "timestamp:1735689600"

      File.write!(archive <> ".minisig", Minisign.sign_file(signed, key, comment))
    end

    archive
  end

  # What a writer that is not this MC's operator leaves: the archive, its
  # checksum, and the signature beside it when the source carried one.
  defp place_in_cache(version, archive) do
    target = cached_archive(version)
    File.mkdir_p!(Path.dirname(target))
    File.cp!(archive, target)
    File.write!(target <> ".sha256", sha256(archive))

    case File.read(archive <> ".minisig") do
      {:ok, signature} -> File.write!(target <> ".minisig", signature)
      _ -> :ok
    end
  end

  defp cached_archive(version),
    do: Path.join(Source.cache_dir(version), Source.file_name(version, @platform))

  defp sha256(path), do: Base.encode16(:crypto.hash(:sha256, File.read!(path)), case: :lower)

  # Serves `archive` at the upgrade URL on loopback, with its checksum and
  # (unless told otherwise) the signature beside the archive file itself.
  defp serve_release(archive, opts \\ []) do
    version = opts[:version] || @version
    name = Source.file_name(version, @platform)

    signature =
      case opts[:signature] do
        :missing -> nil
        nil -> File.read(archive <> ".minisig") |> elem(1)
        text -> text
      end

    bodies = %{
      "/#{name}" => File.read!(archive),
      "/#{name}.sha256" => sha256(archive) <> "  #{name}\n",
      "/#{name}.minisig" => signature
    }

    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)
    length? = Keyword.get(opts, :content_length, true)
    server = spawn(fn -> serve_loop(listen, bodies, length?) end)
    :ok = :gen_tcp.controlling_process(listen, server)
    on_exit(fn -> Process.exit(server, :kill) end)

    Application.put_env(
      :hal_c2,
      :upgrade_url,
      "http://127.0.0.1:#{port}/hal-c2-mc-{version}-{platform}.tar.gz"
    )

    port
  end

  defp serve_loop(listen, bodies, length?) do
    {:ok, socket} = :gen_tcp.accept(listen)
    {:ok, request} = read_request(socket, "")
    [_, path | _] = request |> String.split("\r\n") |> hd() |> String.split(" ")

    case bodies[path] do
      nil ->
        :gen_tcp.send(
          socket,
          "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        )

      body ->
        head =
          if length?,
            do:
              "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n",
            else: "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n"

        :gen_tcp.send(socket, [head, body])
    end

    :gen_tcp.close(socket)
    serve_loop(listen, bodies, length?)
  end

  defp read_request(socket, acc) do
    if String.contains?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      with {:ok, data} <- :gen_tcp.recv(socket, 0, 10_000), do: read_request(socket, acc <> data)
    end
  end
end
