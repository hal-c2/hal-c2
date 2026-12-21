defmodule HalC2.Acp.Antigravity.ClientFiles do
  @moduledoc """
  Workspace file access Antigravity asks for through the ACP client `fs`
  capability, ported from upstream T3 Code's `AntigravityClientFiles.ts`
  (pingdotgg/t3code#2829). The agent gates each write behind
  `session/request_permission`, so only path containment is checked here:
  a path must stay, once its links resolve, in the session's workspace or
  among HAL-C2's attachments (where a message's files are saved), unless
  `attachments: false` is passed (untrusted review sandboxes).
  """

  @max_bytes 8 * 1024 * 1024

  @doc """
  `fs/read_text_file` for `cwd`: the file's text, or one range of its lines
  (`line` is 1-based, `limit` a line count). Reads may also reach HAL-C2's
  attachments unless `attachments: false` is passed; writes may not.
  """
  def read(cwd, params, opts \\ [])

  def read(cwd, %{"path" => requested} = params, opts) when is_binary(requested) do
    roots =
      if Keyword.get(opts, :attachments, true),
        do: [cwd, HalC2.Attachments.dir()],
        else: [cwd]

    with {:ok, path} <- resolve(cwd, requested, roots),
         {:ok, text} <- read_file(path, requested) do
      {:ok, %{"content" => lines(text, params["line"], params["limit"])}}
    end
  end

  def read(_cwd, _params, _opts),
    do: {:error, %{"code" => -32602, "message" => "fs/read_text_file needs a path"}}

  @doc """
  `fs/write_text_file` for `cwd`: parent folders are made as needed, one at a
  time below the checked path, and a new file is created only where nothing
  (not even a dangling link) stands yet.
  """
  def write(cwd, %{"path" => requested, "content" => content})
      when is_binary(requested) and is_binary(content) do
    with {:ok, path} <- resolve(cwd, requested, [cwd]) do
      dir = Path.dirname(path)

      # The folders are re-read once made, so a link swapped in after the check
      # is refused rather than written through (`HalC2.Paths.canonical/1` of a
      # path with no links in it is the path itself).
      with :ok <- make_dirs(dir),
           ^dir <- HalC2.Paths.canonical(dir),
           :ok <- write_file(path, content) do
        {:ok, %{}}
      else
        _ -> refuse("Could not write '#{requested}'.")
      end
    end
  end

  def write(_cwd, _params),
    do: {:error, %{"code" => -32602, "message" => "fs/write_text_file needs a path and content"}}

  # A relative path is read against the workspace. Every link along the path is
  # followed and each `..` leaves what the parts before it resolved to, as the
  # system reads it; past the first part that does not exist yet the rest is
  # read as written, and resolved once more in case a `..` there leads back
  # into folders that exist (`new/../link/file`), as making the folders would.
  # So a link out of the workspace cannot carry a file out of it, however deep
  # under the link it sits, and neither can a link to a place not made yet.
  defp resolve(cwd, requested, roots) do
    absolute =
      if Path.type(requested) == :absolute, do: requested, else: Path.join(cwd, requested)

    real =
      with first when is_binary(first) <- HalC2.Paths.canonical(absolute),
           do: HalC2.Paths.canonical(first)

    if real && Enum.any?(roots, &inside?(real, &1)),
      do: {:ok, real},
      else: refuse("Path '#{requested}' is outside the session workspace.")
  end

  # `dir` holds no links (it is a resolved path), so each folder missing from it
  # is made in place, and one that appeared meanwhile must be a folder, not a link.
  defp make_dirs(dir) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory}} ->
        :ok

      {:error, :enoent} ->
        with :ok <- make_dirs(Path.dirname(dir)), do: make_dir(dir)

      _ ->
        :error
    end
  end

  defp make_dir(dir) do
    case :file.make_dir(dir) do
      {:error, :eexist} -> if match?({:ok, %{type: :directory}}, File.lstat(dir)), do: :ok
      other -> other
    end
  end

  # A new file is opened exclusively, which no link at its place can redirect.
  # `path` is the resolved one `resolve/3` found inside the workspace.
  # sobelow_skip ["Traversal.FileModule"]
  defp write_file(path, content) do
    case File.lstat(path) do
      {:error, :enoent} -> File.write(path, content, [:exclusive])
      {:ok, %File.Stat{type: :regular}} -> File.write(path, content)
      _ -> :error
    end
  end

  defp inside?(real, root) do
    case HalC2.Paths.real(root) do
      {:ok, root} -> real == root or String.starts_with?(real, root <> "/")
      _ -> false
    end
  end

  defp read_file(path, requested) do
    case File.stat(path) do
      {:error, :enoent} ->
        refuse("File '#{requested}' not found.")

      {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_bytes ->
        case File.read(path) do
          {:ok, text} ->
            if String.valid?(text),
              do: {:ok, text},
              else:
                refuse(
                  "File '#{requested}' is not a readable text file under #{@max_bytes} bytes."
                )

          _ ->
            refuse("Could not read '#{requested}'.")
        end

      {:ok, %File.Stat{}} ->
        refuse("File '#{requested}' is not a readable text file under #{@max_bytes} bytes.")

      _ ->
        refuse("Could not read '#{requested}'.")
    end
  end

  defp lines(text, line, limit) when is_integer(line) or is_integer(limit) do
    text
    |> String.split("\n")
    |> Enum.drop(max((line || 1) - 1, 0))
    |> then(&if(is_integer(limit) and limit >= 0, do: Enum.take(&1, limit), else: &1))
    |> Enum.join("\n")
  end

  defp lines(text, _line, _limit), do: text

  defp refuse(message), do: {:error, %{"code" => -32002, "message" => message}}
end
