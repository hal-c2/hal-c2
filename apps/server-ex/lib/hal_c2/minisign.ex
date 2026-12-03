defmodule HalC2.Minisign do
  @moduledoc """
  Minisign signatures over release bundles: Ed25519 over the BLAKE2b-512 of
  the file (the prehashed `ED` form `minisign -S -H` writes), with the
  trusted comment covered by the global signature. Verification checks the
  file signature, the global signature, that the signature's key id is the
  trusted key's, and — when the caller names the asset it is installing —
  that the trusted comment's `file:` field names that same asset, so an
  older signed bundle cannot be served under a newer version's name.

  The trusted key is the minisign public key file at `release/minisign.pub`
  in the repository, read at compile time. Until a release key exists it
  holds a `PLACEHOLDER` line instead of a key, and every verification
  fails: no key, no signed update. Tests override the trusted key with
  `Application.put_env(:hal_c2, :minisign_public_key, text)`, the same way
  the upgrade URL is overridden.

  Signing is here for `mix hal_c2.bundle` and for tests. It reads a
  passwordless (`minisign -W`) secret key file natively; a
  password-protected key needs libsodium's scrypt, which OTP does not
  have, so the bundle task falls back to the `minisign` command for one.
  Legacy (`Ed`, unhashed) signatures are refused, not verified.
  """

  @pub_path Path.expand("../../../../release/minisign.pub", __DIR__)
  @external_resource @pub_path
  @trusted_text (case File.read(@pub_path) do
                   {:ok, text} ->
                     text

                   _ ->
                     "untrusted comment: PLACEHOLDER: no release key yet, see docs/operations/release.md\nPLACEHOLDER\n"
                 end)

  @typedoc "A parsed minisign public key: its 8-byte key id and Ed25519 key."
  @type public_key :: %{key_id: binary(), public_key: binary()}

  @typedoc "A minisign secret key: a public key and its 32-byte Ed25519 seed."
  @type secret_key :: %{key_id: binary(), public_key: binary(), secret_key: binary()}

  @doc "The trusted release key, or an error saying there is none yet."
  @spec trusted_key() :: {:ok, public_key()} | {:error, String.t()}
  def trusted_key do
    parse_public_key(Application.get_env(:hal_c2, :minisign_public_key, @trusted_text))
  end

  @doc """
  Parses a minisign public key file: an untrusted comment line and the
  base64 key line. The `PLACEHOLDER` key line is "no key".
  """
  @spec parse_public_key(binary()) :: {:ok, public_key()} | {:error, String.t()}
  def parse_public_key(text) when is_binary(text) do
    case lines(text) do
      [_comment, "PLACEHOLDER" | _] ->
        {:error, "no release signing key yet (release/minisign.pub is a placeholder)"}

      [_comment, encoded | _] ->
        with {:ok, <<"Ed", key_id::binary-8, public_key::binary-32>>} <- Base.decode64(encoded) do
          {:ok, %{key_id: key_id, public_key: public_key}}
        else
          _ -> {:error, "the release signing key is not a minisign public key"}
        end

      _ ->
        {:error, "the release signing key is not a minisign public key"}
    end
  end

  @doc "A public key as a minisign public key file (what `minisign -G` writes)."
  @spec public_key_file(public_key()) :: binary()
  def public_key_file(%{key_id: key_id, public_key: public_key}) do
    "untrusted comment: minisign public key: #{Base.encode16(key_id, case: :lower)}\n" <>
      Base.encode64("Ed" <> key_id <> public_key) <> "\n"
  end

  @doc "A fresh secret key with a random key id (tests; release keys come from `minisign -G`)."
  @spec generate_key() :: secret_key()
  def generate_key do
    {public_key, secret_key} = :crypto.generate_key(:eddsa, :ed25519)
    %{key_id: :crypto.strong_rand_bytes(8), public_key: public_key, secret_key: secret_key}
  end

  @doc """
  Parses a minisign secret key file. A passwordless key comes out whole; a
  password-protected one answers `{:error, :password_protected}` — its
  scrypt is libsodium's, which OTP cannot run — and the caller signs with
  the `minisign` command instead.
  """
  @spec parse_secret_key(binary()) ::
          {:ok, secret_key()} | {:error, :password_protected | String.t()}
  def parse_secret_key(text) when is_binary(text) do
    with [_comment, encoded | _] <- lines(text),
         {:ok,
          <<"Ed", _kdf::binary-2, _cksum::binary-2, _salt::binary-32, _opslimit::binary-8,
            _memlimit::binary-8, key_id::binary-8, secret_key::binary-32, public_key::binary-32,
            _checksum::binary-32>>} <- Base.decode64(encoded) do
      # Unencrypted, the stored key is plain: the public key belongs to the
      # secret seed. Encrypted, every byte above is XORed with the scrypt
      # output and the two do not belong together.
      if elem(:crypto.generate_key(:eddsa, :ed25519, secret_key), 0) == public_key do
        {:ok, %{key_id: key_id, public_key: public_key, secret_key: secret_key}}
      else
        {:error, :password_protected}
      end
    else
      _ -> {:error, "not a minisign secret key"}
    end
  end

  @doc """
  A secret key as a passwordless minisign secret key file (`minisign -G -W`),
  so a throwaway key can be handed to the tools that read key files.
  """
  @spec secret_key_file(secret_key()) :: binary()
  def secret_key_file(%{key_id: key_id, public_key: public_key, secret_key: secret_key}) do
    checksum = blake2b_256("Ed" <> key_id <> secret_key <> public_key)

    encoded =
      Base.encode64(
        "EdScB2" <>
          <<0::256>> <>
          <<0::64>> <> <<0::64>> <> key_id <> secret_key <> public_key <> checksum
      )

    "untrusted comment: minisign encrypted secret key\n" <> encoded <> "\n"
  end

  @doc """
  Verifies the minisign signature `text` over the file at `path` against
  `key` (the trusted key by default): `:ok`, or an error saying what is
  wrong with the signature.

  The third argument may instead be options (`verify_file(path, text,
  expect_file: name)`), or options may follow the key. One option:

    * `:expect_file` — the name of the asset this signature must have been
      made for: the trusted comment's `file:` field must hold exactly this
      name, so a signature over an older release cannot be served under a
      newer one's name. A comment naming no file or another file is
      refused; its other fields are ignored. The key is then `:key` in
      the options, or the trusted key.
  """
  @spec verify_file(Path.t(), binary(), public_key() | keyword() | nil, keyword()) ::
          :ok | {:error, String.t()}
  def verify_file(path, text, key \\ nil, opts \\ []) do
    {key, opts} = if is_list(key), do: {Keyword.get(key, :key), key}, else: {key, opts}

    with {:ok, %{key_id: key_id, public_key: public_key}} <- resolve_key(key),
         {:ok, parsed} <- parse_signature(text),
         :ok <- check_key_id(parsed, key_id),
         true <-
           :crypto.verify(:eddsa, :none, blake2b_file(path), parsed.signature, [
             public_key,
             :ed25519
           ]) || {:error, "the signature does not match the file"},
         true <-
           :crypto.verify(
             :eddsa,
             :none,
             parsed.signature <> parsed.trusted_comment,
             parsed.global_signature,
             [public_key, :ed25519]
           ) || {:error, "the trusted comment does not match its signature"},
         :ok <- check_expected_file(parsed.trusted_comment, opts[:expect_file]) do
      :ok
    end
  end

  @doc """
  Signs the file at `path` with `key`, minisign's prehashed form, covering
  `trusted_comment` with the global signature. Returns the `.minisig` text.
  """
  @spec sign_file(Path.t(), secret_key(), binary()) :: binary()
  def sign_file(path, %{key_id: key_id, secret_key: secret_key}, trusted_comment) do
    signature = :crypto.sign(:eddsa, :none, blake2b_file(path), [secret_key, :ed25519])
    global = :crypto.sign(:eddsa, :none, signature <> trusted_comment, [secret_key, :ed25519])

    "untrusted comment: signature from minisign secret key\n" <>
      Base.encode64("ED" <> key_id <> signature) <>
      "\ntrusted comment: " <> trusted_comment <> "\n" <> Base.encode64(global) <> "\n"
  end

  # --- parsing --------------------------------------------------------------------

  defp resolve_key(nil), do: trusted_key()
  defp resolve_key(%{key_id: _, public_key: _} = key), do: {:ok, key}

  defp lines(text), do: text |> String.split("\n") |> Enum.map(&String.trim_trailing(&1, "\r"))

  defp parse_signature(text) do
    with [untrusted, encoded, trusted, global | _] <- lines(text),
         true <- String.starts_with?(untrusted, "untrusted comment:"),
         {:ok, decoded} <- Base.decode64(encoded),
         {:ok, algorithm, key_id, signature} <- signature_blob(decoded),
         "trusted comment: " <> comment <- trusted,
         {:ok, global_signature} when byte_size(global_signature) == 64 <- Base.decode64(global) do
      if algorithm == "ED" do
        {:ok,
         %{
           key_id: key_id,
           signature: signature,
           trusted_comment: comment,
           global_signature: global_signature
         }}
      else
        {:error, "the signature is not in minisign's prehashed form"}
      end
    else
      _ -> {:error, "not a minisign signature"}
    end
  end

  defp signature_blob(<<algorithm::binary-2, key_id::binary-8, signature::binary-64>>),
    do: {:ok, algorithm, key_id, signature}

  defp signature_blob(_), do: :error

  defp check_key_id(%{key_id: key_id}, key_id), do: :ok
  defp check_key_id(_, _), do: {:error, "the signature was made with another key"}

  # The trusted comment is only read once its global signature checks out:
  # tab-separated `key:value` fields, of which only `file:` is read (a
  # bare field like `hashed`, and any other key, is ignored).
  defp check_expected_file(_comment, nil), do: :ok

  defp check_expected_file(comment, expected) do
    named =
      for field <- String.split(comment, "\t"),
          [key, value] <- [String.split(field, ":", parts: 2)],
          key == "file",
          do: value

    case Enum.find(named, &(&1 != expected)) do
      nil when named != [] -> :ok
      nil -> {:error, "the signature does not name the file it was made for"}
      other -> {:error, "the signature was made for #{other}, not #{expected}"}
    end
  end

  # --- hashes ---------------------------------------------------------------------

  defp blake2b_file(path) do
    path
    |> File.stream!(65_536)
    |> Enum.reduce(:crypto.hash_init(:blake2b), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
  end

  # BLAKE2b with a 32-byte output (the secret key file's checksum) is not
  # BLAKE2s, and `:crypto` offers only the 64-byte form, so the one block
  # that size ever hashes here is compressed directly (RFC 7693).
  @mask64 0xFFFF_FFFF_FFFF_FFFF
  @blake2b_iv [
    0x6A09E667F3BCC908,
    0xBB67AE8584CAA73B,
    0x3C6EF372FE94F82B,
    0xA54FF53A5F1D36F1,
    0x510E527FADE682D1,
    0x9B05688C2B3E6C1F,
    0x1F83D9ABFB41BD6B,
    0x5BE0CD19137E2179
  ]
  @blake2b_sigma [
    [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
    [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
    [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4],
    [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
    [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13],
    [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
    [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11],
    [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
    [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5],
    [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
    [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
    [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3]
  ]

  defp blake2b_256(data) do
    import Bitwise

    h = List.update_at(@blake2b_iv, 0, &bxor(&1, 0x01010020))
    blocks = for <<block::binary-128 <- pad128(data)>>, do: block
    last = length(blocks) - 1

    h =
      blocks
      |> Enum.with_index()
      |> Enum.reduce(h, fn {block, i}, h ->
        count = if i == last, do: byte_size(data), else: (i + 1) * 128
        blake2b_compress(h, block, count, i == last)
      end)

    h |> Enum.take(4) |> Enum.map_join(&<<&1::unsigned-little-64>>)
  end

  defp pad128(data) do
    case rem(byte_size(data), 128) do
      0 when data != "" -> data
      r -> data <> <<0::size((128 - r) * 8)>>
    end
  end

  defp blake2b_compress(h, block, count, last?) do
    import Bitwise

    m = for <<word::unsigned-little-64 <- block>>, do: word

    v =
      (h ++ @blake2b_iv)
      |> List.update_at(12, &bxor(&1, band(count, @mask64)))
      |> List.update_at(13, &bxor(&1, bsr(count, 64)))

    v = if last?, do: List.update_at(v, 14, &bxor(&1, @mask64)), else: v

    v =
      Enum.reduce(@blake2b_sigma, List.to_tuple(v), fn s, v ->
        v
        |> blake2b_g(0, 4, 8, 12, Enum.at(m, Enum.at(s, 0)), Enum.at(m, Enum.at(s, 1)))
        |> blake2b_g(1, 5, 9, 13, Enum.at(m, Enum.at(s, 2)), Enum.at(m, Enum.at(s, 3)))
        |> blake2b_g(2, 6, 10, 14, Enum.at(m, Enum.at(s, 4)), Enum.at(m, Enum.at(s, 5)))
        |> blake2b_g(3, 7, 11, 15, Enum.at(m, Enum.at(s, 6)), Enum.at(m, Enum.at(s, 7)))
        |> blake2b_g(0, 5, 10, 15, Enum.at(m, Enum.at(s, 8)), Enum.at(m, Enum.at(s, 9)))
        |> blake2b_g(1, 6, 11, 12, Enum.at(m, Enum.at(s, 10)), Enum.at(m, Enum.at(s, 11)))
        |> blake2b_g(2, 7, 8, 13, Enum.at(m, Enum.at(s, 12)), Enum.at(m, Enum.at(s, 13)))
        |> blake2b_g(3, 4, 9, 14, Enum.at(m, Enum.at(s, 14)), Enum.at(m, Enum.at(s, 15)))
      end)

    Enum.map(0..7, fn i -> bxor(Enum.at(h, i), bxor(elem(v, i), elem(v, i + 8))) end)
  end

  defp blake2b_g(v, a, b, c, d, x, y) do
    import Bitwise

    va = band(elem(v, a) + elem(v, b) + x, @mask64)
    vd = rotr64(bxor(elem(v, d), va), 32)
    vc = band(elem(v, c) + vd, @mask64)
    vb = rotr64(bxor(elem(v, b), vc), 24)
    va = band(va + vb + y, @mask64)
    vd = rotr64(bxor(vd, va), 16)
    vc = band(vc + vd, @mask64)
    vb = rotr64(bxor(vb, vc), 63)

    v |> put_elem(a, va) |> put_elem(b, vb) |> put_elem(c, vc) |> put_elem(d, vd)
  end

  defp rotr64(word, bits) do
    import Bitwise
    band(bsr(word, bits) + bsl(word, 64 - bits), @mask64)
  end
end
