defmodule HalC2.SecretsTest do
  use ExUnit.Case, async: false

  alias HalC2.Secrets

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :home, previous),
        else: Application.delete_env(:hal_c2, :home)
    end)
  end

  # Upstream #32053: an empty key file, left by a write cut short, failed every start.
  test "an empty secret is replaced once, and everyone racing to it gets the one value" do
    path = Path.join([HalC2.Paths.data_dir(), "secrets", "key.bin"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "")

    values =
      1..8
      |> Enum.map(fn _ ->
        Task.async(fn ->
          Secrets.get_or_create("key", fn -> :crypto.strong_rand_bytes(32) end)
        end)
      end)
      |> Task.await_many()

    assert [value] = Enum.uniq(values)
    assert byte_size(value) == 32
    assert File.read!(path) == value
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
  end

  test "a secret with bytes in it is never replaced" do
    :ok = Secrets.put("key", "kept")
    assert Secrets.get_or_create("key", fn -> flunk("generated a new secret") end) == "kept"
  end
end
