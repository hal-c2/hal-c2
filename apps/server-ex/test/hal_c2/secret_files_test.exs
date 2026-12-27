defmodule HalC2.SecretFilesTest do
  use ExUnit.Case, async: false

  import Bitwise

  alias HalC2.SecretFiles

  @moduletag :tmp_dir
  @hour :timer.hours(1)

  setup %{tmp_dir: dir} do
    HalC2.Test.Env.put_app(:home, dir)
    :ok
  end

  defp mode(path), do: File.lstat!(path).mode &&& 0o777

  test "a value is saved byte for byte to a file and folder only the user can read" do
    value = "  two words\r\nand a line\n\n" <> <<0, 255>>
    assert {:ok, %{path: path, expires_at: at}} = SecretFiles.save(value, 1_800_000_000_000)

    assert File.read!(path) == value
    assert mode(path) == 0o600
    assert mode(Path.dirname(path)) == 0o700
    assert Path.dirname(path) == SecretFiles.root()

    assert DateTime.from_iso8601(at) |> elem(1) |> DateTime.to_unix(:millisecond) ==
             1_800_000_000_000 + 24 * @hour
  end

  test "a file is there for 24 hours, and gone after" do
    now = System.os_time(:millisecond)
    {:ok, %{path: old}} = SecretFiles.save("old", now - 24 * @hour)
    {:ok, %{path: young}} = SecretFiles.save("young", now - 24 * @hour + 60_000)

    # Due, though no sweep came yet.
    refute SecretFiles.live?(old, now)
    assert SecretFiles.live?(young, now)

    assert SecretFiles.sweep(now) == 1
    refute File.exists?(old)
    assert File.read!(young) == "young"
    assert SecretFiles.sweep(now + 60_000) == 0
    refute File.exists?(young)
  end

  test "an MC that starts removes what came due while it was down" do
    now = System.os_time(:millisecond)
    {:ok, %{path: due}} = SecretFiles.save("due", now - 25 * @hour)
    {:ok, %{path: kept}} = SecretFiles.save("kept", now)
    # Made under a clock that was wrong, and a name that says no time at all.
    {:ok, %{path: ahead}} = SecretFiles.save("ahead", now + @hour)
    nameless = Path.join(SecretFiles.root(), "notes")
    File.write!(nameless, "x")

    pid = start_supervised!(SecretFiles)
    :sys.get_state(pid)
    assert File.ls!(SecretFiles.root()) == [Path.basename(kept)]
    refute File.exists?(due)
    refute File.exists?(ahead)
  end

  test "it looks again only while there are files" do
    pid = start_supervised!(SecretFiles)
    assert :sys.get_state(pid) == nil
    {:ok, %{path: path}} = SecretFiles.save("x")
    assert is_reference(:sys.get_state(pid))
    SecretFiles.delete(path)
    send(pid, :sweep)
    assert :sys.get_state(pid) == nil
  end

  test "a link in the folder's place is refused, and what it leads to is left alone",
       %{tmp_dir: dir} do
    elsewhere = Path.join(dir, "elsewhere")
    File.mkdir_p!(elsewhere)
    File.chmod!(elsewhere, 0o755)
    File.mkdir_p!(Path.dirname(SecretFiles.root()))
    File.ln_s!(elsewhere, SecretFiles.root())

    assert {:error, :not_private} = SecretFiles.save("x")
    assert File.ls!(elsewhere) == []
    assert SecretFiles.sweep() == 0
    assert mode(elsewhere) == 0o755
  end

  test "only a file of its own folder is live or deleted", %{tmp_dir: dir} do
    outside = Path.join(dir, "#{System.os_time(:millisecond)}-ab")
    File.write!(outside, "mine")
    refute SecretFiles.live?(outside)
    refute SecretFiles.live?(nil)
    assert SecretFiles.delete(outside) == :ok
    assert File.read!(outside) == "mine"

    # A link among them is removed itself, not what it names.
    {:ok, _} = SecretFiles.save("x")
    link = Path.join(SecretFiles.root(), Path.basename(outside))
    File.ln_s!(outside, link)
    refute SecretFiles.live?(link)
    SecretFiles.delete(link)
    assert File.read!(outside) == "mine"
  end
end
