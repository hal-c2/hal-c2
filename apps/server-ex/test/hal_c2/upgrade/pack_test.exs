defmodule HalC2.Upgrade.PackTest do
  @moduledoc """
  A bundle packed from a release root goes to other machines, so it carries what the
  root links in (a release's OTP libraries, a dev build's `priv`) and no links to this
  machine's files, which an unpacker refuses (`unsafe_symlink`).
  """

  use ExUnit.Case, async: true

  alias HalC2.Upgrade.Source

  @moduletag :tmp_dir

  test "a library the release links in is packed as its files", %{tmp_dir: dir} do
    otp = Path.join([dir, "otp", "kernel-1.0", "ebin"])
    File.mkdir_p!(otp)
    File.write!(Path.join(otp, "kernel.app"), "{application, kernel, []}.\n")

    root = Path.join(dir, "release")
    File.mkdir_p!(Path.join([root, "lib"]))
    File.mkdir_p!(Path.join([root, "releases", "1.0.0"]))
    File.write!(Path.join([root, "releases", "start_erl.data"]), "17.0 1.0.0\n")
    File.ln_s!(Path.dirname(otp), Path.join([root, "lib", "kernel-1.0"]))

    archive = Path.join(dir, "bundle.tar.gz")
    :ok = Source.pack(root, archive)

    out = Path.join(dir, "unpacked")
    File.mkdir_p!(out)
    assert :ok = :erl_tar.extract(String.to_charlist(archive), [:compressed, cwd: out])

    unpacked = Path.join([out, "lib", "kernel-1.0"])
    assert {:error, :einval} = File.read_link(unpacked)
    assert File.read!(Path.join([unpacked, "ebin", "kernel.app"])) =~ "application, kernel"
  end
end
