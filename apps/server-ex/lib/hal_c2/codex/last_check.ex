defmodule HalC2.Codex.LastCheck do
  @moduledoc """
  The last check each Codex instance passed, kept on disk so an MC that restarts lists
  Codex as it last found it until its first check is done (`HalC2.Codex.Provider`).

  A file holds the version that ran, when, the models it listed, and a digest of the
  settings it ran with, so a check made with other settings is not used. It holds no account and no variable of
  the instance; the digest leaves the values of secret variables out. Only a passed check
  is kept: a failed one forgets it, as what a failing CLI prints could hold anything.
  """

  @doc "Keeps that `id`, run as `runs_with/1` says, passed a check on `version` listing `models`."
  @spec keep(String.t(), integer, String.t() | nil, [map] | nil) :: :ok
  # The path is the MC's own cache directory and an encoded instance id.
  # sobelow_skip ["Traversal.FileModule"]
  def keep(id, runs_with, version, models) do
    saved = %{
      "runsWith" => runs_with,
      "version" => version,
      "models" => models,
      "checkedAt" => HalC2.Orchestration.Entities.now()
    }

    # A cache: one that cannot be written is only missed at the next restart.
    with :ok <- File.mkdir_p(dir()),
         do: HalC2.Paths.write_replace(path(id), JSON.encode!(saved), 0o600)

    :ok
  end

  @doc """
  The last check `id` passed with the settings it has now, or nil. Its `"models"` are nil
  when it kept none, as one an older MC wrote did not.
  """
  @spec read(String.t()) :: %{String.t() => term} | nil
  # The path is the MC's own cache directory and an encoded instance id.
  # sobelow_skip ["Traversal.FileModule"]
  def read(id) do
    with {:ok, text} <- File.read(path(id)),
         {:ok, %{"runsWith" => runs_with, "version" => version, "checkedAt" => at} = saved}
         when is_binary(at) and (is_binary(version) or is_nil(version)) <- JSON.decode(text),
         true <- runs_with == runs_with(id) do
      Map.put(saved, "models", models(saved["models"]))
    else
      _ -> nil
    end
  end

  defp models([_ | _] = models),
    do: if(Enum.all?(models, &match?(%{"slug" => s} when is_binary(s), &1)), do: models)

  defp models(_none), do: nil

  @doc "Forgets the check kept for `id`."
  @spec forget(String.t()) :: :ok
  # The path is the MC's own cache directory and an encoded instance id.
  # sobelow_skip ["Traversal.FileModule"]
  def forget(id) do
    File.rm(path(id))
    :ok
  end

  @doc "Forgets the checks kept for instances that are not among `ids`."
  @spec forget_others([String.t()]) :: :ok
  # The names are read from the MC's own cache directory.
  # sobelow_skip ["Traversal.FileModule"]
  def forget_others(ids) do
    kept = Enum.map(ids, &Path.basename(path(&1)))

    with {:ok, names} <- File.ls(dir()),
         do: for(name <- names -- kept, do: File.rm(Path.join(dir(), name)))

    :ok
  end

  @doc "A digest of the settings that decide what `id` runs, its secrets left out."
  @spec runs_with(String.t()) :: integer
  def runs_with(id) do
    settings = HalC2.Settings.settings()

    variables =
      case get_in(settings, ["providerInstances", id]) do
        %{"environment" => [_ | _] = rows} ->
          for %{"name" => name} = row <- rows, do: {name, !row["sensitive"] && row["value"]}

        _ ->
          []
      end

    config =
      for key <- ~w(binaryPath homePath shadowHomePath launchArgs),
          do: HalC2.Settings.instance_setting(id, key)

    :erlang.phash2({config, variables})
  end

  defp dir, do: Path.join(HalC2.Paths.cache_dir(), "codex-checks")
  defp path(id), do: Path.join(dir(), Base.url_encode64(id, padding: false) <> ".json")
end
