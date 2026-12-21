defmodule HalC2.Acp.SavedModels do
  @moduledoc """
  The models an OpenCode instance last listed, kept on disk so an MC that restarts
  while OpenCode is still starting still offers them: a cold OpenCode answers its
  first read with no models yet (upstream #33640). `HalC2.Acp` hands each OpenCode
  read's list to `keep/3`, which saves a list with models in it and answers an empty
  one with the saved list, until a read lists models again. A list belongs to the
  server it came from (the instance's `serverUrl`, nil for its own local OpenCode),
  so an instance pointed elsewhere is never offered the other server's models.
  `delete/1` forgets the list of an instance that is gone.
  """

  @doc """
  What a read that listed `listed` offers for instance `id` on `server`: `:listed`
  (saved, when it holds models), or `{:saved, models}` when it listed none and an
  earlier read on the same server saved some.
  """
  @spec keep(String.t(), String.t() | nil, [map]) :: :listed | {:saved, [map]}
  def keep(id, server, []) do
    case read(id) do
      %{"server" => ^server, "models" => [_ | _] = models} -> {:saved, models}
      _ -> :listed
    end
  end

  def keep(id, server, listed) when is_list(listed) do
    saved = %{"server" => server, "models" => listed}
    if read(id) != saved, do: write(id, saved)
    :listed
  end

  @doc "Forgets the list saved for instance `id`."
  @spec delete(String.t()) :: :ok
  # The path is the MC's own cache directory and an encoded instance id.
  # sobelow_skip ["Traversal.FileModule"]
  def delete(id) do
    File.rm(path(id))
    :ok
  end

  # The path is the MC's own cache directory and an encoded instance id.
  # sobelow_skip ["Traversal.FileModule"]
  defp read(id) do
    with {:ok, text} <- File.read(path(id)),
         {:ok, %{"models" => models} = saved} when is_list(models) <- JSON.decode(text) do
      saved
    else
      _ -> nil
    end
  end

  # A cache: a list that cannot be written is listed again by the next read.
  # The path is the MC's own cache directory and an encoded instance id.
  # sobelow_skip ["Traversal.FileModule"]
  defp write(id, saved) do
    path = path(id)

    with :ok <- File.mkdir_p(Path.dirname(path)),
         do: HalC2.Paths.write_replace(path, JSON.encode!(saved), 0o600)

    :ok
  end

  defp path(id),
    do:
      Path.join([
        HalC2.Paths.cache_dir(),
        "provider-models",
        Base.url_encode64(id, padding: false) <> ".json"
      ])
end
