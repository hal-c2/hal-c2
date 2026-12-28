defmodule HalC2.Settings.TokenFiles do
  @moduledoc """
  The files of the tokens the user saved for a host: of source control
  (`HalC2.SourceControl.HostTokens`) or of devices (`HalC2.Devices.HostTokens`). The
  settings document names a token as `%{"valueRedacted" => true, "id" => id}` (`new/0`), and
  the token itself is in the secret store, in the file `path/3` gives.

  Each saved token gets a file of its own, written before the settings that name it
  (`HalC2.ProviderSecrets.with_stored/3`), and the one it replaces is deleted after they are
  in (`replacing/4`, `forget/2`). So settings only ever name a token that is there, a reader
  has the old host or the new one and never a mix, and a save that stops midway leaves at
  most a file nothing names, which the next start deletes (`sweep/1`).
  """

  require Logger

  @saved %{"valueRedacted" => true}
  @id ~r/\A[A-Za-z0-9_-]{1,64}\z/
  @prefixes %{source_control: "host-token-", device: "device-token-"}
  # What a token's file is called while the save that removes it is being written.
  @removing ".removing"

  @doc "What settings hold for a token about to be saved."
  def new, do: Map.put(@saved, "id", 9 |> :crypto.strong_rand_bytes() |> Base.url_encode64())

  @doc """
  Where the token `saved` names for `owner` is, nil for one without a file. The owner is a
  digest, as a key written by hand may be longer than a file name can be, and it is the
  entry's own, so a token copied to another host by hand reads nothing there.
  """
  def path(kind, owner, saved) do
    with %{"id" => id} when is_binary(id) <- saved,
         true <- id =~ @id do
      digest = Base.url_encode64(:crypto.hash(:sha256, owner), padding: false)
      Path.join(dir(), "#{@prefixes[kind]}#{digest}-#{id}.bin")
    else
      _ -> nil
    end
  end

  @doc "The token in `path/3`'s file, or nil when there is none."
  # A save that removes the token moves its file aside, and one that fails moves it back.
  def read(nil), do: nil
  def read(path), do: Enum.find_value([path, path <> @removing, path], &contents/1)

  # Only `path/3`'s.
  # sobelow_skip ["Traversal.FileModule"]
  defp contents(path) do
    case File.read(path) do
      {:ok, token} -> token
      _ -> nil
    end
  end

  @doc """
  Runs `fun`, which writes `next` over `current`, with the files of the tokens `next` drops
  moved aside: one that cannot be removed fails a save (`:save`) before anything is written,
  and they are put back if `fun` raises. Other writes take up what is already so, a hand
  edit for one, and go on: `forget/2` says what it could not delete.
  """
  def replacing(current, next, how, fun) do
    moved = if how == :save, do: move_aside(dropped(current, next)), else: []

    try do
      hook(:stored)
      result = fun.()
      hook(:written)
      result
    rescue
      exception ->
        put_back(moved)
        reraise exception, __STACKTRACE__
    end
  end

  @doc """
  Deletes the files of the tokens `next` dropped from `current`, once `next` is what readers
  get. One that stays is logged, and the next start tries again (`sweep/1`).
  """
  def forget(current, next) do
    hook(:published)
    for path <- dropped(current, next), file <- [path, path <> @removing], do: delete(file)
    :ok
  end

  @doc "Deletes the token files `settings`, read from a settings file, do not name."
  def sweep(settings) do
    named = for path <- paths(settings), do: Path.basename(path)

    with {:ok, names} <- File.ls(dir()) do
      for name <- names,
          String.starts_with?(name, Map.values(@prefixes)),
          String.replace_suffix(name, @removing, "") not in named,
          do: delete(Path.join(dir(), name))
    end

    :ok
  end

  defp dir, do: Path.join(HalC2.Paths.data_dir(), "secrets")

  defp dropped(current, next), do: paths(current) -- paths(next)

  defp paths(settings),
    do: HalC2.SourceControl.HostTokens.paths(settings) ++ HalC2.Devices.HostTokens.paths(settings)

  defp move_aside(paths) do
    Enum.reduce(paths, [], fn path, moved ->
      case move(path) do
        :ok ->
          [path | moved]

        {:error, :enoent} ->
          moved

        {:error, reason} ->
          put_back(moved)
          raise File.Error, reason: reason, action: "remove the saved token", path: path
      end
    end)
  end

  # Only a file can be deleted later: a folder in its place would be moved and then stay.
  # sobelow_skip ["Traversal.FileModule"]
  defp move(path) do
    case File.lstat(path) do
      {:ok, %{type: :directory}} -> {:error, :eisdir}
      {:ok, _file} -> File.rename(path, path <> @removing)
      {:error, reason} -> {:error, reason}
    end
  end

  # One that stays aside is still read from there (`read/1`).
  # sobelow_skip ["Traversal.FileModule"]
  defp put_back(moved), do: for(path <- moved, do: File.rename(path <> @removing, path))

  # `paths/1`'s, or a name listed in the secret store.
  # sobelow_skip ["Traversal.FileModule"]
  defp delete(path) do
    with {:error, reason} when reason != :enoent <- File.rm(path),
         do: Logger.error("#{path}, an unused token, not deleted: #{:file.format_error(reason)}")
  end

  @doc false
  # Tests stop a save or look at one midway: `{module, function, args}`, called with the
  # stage.
  def hook(stage) do
    case Application.get_env(:hal_c2, :host_tokens_hook) do
      {m, f, a} -> apply(m, f, a ++ [stage])
      nil -> :ok
    end
  end
end
