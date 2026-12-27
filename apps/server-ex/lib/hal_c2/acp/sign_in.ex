defmodule HalC2.Acp.SignIn do
  @moduledoc """
  What HAL-C2 remembers of the sign-ins of ACP Registry agents.

  An agent that opens a session may still be signed out, so only a sign-in the user
  finished here (`HalC2.ProviderAuth`) shows an instance as signed in. `confirm/2` keeps
  that on disk, so it still shows after a restart, before the agent is started again.

  The record holds that a sign-in was confirmed and a digest of what it was made with
  (`made_with/1`): the agent, the command that runs it, the instance's variables and the
  folders an agent may keep its login in. An instance those no longer describe is not
  signed in; one set back to what it was is again. The method its threads sign in with
  has no part in it: the agent keeps one login, whichever method made it. The digest is
  keyed, as a short variable's plain hash could be guessed back. A record that is missing,
  damaged, or another version's reads as not signed in.

  `methods/2` keeps an agent's sign-in methods for as long as the MC runs, so opening
  sign-in again does not start the agent to ask the same version once more.
  """

  require Logger

  @version 1

  # The MC's own key for telling values apart without keeping them, which
  # `HalC2.Mcp.Connectors` made; `@purpose` keeps these digests apart from its.
  @key "mcp-fingerprint-key"
  @purpose "acp-sign-in"

  # Where an agent may keep its login, when the instance does not say.
  @folders ~w(HOME XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME APPDATA LOCALAPPDATA)

  @doc """
  A digest of what a sign-in of registry instance `id` is made with now, or nil for an
  instance of another driver and when the MC's key cannot be read.
  """
  @spec made_with(String.t()) :: String.t() | nil
  def made_with(id) do
    if instance = registry_instance(id), do: digest(id, instance)
  end

  defp registry_instance(id) do
    case HalC2.Settings.settings()["providerInstances"][id] do
      %{"driver" => "acpRegistry"} = instance -> instance
      _ -> nil
    end
  end

  defp digest(id, instance) do
    config = if is_map(instance["config"]), do: instance["config"], else: %{}
    env = Map.new(HalC2.ProviderSecrets.environment(id, instance))

    parts = {
      @purpose,
      id,
      for(key <- ~w(agentId commandPath distribution), do: set(config[key])),
      Enum.sort(env),
      for(name <- @folders, do: env[name] || System.get_env(name))
    }

    with {:ok, key} <- key() do
      :crypto.mac(:hmac, :sha256, key, :erlang.term_to_binary(parts, [:deterministic]))
      |> Base.encode64(padding: false)
    end
  end

  # A setting cleared in a client is saved empty.
  defp set(value), do: if(value != "", do: value)

  defp key do
    case HalC2.Secrets.get_or_create(@key, fn -> :crypto.strong_rand_bytes(32) end) do
      <<_::binary-size(32)>> = key -> {:ok, key}
      _ -> nil
    end
  rescue
    error in File.Error ->
      Logger.warning("ACP sign-ins are not remembered: #{Exception.message(error)}")
      nil
  end

  @doc """
  Remembers that the user signed instance `id` in, with what `made_with/1` said as that
  sign-in started. Nothing is kept for nil.
  """
  @spec confirm(String.t(), String.t() | nil) :: :ok
  def confirm(_id, nil), do: :ok

  # The path is the MC's own data directory and an encoded instance id.
  # sobelow_skip ["Traversal.FileModule"]
  def confirm(id, made_with) do
    path = path(id)
    record = JSON.encode!(%{"version" => @version, "madeWith" => made_with})

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- HalC2.Paths.write_replace(path, record, 0o600) do
      :ok
    else
      {:error, reason} ->
        Logger.warning("could not remember the sign-in of #{id}: #{inspect(reason)}")
    end
  end

  @doc "Whether the user signed instance `id` in with what it is set to now."
  @spec confirmed?(String.t()) :: boolean
  def confirmed?(id) do
    case read(id) do
      nil -> false
      made_with -> made_with == made_with(id)
    end
  end

  @doc "Forgets the sign-in remembered for instance `id`."
  @spec forget(String.t()) :: :ok
  # The path is the MC's own data directory and an encoded instance id.
  # sobelow_skip ["Traversal.FileModule"]
  def forget(id) do
    case File.rm(path(id)) do
      {:error, reason} when reason != :enoent ->
        Logger.warning("could not forget the sign-in of #{id}: #{inspect(reason)}")

      _ ->
        :ok
    end
  end

  @doc """
  Forgets the sign-ins of every instance that shares instance `id`'s login
  (`HalC2.Acp.Auth.login_key/1`), once that login is gone.
  """
  @spec forget_login(String.t()) :: :ok
  def forget_login(id) do
    login = HalC2.Acp.Auth.login_key(id)

    for other <- HalC2.Acp.instances(),
        HalC2.Acp.driver(other) == "acpRegistry",
        HalC2.Acp.Auth.login_key(other) == login,
        do: forget(other)

    :ok
  end

  @doc """
  The sign-in methods `read` gave for the version of the agent instance `id` runs, or
  `read.()` when none are kept: it failed, the instance or the version changed since, or
  an executable override runs, which can change at any time.
  """
  @spec methods(String.t(), (-> {:ok, [map]} | {:error, term})) :: {:ok, [map]} | {:error, term}
  def methods(id, read) do
    key = {__MODULE__, :methods, id}
    runs = runs(id)

    case :persistent_term.get(key, nil) do
      {^runs, methods} when runs != nil ->
        {:ok, methods}

      _ ->
        result = read.()

        # A version published meanwhile may be the one that answered.
        with {:ok, methods} when runs != nil <- result,
             ^runs <- runs(id),
             do: HalC2.PersistentTerm.put(key, {runs, methods})

        result
    end
  end

  @doc "Forgets the methods kept for instance `id`: the agent was found to have others."
  @spec forget_methods(String.t()) :: :ok
  def forget_methods(id) do
    :persistent_term.erase({__MODULE__, :methods, id})
    :ok
  end

  # What instance `id` runs, or nil when that is no known version of an agent.
  defp runs(id) do
    with %{"config" => %{"agentId" => agent} = config} <- registry_instance(id),
         true <- config["commandPath"] in [nil, ""],
         %{version: version} <- HalC2.Acp.Catalog.describe(agent),
         made_with when is_binary(made_with) <- made_with(id) do
      {version, made_with}
    else
      _ -> nil
    end
  end

  # The path is the MC's own data directory and an encoded instance id.
  # sobelow_skip ["Traversal.FileModule"]
  defp read(id) do
    with {:ok, text} <- File.read(path(id)),
         {:ok, %{"version" => @version, "madeWith" => made_with}} when is_binary(made_with) <-
           JSON.decode(text) do
      made_with
    else
      _ -> nil
    end
  end

  defp path(id),
    do:
      Path.join([
        HalC2.Paths.data_dir(),
        "provider-auth",
        "acp-sign-in-" <> Base.url_encode64(id, padding: false) <> ".json"
      ])
end
