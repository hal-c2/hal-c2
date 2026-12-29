defmodule HalC2.Secrets do
  @moduledoc """
  The MC's named secrets, such as Slack's tokens: one owner-only file per name at
  `<data>/secrets/<name>.bin`, the layout earlier installs wrote.
  """

  @doc "The secret's bytes, or nil."
  def get(name) do
    case File.read(path(name)) do
      {:ok, bytes} -> bytes
      {:error, _} -> nil
    end
  end

  @doc "Writes a secret atomically."
  # `name` is a caller's fixed or generated key, never a path from input.
  # sobelow_skip ["Traversal.FileModule"]
  def put(name, value) when is_binary(value) do
    dir = dir()
    File.mkdir_p!(dir)
    File.chmod(dir, 0o700)
    tmp = Path.join(dir, ".#{name}.#{System.unique_integer([:positive])}.tmp")

    try do
      File.write!(tmp, value)
      File.chmod!(tmp, 0o600)
      File.rename!(tmp, path(name))
    after
      # Gone once moved into place; a secret that could not be stored leaves no copy.
      File.rm(tmp)
    end
  end

  @doc """
  The stored secret `name`, created from `generate.()` the first time. A secret that
  exists is never replaced, and every caller, however many race, gets the one stored:
  the value is written whole beside it and linked into place, so no reader sees a
  part of it. An empty one is a write that was cut short, never a value, so it is
  replaced (`replace_empty/2`). Raises `File.Error` when the secret cannot be stored.
  """
  # `name` is a caller's fixed key, such as connectors' `"mcp-fingerprint-key"`, never input.
  # sobelow_skip ["Traversal.FileModule"]
  def get_or_create(name, generate) do
    case File.read(path(name)) do
      {:ok, ""} ->
        with {:error, reason} <- replace_empty(path(name), generate.()),
             do: raise(File.Error, reason: reason, action: "write", path: path(name))

        File.read!(path(name))

      {:ok, bytes} ->
        bytes

      {:error, :enoent} ->
        :ok = put_new(name, generate.())
        File.read!(path(name))

      {:error, reason} ->
        raise File.Error, reason: reason, action: "read", path: path(name)
    end
  end

  # `File.ln/2` refuses a name that exists, so the first writer's value stays. `name` is
  # `get_or_create/2`'s fixed key.
  # sobelow_skip ["Traversal.FileModule"]
  defp put_new(name, value) do
    dir = dir()
    File.mkdir_p!(dir)
    File.chmod(dir, 0o700)
    tmp = Path.join(dir, ".#{name}.#{System.unique_integer([:positive])}.tmp")
    File.write!(tmp, value)
    File.chmod!(tmp, 0o600)

    try do
      case File.ln(tmp, path(name)) do
        :ok -> :ok
        {:error, :eexist} -> :ok
        {:error, reason} -> raise File.Error, reason: reason, action: "link", path: path(name)
      end
    after
      File.rm(tmp)
    end
  end

  @doc """
  Writes `value`, owner-only, over the secret file at `path` if it is still empty (upstream
  #32053: an empty key failed every start after it). The check and the write hold one
  lock, so callers racing to replace it all read the one value written.
  """
  # `path` is a secret's own file under `<data>/secrets`, named by the MC, never input.
  # sobelow_skip ["Traversal.FileModule"]
  def replace_empty(path, value) do
    :global.trans(
      {{__MODULE__, path}, self()},
      fn ->
        case File.read(path) do
          {:ok, ""} ->
            tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"

            with :ok <- File.write(tmp, value, [:exclusive]),
                 :ok <- File.chmod(tmp, 0o600),
                 :ok <- File.rename(tmp, path) do
              :ok
            else
              error ->
                File.rm(tmp)
                error
            end

          _ ->
            :ok
        end
      end,
      [node()]
    )
  end

  @doc "Deletes a secret, whether or not it was there or could be removed."
  def delete(name) do
    _ = remove(name)
    :ok
  end

  @doc "Deletes a secret: `:ok` once it is gone (or was never there), else `{:error, reason}`."
  def remove(name) do
    case File.rm(path(name)) do
      {:error, :enoent} -> :ok
      result -> result
    end
  end

  @doc "Deletes every secret whose name starts with `prefix`."
  def delete_prefixed(prefix) do
    for file <- Path.wildcard(Path.join(dir(), prefix <> "*.bin")), do: File.rm(file)
    :ok
  end

  @doc "The names of the secrets that start with `prefix`."
  def names(prefix) do
    for file <- files(), String.starts_with?(file, prefix), Path.extname(file) == ".bin" do
      Path.basename(file, ".bin")
    end
  end

  @doc """
  Deletes what a stop left of secrets half written, for names that start with `prefix`:
  for a caller that is their one writer, before it writes any.
  """
  # `file` is a name the folder of secrets lists, never input.
  # sobelow_skip ["Traversal.FileModule"]
  def delete_unfinished(prefix) do
    for file <- files(), String.starts_with?(file, "." <> prefix), Path.extname(file) == ".tmp" do
      File.rm(Path.join(dir(), file))
    end

    :ok
  end

  defp files do
    case File.ls(dir()) do
      {:ok, files} -> files
      {:error, _} -> []
    end
  end

  defp dir, do: Path.join(HalC2.Paths.data_dir(), "secrets")
  defp path(name), do: Path.join(dir(), name <> ".bin")
end
