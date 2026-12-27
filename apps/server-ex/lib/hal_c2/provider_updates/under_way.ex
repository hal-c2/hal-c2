defmodule HalC2.ProviderUpdates.UnderWay do
  @moduledoc """
  The provider updates that are queued or running, kept on disk so that an MC that stops
  in the middle of one says so when it starts again (`HalC2.ProviderUpdates.start_cut_off/0`).

  A file names the instance and when its update started. It holds no command and none of
  what one printed: an update is never run again from it.
  """

  @doc "Keeps that `instance`'s update is under way since `started`, nil while it is queued."
  @spec keep(String.t(), String.t() | nil) :: :ok
  # The path is the MC's own state directory and an encoded instance id.
  # sobelow_skip ["Traversal.FileModule"]
  def keep(instance, started) do
    saved = JSON.encode!(%{"instanceId" => instance, "startedAt" => started})

    # One that cannot be written is only missed at the next start.
    with :ok <- File.mkdir_p(dir()),
         do: HalC2.Paths.write_replace(path(instance), saved, 0o600)

    :ok
  end

  @doc "Forgets `instance`'s update: it ended."
  @spec forget(String.t()) :: :ok
  # The path is the MC's own state directory and an encoded instance id.
  # sobelow_skip ["Traversal.FileModule"]
  def forget(instance) do
    File.rm(path(instance))
    :ok
  end

  @doc "Each instance whose update is kept, and when it started. A file that cannot be read is dropped."
  @spec all() :: [{String.t(), String.t() | nil}]
  # The names are read from the MC's own state directory.
  # sobelow_skip ["Traversal.FileModule"]
  def all do
    names =
      case File.ls(dir()) do
        {:ok, names} -> names
        _ -> []
      end

    Enum.flat_map(names, fn name ->
      file = Path.join(dir(), name)

      with {:ok, text} <- File.read(file),
           {:ok, %{"instanceId" => instance, "startedAt" => started}}
           when is_binary(instance) and (is_binary(started) or is_nil(started)) <-
             JSON.decode(text),
           true <- path(instance) == file do
        [{instance, started}]
      else
        _ ->
          File.rm(file)
          []
      end
    end)
  end

  defp dir, do: Path.join(HalC2.Paths.state_dir(), "provider-updates")
  defp path(id), do: Path.join(dir(), Base.url_encode64(id, padding: false) <> ".json")
end
