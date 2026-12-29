defmodule HalC2.Import.StoreCopy do
  @moduledoc """
  The copy of this machine's store that importing a thread file keeps from before it
  (`HalC2.ThreadArchive.import_file/2`), for a user who wants the store as it was.

  One is kept, `before-import.sqlite` beside the store: each import replaces the one
  before it, once the new copy is whole. A disk without room for it refuses the import,
  which has written nothing yet. The attachments are not copied, as an import never
  replaces one.
  """

  alias HalC2.{Migration, Paths, Store}

  @doc """
  Copies the store at `path` and returns where. `free_space` tells how many bytes a
  folder's disk has left (`HalC2.Paths.free_space/1`).
  """
  # The store's own folder, from this MC's home.
  # sobelow_skip ["Traversal.FileModule"]
  @spec keep(Path.t(), (Path.t() -> non_neg_integer | nil)) ::
          {:ok, Path.t()} | {:error, String.t()}
  def keep(path \\ Store.path(), free_space \\ &Paths.free_space/1) do
    dir = Path.dirname(path)
    kept = Path.join(dir, "before-import.sqlite")
    new = kept <> ".new"
    %{size: size, free: unused} = Store.space(path)
    left = free_space.(dir)

    if is_integer(left) and left < size - unused do
      {:error,
       "#{dir} has too little free space for a copy of this machine's data from before the import: " <>
         "it needs #{mib(size - unused)} MiB and has #{mib(left)}. Nothing was imported."}
    else
      copy(path, new, kept)
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp copy(path, new, kept) do
    # One a stopped import left.
    File.rm(new)
    # SQLite writes into an empty file that is there, so the copy never has a wider mode.
    Paths.create_private!(new)
    Migration.snapshot(path, new)
    File.rename!(new, kept)
    {:ok, kept}
  rescue
    error ->
      File.rm(new)

      {:error,
       "This machine's data could not be copied before the import: #{Exception.message(error)}. " <>
         "Nothing was imported."}
  end

  defp mib(bytes), do: ceil(bytes / 1_048_576)
end
