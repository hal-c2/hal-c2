defmodule HalC2.Checkpoint.LeftOut do
  @moduledoc """
  What a checkpoint leaves out of the workspace, though git does not ignore it: untracked
  build caches (a folder holding a `CACHEDIR.TAG`, https://bford.info/cachedir/) and
  untracked files over 50 MB (hal-c2#623). A tracked file is always captured, whatever its
  size and wherever it is.

  A restore changes neither what its checkpoint left out nor what a capture would leave
  out now: no checkpoint holds those, the one taken to undo the restore included, so
  nothing could bring them back. A file captured small that has grown past the bound
  since stays as it is, too.

  An entry is `{:cache, folder}` or `{:large, file}`, named from the top of the repository.
  The checkpoint's commit records them all, a line each in its message (`lines/1`,
  `parse/1`); a client is told of the first few (`fields/1`).
  """

  @max_file_bytes 50 * 1024 * 1024
  @tag "CACHEDIR.TAG"
  @signature "Signature: 8a477f597d28d172789f06886806bc55"
  @line "left-out "
  @told 20
  @named 5

  @type entry :: {:cache | :large, String.t()}

  @doc "The size in bytes past which an untracked file is left out."
  def max_file_bytes, do: @max_file_bytes

  @doc """
  The entries among `files`, untracked files of the repository at `top` (git's own
  listing, which names no ignored one, and a repository inside as its folder ending in
  `/`). The workspace's own folder, `prefix` from `top` (`""`, or ending in `/`), is no
  cache whatever it holds.
  """
  @spec find(Path.t(), String.t(), [String.t()]) :: [entry]
  def find(top, prefix, files) do
    caches =
      for file <- files,
          String.ends_with?(file, "/" <> @tag),
          file != prefix <> @tag,
          tagged?(Path.join(top, file)),
          do: {:cache, binary_part(file, 0, byte_size(file) - byte_size(@tag) - 1)}

    in_cache = matcher(caches)
    # A cache inside another goes with it.
    caches = for {_, path} = cache <- caches, not Enum.any?(above(path), in_cache), do: cache

    large =
      for file <- files,
          not String.ends_with?(file, "/"),
          caches == [] or not in_cache.(file),
          large?(Path.join(top, file)),
          do: {:large, file}

    Enum.sort_by(caches ++ large, &elem(&1, 1))
  end

  # Raw calls: asked of every untracked file, they must not queue for the file server.
  defp large?(path),
    do: match?({:ok, size} when size > @max_file_bytes, regular_size(path))

  defp regular_size(path) do
    case :file.read_link_info(path, [:raw, time: :posix]) do
      {:ok, info} when elem(info, 2) == :regular -> {:ok, elem(info, 1)}
      _ -> :error
    end
  end

  # `path` is a file git listed in the repository; only its first bytes are read.
  defp tagged?(path) do
    with {:ok, _size} <- regular_size(path),
         {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        :file.read(file, byte_size(@signature)) == {:ok, @signature}
      after
        :file.close(file)
      end
    else
      _ -> false
    end
  end

  @doc "The `entries` still there in the repository at `top`, as the kind they were."
  @spec present([entry], Path.t()) :: [entry]
  def present(entries, top) do
    Enum.filter(entries, fn
      {:cache, path} -> File.dir?(Path.join(top, path))
      {:large, path} -> regular_size(Path.join(top, path)) != :error
    end)
  end

  @doc "A function telling whether a path is one of `entries`, or inside one."
  @spec matcher([entry]) :: (String.t() -> boolean)
  def matcher([]), do: fn _path -> false end

  def matcher(entries) do
    paths = MapSet.new(entries, &elem(&1, 1))
    fn path -> path in paths or Enum.any?(above(path), &(&1 in paths)) end
  end

  @doc "The folders `path` is in, the outermost first."
  @spec above(String.t()) :: [String.t()]
  def above(path), do: for({at, 1} <- :binary.matches(path, "/"), do: binary_part(path, 0, at))

  @doc """
  Pathspecs leaving out `hidden` and nothing of `shown`, both files of one listing: a
  folder with nothing of `shown` in it is named once for all it holds.
  """
  @spec exclusions([String.t()], [String.t()]) :: [String.t()]
  def exclusions([], _shown), do: []

  def exclusions(hidden, shown) do
    open = for path <- shown, folder <- above(path), into: MapSet.new(), do: folder

    hidden
    |> Enum.map(fn path -> Enum.find(above(path), path, &(&1 not in open)) end)
    |> Enum.uniq()
    |> Enum.map(&(":(top,exclude,literal)" <> &1))
  end

  @doc "`entries` of the repository in the folder `name`, as the repository around it names them."
  @spec inside([entry], String.t()) :: [entry]
  def inside(entries, name), do: for({kind, path} <- entries, do: {kind, name <> "/" <> path})

  @doc "The `entries` in the folder `name`, as the repository there names them (`inside/2` undone)."
  @spec under([entry], String.t()) :: [entry]
  def under(entries, name) do
    for {kind, path} <- entries,
        String.starts_with?(path, name <> "/"),
        do: {kind, String.replace_prefix(path, name <> "/", "")}
  end

  @doc "The lines of a checkpoint's commit message recording `entries`."
  @spec lines([entry]) :: String.t()
  def lines(entries) do
    # A file name may hold a newline, or bytes that are no text.
    Enum.map_join(entries, fn {kind, path} ->
      "#{@line}#{kind} #{URI.encode(path, &(&1 == ?/ or URI.char_unreserved?(&1)))}\n"
    end)
  end

  @doc "The entries a checkpoint's commit records; none for one from before there were any."
  @spec parse(String.t()) :: [entry]
  def parse(commit) do
    for @line <> entry <- String.split(commit, "\n"),
        [kind, path] <- [String.split(entry, " ", parts: 2)],
        kind in ~w(cache large),
        do: {String.to_existing_atom(kind), URI.decode(path)}
  end

  @doc """
  What a checkpoint's entity and turn item say of `entries` (`leftOut`,
  `leftOutTotal`): the first #{@told} and how many there are; nothing without any.
  """
  @spec fields([entry]) :: map
  def fields([]), do: %{}

  def fields(entries) do
    %{
      "leftOut" =>
        for {kind, path} <- Enum.take(entries, @told) do
          %{"path" => text(path), "reason" => to_string(kind)}
        end,
      "leftOutTotal" => length(entries)
    }
  end

  @doc "`entries` in words, the first #{@named} by name: \"target/ (build cache), a.bin (over 50 MB)\"."
  @spec describe([entry]) :: String.t()
  def describe(entries) do
    named =
      entries
      |> Enum.take(@named)
      |> Enum.map_join(", ", fn
        {:cache, path} -> "#{text(path)}/ (build cache)"
        {:large, path} -> "#{text(path)} (over #{div(@max_file_bytes, 1024 * 1024)} MB)"
      end)

    case length(entries) - @named do
      more when more > 0 -> "#{named} and #{more} more"
      _ -> named
    end
  end

  # A name in no encoding a client could show still has to reach it.
  defp text(path), do: String.replace_invalid(path)
end
