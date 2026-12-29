defmodule HalC2.Import.StoreCopyTest do
  use ExUnit.Case, async: true

  alias HalC2.Import.StoreCopy
  alias HalC2.Store

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "hal-c2.sqlite")
    start_supervised!({Store, name: :store_copy_test, path: path})
    append("th-one")
    %{path: path, kept: Path.join(dir, "before-import.sqlite")}
  end

  defp append(id) do
    change = {"thread", id, %{"s" => %{"id" => id}}}
    {:ok, _} = Store.append(:store_copy_test, [{:thread, id, [change]}])
  end

  defp streams(path), do: path |> Store.list_streams() |> Enum.map(& &1.id) |> Enum.sort()

  test "keeps the store as it is, for its owner alone, in place of the copy before it", c do
    assert StoreCopy.keep(c.path) == {:ok, c.kept}
    append("th-two")

    assert streams(c.kept) == ["th-one"]
    assert Bitwise.band(File.stat!(c.kept).mode, 0o777) == 0o600

    # What a stopped import left is not written into, whoever may read it.
    File.write!(c.kept <> ".new", "half a copy")
    File.chmod!(c.kept <> ".new", 0o644)
    assert StoreCopy.keep(c.path) == {:ok, c.kept}

    assert streams(c.kept) == ["th-one", "th-two"]
    assert Bitwise.band(File.stat!(c.kept).mode, 0o777) == 0o600
    refute File.exists?(c.kept <> ".new")
  end

  test "a disk without room for the copy refuses the import and keeps the copy it has", c do
    {:ok, _} = StoreCopy.keep(c.path)
    append("th-two")

    assert {:error, message} = StoreCopy.keep(c.path, fn _ -> 1024 end)
    assert message =~ "#{c.tmp_dir} has too little free space"
    assert message =~ "Nothing was imported."
    assert streams(c.kept) == ["th-one"]

    # A machine that does not say how much is free is not refused.
    assert {:ok, _} = StoreCopy.keep(c.path, fn _ -> nil end)
  end

  test "a copy that fails leaves nothing half made", c do
    # A folder where the new copy goes cannot be written as a file.
    File.mkdir_p!(Path.join(c.kept <> ".new", "in-the-way"))

    assert {:error, message} = StoreCopy.keep(c.path)
    assert message =~ "could not be copied before the import"
    refute File.exists?(c.kept)
  end
end
