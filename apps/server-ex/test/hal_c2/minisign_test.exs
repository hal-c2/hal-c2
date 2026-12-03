defmodule HalC2.MinisignTest do
  use ExUnit.Case, async: true

  alias HalC2.Minisign

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    key = Minisign.generate_key()
    file = Path.join(dir, "bundle.tar.gz")
    File.write!(file, "the bundle, such as it is")
    comment = "timestamp:1735689600\tfile:bundle.tar.gz"
    signature = Minisign.sign_file(file, key, comment)

    %{
      key: key,
      bundle: file,
      signature: signature,
      public: %{key_id: key.key_id, public_key: key.public_key}
    }
  end

  test "a signature verifies against its key, through the public key file", %{
    bundle: file,
    signature: signature,
    public: public
  } do
    assert {:ok, ^public} = Minisign.parse_public_key(Minisign.public_key_file(public))
    assert :ok = Minisign.verify_file(file, signature, public)
  end

  test "a signature naming the expected file verifies, its other fields ignored", %{
    bundle: file,
    key: key,
    public: public
  } do
    comment = "timestamp:1735689600\tfile:bundle.tar.gz\thashed"
    signature = Minisign.sign_file(file, key, comment)
    assert :ok = Minisign.verify_file(file, signature, key: public, expect_file: "bundle.tar.gz")
    assert :ok = Minisign.verify_file(file, signature, public, expect_file: "bundle.tar.gz")
  end

  test "a signature made for another file does not verify for the expected one", %{
    bundle: file,
    key: key,
    public: public
  } do
    older = "hal-c2-mc-1.0.0-linux-x64.tar.gz"
    signature = Minisign.sign_file(file, key, "timestamp:1735689600\tfile:#{older}")

    assert {:error, reason} =
             Minisign.verify_file(file, signature,
               key: public,
               expect_file: "hal-c2-mc-2.0.0-linux-x64.tar.gz"
             )

    assert reason =~ "was made for #{older}"
    # The signature itself is genuine; only the binding refuses it.
    assert :ok = Minisign.verify_file(file, signature, public)
  end

  test "a signature naming no file does not verify when one is expected", %{
    bundle: file,
    key: key,
    public: public
  } do
    signature = Minisign.sign_file(file, key, "timestamp:1735689600")

    assert {:error, reason} =
             Minisign.verify_file(file, signature, key: public, expect_file: "bundle.tar.gz")

    assert reason =~ "does not name the file"
    assert :ok = Minisign.verify_file(file, signature, public)
  end

  test "a tampered file does not verify", %{bundle: file, signature: signature, public: public} do
    File.write!(file, "the bundle, such as it was")
    assert {:error, reason} = Minisign.verify_file(file, signature, public)
    assert reason =~ "does not match the file"
  end

  test "a tampered trusted comment does not verify", %{
    bundle: file,
    signature: signature,
    public: public
  } do
    forged = String.replace(signature, "bundle.tar.gz", "other.tar.gz")
    assert {:error, reason} = Minisign.verify_file(file, forged, public)
    assert reason =~ "trusted comment"
  end

  test "a signature from another key does not verify", %{bundle: file, signature: signature} do
    other = Minisign.generate_key()
    public = %{key_id: other.key_id, public_key: other.public_key}
    assert {:error, reason} = Minisign.verify_file(file, signature, public)
    assert reason =~ "another key"

    # The same key bytes under the trusted key id still fail the signature.
    restamped = %{public | key_id: other.key_id}
    assert {:error, _} = Minisign.verify_file(file, signature, restamped)
  end

  test "the placeholder key verifies nothing", %{bundle: file, signature: signature} do
    placeholder =
      "untrusted comment: PLACEHOLDER: no release key yet, see docs/operations/release.md\nPLACEHOLDER\n"

    assert {:error, reason} = Minisign.parse_public_key(placeholder)
    assert reason =~ "no release signing key"

    Application.put_env(:hal_c2, :minisign_public_key, placeholder)
    on_exit(fn -> Application.delete_env(:hal_c2, :minisign_public_key) end)
    assert {:error, ^reason} = Minisign.verify_file(file, signature)
  end

  test "the trusted key comes from the application environment in tests", %{
    bundle: file,
    signature: signature,
    public: public
  } do
    Application.put_env(:hal_c2, :minisign_public_key, Minisign.public_key_file(public))
    on_exit(fn -> Application.delete_env(:hal_c2, :minisign_public_key) end)
    assert {:ok, ^public} = Minisign.trusted_key()
    assert :ok = Minisign.verify_file(file, signature)
  end

  test "malformed signatures and legacy signatures are refused", %{
    bundle: file,
    signature: signature,
    public: public
  } do
    assert {:error, "not a minisign signature"} = Minisign.verify_file(file, "hello\n", public)
    assert {:error, "not a minisign signature"} = Minisign.verify_file(file, "", public)

    [untrusted, encoded, trusted, global] = String.split(String.trim(signature), "\n")
    <<_alg::binary-2, rest::binary>> = Base.decode64!(encoded)

    legacy =
      Enum.join([untrusted, Base.encode64("Ed" <> rest), trusted, global], "\n")

    assert {:error, reason} = Minisign.verify_file(file, legacy, public)
    assert reason =~ "prehashed"
  end

  test "a passwordless secret key file parses back to the same key", %{key: key} do
    assert {:ok, ^key} = Minisign.parse_secret_key(Minisign.secret_key_file(key))
    assert {:error, "not a minisign secret key"} = Minisign.parse_secret_key("nope\n")
  end

  # The checksum is BLAKE2b-256 of "Ed" <> key id <> secret <> public, as
  # `hashlib.blake2b(..., digest_size=32)` (and minisign) computes it.
  test "a generated secret key file carries minisign's checksum" do
    zero = <<0::256>>
    key = %{key_id: <<0::64>>, public_key: zero, secret_key: zero}
    [_comment, encoded] = Minisign.secret_key_file(key) |> String.trim() |> String.split("\n")
    <<_head::binary-126, checksum::binary-32>> = Base.decode64!(encoded)

    assert Base.encode16(checksum, case: :lower) ==
             "dea553d47d8c39aa1722ad179bcc8529ab77a5e27ec3fb4d8974a14102aebac8"
  end

  test "an encrypted-looking secret key file is left to the minisign command", %{key: key} do
    # XOR the stored key material, as the password KDF output would leave it.
    [comment, encoded] = Minisign.secret_key_file(key) |> String.trim() |> String.split("\n")
    <<head::binary-54, stored::binary-104>> = Base.decode64!(encoded)
    xored = for <<byte <- stored>>, into: "", do: <<Bitwise.bxor(byte, 0xA5)>>
    file = comment <> "\n" <> Base.encode64(head <> xored) <> "\n"
    assert {:error, :password_protected} = Minisign.parse_secret_key(file)
  end
end
