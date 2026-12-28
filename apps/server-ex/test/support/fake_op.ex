defmodule HalC2.Test.FakeOp do
  @moduledoc """
  `test/support/fake_op.sh` as the `op` command of this test, so nothing it runs reaches
  a real 1Password. `install/1` answers the directory that holds its files (see the
  script), which the other functions take.
  """

  alias HalC2.Test.Mc.World

  @script Path.expand("fake_op.sh", __DIR__)

  @doc "Puts the fake `op` first on `PATH` until the test ends, with an empty vault."
  def install(op) do
    bin = Path.join(op, "bin")
    File.mkdir_p!(bin)
    File.cp!(@script, Path.join(bin, "op"))
    File.chmod!(Path.join(bin, "op"), 0o755)
    File.touch!(Path.join(op, "vault"))
    World.put_env("FAKE_OP_DIR", op)
    World.put_env("PATH", bin <> ":" <> System.get_env("PATH", ""))
    op
  end

  @doc "The vault now holds `value` for `reference`, in place of what it held."
  def hold(op, reference, value) do
    path = Path.join(op, "vault")

    kept =
      path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.reject(&String.starts_with?(&1, reference <> "\t"))

    File.write!(path, Enum.map_join(kept ++ ["#{reference}\t#{value}"], &(&1 <> "\n")))
  end

  @doc "Every read fails from now on, as a locked account's does."
  def lock(op), do: File.touch!(Path.join(op, "locked"))

  @doc "Reads work again, as they do once the account is unlocked."
  def unlock(op), do: File.rm_rf!(Path.join(op, "locked"))

  @doc "The arguments of each call so far."
  def calls(op) do
    case File.read(Path.join(op, "calls.log")) do
      {:ok, log} -> String.split(log, "\n", trim: true)
      _ -> []
    end
  end
end
