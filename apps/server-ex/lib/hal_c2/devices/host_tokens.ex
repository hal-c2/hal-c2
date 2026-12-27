defmodule HalC2.Devices.HostTokens do
  @moduledoc """
  The device hosts that take a token, kept in settings by host id: `easDeviceHosts`
  (`%{"label", "accessToken", "maxSessionMinutes", "idleMinutes", "maxConcurrentSessions"}`,
  with an optional `"appId"`) and `simlockDeviceHosts` (`%{"label", "gatewayUrl",
  "agentToken", "maxLeases", "maxLeaseMinutes"}`).

  A token is kept as `HalC2.SourceControl.HostTokens` keeps one: saved in a file of its own
  (`HalC2.Settings.TokenFiles`), `%{"secret" => reference}`, or `%{"value" => token}` in what
  a client sends. A write names the hosts it changes and leaves the others out.

  A Simlock token is only for the gateway it was saved for: its file goes by the gateway's
  origin too, and a write that gives the pool another origin drops the token it had. One
  that is saved or referred to and cannot be read is an error (`token/4`), never no token:
  without it the host would go on with whichever other login the machine has.
  """

  alias HalC2.{SecretProviders, SecretResolver}
  alias HalC2.Settings.TokenFiles

  @saved %{"valueRedacted" => true}
  # What an HTTP header can carry.
  @token ~r/\A[\x21-\x7e]{1,4096}\z/
  @id ~r/\A[A-Za-z0-9_-]{1,64}\z/

  # Each kind's token field and limits: `{lowest, highest, default}`.
  @kinds %{
    "easDeviceHosts" => %{
      token: "accessToken",
      name: "access token",
      limits: %{
        "maxSessionMinutes" => {1, 115, 30},
        "idleMinutes" => {1, 60, 10},
        "maxConcurrentSessions" => {1, 20, 2}
      }
    },
    "simlockDeviceHosts" => %{
      token: "agentToken",
      name: "agent token",
      limits: %{"maxLeases" => {1, 20, 2}, "maxLeaseMinutes" => {5, 240, 60}}
    }
  }

  @type kind :: String.t()

  @doc "The settings keys the hosts are under."
  def keys, do: Map.keys(@kinds)

  @doc """
  The usable hosts of `kind`, by id, with their limits filled in. One written by hand that
  a client could not save is left out.
  """
  @spec hosts(kind, map) :: %{String.t() => map}
  def hosts(kind, settings) do
    for {id, %{} = host} <- map(settings[kind]),
        invalid_host(kind, id, host) == nil,
        into: %{},
        do: {id, defaults(kind, host)}
  end

  defp defaults(kind, host) do
    for {field, {_, _, default}} <- @kinds[kind].limits, reduce: host do
      host -> Map.put_new(host, field, default)
    end
  end

  @doc """
  The gateway a pool's URL names, as its origin, or nil: with or without the path its
  agent-device front is at.
  """
  def gateway(url) when is_binary(url) do
    with [_, origin] <-
           Regex.run(~r{\A(https?://[^\s/?#@]+)(?:/v1/agent-device)?/*\z}i, String.trim(url)),
         %URI{host: host, scheme: scheme, port: port} when host not in [nil, ""] <-
           URI.parse(origin) do
      URI.to_string(%URI{scheme: scheme, host: String.downcase(host), port: port})
    else
      _ -> nil
    end
  end

  def gateway(_url), do: nil

  @doc """
  The token saved for host `id`: `:none` when there is none, so what the machine is signed
  in with counts, or `{:error, message}` when there is one that cannot be read, and then
  nothing else does. `:fresh` reads a reference from its secret provider again.
  """
  @spec token(kind, String.t(), map, :held | :fresh) ::
          {:ok, String.t()} | :none | {:error, String.t()}
  def token(kind, id, settings, read \\ :held) do
    host = map(map(settings[kind])[id])

    case host[@kinds[kind].token] do
      nil -> :none
      %{"secret" => ref} -> from_provider(ref, settings, read)
      saved -> kind |> path(id, host, saved) |> TokenFiles.read() |> checked()
    end
  end

  defp from_provider(ref, settings, :fresh) do
    with true <- SecretProviders.reference?(ref),
         {:ok, _changed} <- SecretResolver.check(ref) do
      from_provider(ref, settings, :held)
    else
      false -> checked(nil)
      {:error, message} -> {:error, message}
    end
  end

  defp from_provider(ref, settings, :held) do
    case SecretResolver.status(ref, settings) do
      {:ok, token} ->
        checked(token)

      {:error, message} ->
        {:error, message}

      _reading ->
        {:error,
         "The secret provider \"#{SecretProviders.label(settings, ref["provider"])}\" has not " <>
           "given the token yet. Try again in a moment."}
    end
  end

  defp checked(token) do
    token = String.trim(token || "")

    if token =~ @token,
      do: {:ok, token},
      else: {:error, "The saved token could not be read. Save it again in Settings."}
  end

  @doc """
  The settings a client's `settings` ask for over `stored`: what a write leaves out is
  unchanged and `null` removes, a host or one field of it.
  """
  def written(settings, stored), do: Enum.reduce(keys(), settings, &written(&1, &2, stored))

  defp written(kind, settings, stored) do
    held = map(stored[kind])

    case settings do
      %{^kind => %{} = sent} -> put(settings, kind, Enum.reduce(sent, held, &write(kind, &1, &2)))
      # `validate/2` refuses it.
      %{^kind => sent} when not is_nil(sent) -> settings
      _ -> put(settings, kind, held)
    end
  end

  defp write(_kind, {id, nil}, hosts), do: Map.delete(hosts, id)

  defp write(kind, {id, %{} = sent}, hosts) do
    held = map(hosts[id])
    field = @kinds[kind].token

    moved? =
      held["gatewayUrl"] != nil and
        gateway(sent["gatewayUrl"] || held["gatewayUrl"]) != gateway(held["gatewayUrl"])

    entry = held |> Map.merge(sent) |> Map.reject(fn {_field, value} -> is_nil(value) end)

    entry =
      cond do
        # Sent back as it was read, or not at all: the token of the gateway it had.
        moved? and entry[field] in [held[field], @saved] ->
          Map.delete(entry, field)

        # "As it is saved", which a client says without the file's id.
        entry[field] == @saved and match?(@saved, held[field]) ->
          Map.put(entry, field, held[field])

        true ->
          entry
      end

    Map.put(hosts, id, entry)
  end

  defp write(_kind, {id, sent}, hosts), do: Map.put(hosts, id, sent)

  defp put(settings, kind, hosts) when hosts == %{}, do: Map.delete(settings, kind)
  defp put(settings, kind, hosts), do: Map.put(settings, kind, hosts)

  @doc """
  What makes the hosts a write changes unusable, or `:ok`. `next` is as `written/2` makes
  it. A message never holds a token.
  """
  @spec validate(map, map) :: :ok | {:error, String.t()}
  def validate(next, current) do
    Enum.find_value(keys(), :ok, fn kind ->
      case next[kind] || %{} do
        %{} = hosts ->
          held = map(current[kind])

          hosts
          |> Enum.sort()
          |> Enum.find_value(fn {id, host} ->
            message = held[id] != host && invalid(kind, id, host, held[id], next)
            message && {:error, message}
          end)

        _ ->
          {:error, "The device hosts are not a list of hosts."}
      end
    end)
  end

  defp invalid(kind, id, host, held, settings) do
    invalid_host(kind, id, host) || taken(kind, id, settings) ||
      invalid_token(kind, host, map(held))
  end

  defp invalid_host(kind, id, %{} = host) do
    cond do
      not (id =~ @id) or id == "local" ->
        "A device host's id is letters, digits, dashes and underscores, and not \"local\"."

      not is_binary(host["label"]) or String.trim(host["label"]) == "" ->
        "A device host needs a name."

      kind == "simlockDeviceHosts" and gateway(host["gatewayUrl"]) == nil ->
        "The gateway URL of #{host["label"]} is not one like https://pool.example."

      true ->
        invalid_limits(kind, host)
    end
  end

  defp invalid_host(_kind, _id, _host), do: "A device host is not a set of fields."

  defp invalid_limits(kind, host) do
    out_of_range =
      Enum.find_value(@kinds[kind].limits, fn {field, {low, high, default}} ->
        value = Map.get(host, field, default)

        if not is_integer(value) or value < low or value > high,
          do: "#{field} of #{host["label"]} must be a number from #{low} to #{high}."
      end)

    limits = defaults(kind, host)

    cond do
      out_of_range -> out_of_range
      kind != "easDeviceHosts" or limits["idleMinutes"] < limits["maxSessionMinutes"] -> nil
      true -> "Idle minutes must be smaller than session minutes."
    end
  end

  # Threads name the device's host by its id alone.
  defp taken(kind, id, settings) do
    own = get_in(settings, ["plugins", "devices", "settings", "deviceHosts"])
    ssh = own || settings["deviceHosts"] || []
    others = for other <- keys() -- [kind], do: is_map_key(map(settings[other]), id)

    if true in others or Enum.any?(ssh, &(is_map(&1) and &1["id"] == id)),
      do: "Device host ids must be unique."
  end

  defp invalid_token(kind, host, held) do
    %{token: field, name: name} = @kinds[kind]

    case host[field] do
      nil ->
        nil

      %{"secret" => ref} ->
        if not SecretProviders.reference?(ref),
          do: "The #{name} of #{host["label"]} does not say which secret to read."

      %{"value" => value} when is_binary(value) ->
        if String.trim(value) != "" and not (String.trim(value) =~ @token),
          do: "The #{name} of #{host["label"]} has a space or another character no token has."

      %{"valueRedacted" => true} = saved ->
        if held[field] != saved,
          do: "No #{name} is saved for #{host["label"]}. Enter it again."

      _ ->
        "The #{name} of #{host["label"]} is not one this MC can read."
    end
  end

  @doc """
  The settings to store for `next`, whether they differ from it, and the files to write
  first (`HalC2.ProviderSecrets.with_stored/3`).
  """
  def seal(next) do
    for kind <- keys(), is_map(next[kind]), reduce: {next, false, %{}} do
      {settings, changed?, files} ->
        {hosts, files} =
          Enum.reduce(next[kind], {%{}, files}, fn {id, host}, {hosts, files} ->
            {host, token} = seal_host(host, @kinds[kind].token)
            path = token && path(kind, id, host, host[@kinds[kind].token])
            {Map.put(hosts, id, host), if(path, do: Map.put(files, path, token), else: files)}
          end)

        {Map.put(settings, kind, hosts), changed? or hosts != next[kind], files}
    end
  end

  # The host to store, and the token to write to its file, or nil. A token by hand that is
  # of no kind may hold a secret, so it does not stay in the document; the host then says
  # its token cannot be read.
  defp seal_host(%{} = host, field) do
    case host[field] do
      %{"value" => token} when is_binary(token) ->
        seal_token(host, field, token)

      token when is_binary(token) ->
        seal_token(host, field, token)

      token when token in [nil, %{}] ->
        {Map.delete(host, field), nil}

      %{"secret" => ref} ->
        {Map.put(
           host,
           field,
           if(SecretProviders.reference?(ref),
             do: %{"secret" => Map.take(ref, ["provider", "reference"])},
             else: @saved
           )
         ), nil}

      saved when is_map(saved) ->
        {Map.put(host, field, Map.merge(@saved, Map.take(saved, ["id"]))), nil}

      _ ->
        {Map.put(host, field, @saved), nil}
    end
  end

  defp seal_host(host, _field), do: {host, nil}

  defp seal_token(host, field, token) do
    case String.trim(token) do
      "" -> {Map.delete(host, field), nil}
      token -> {Map.put(host, field, TokenFiles.new()), token}
    end
  end

  @doc "The files of the tokens `settings` name."
  def paths(settings) do
    for {kind, %{token: field}} <- @kinds,
        {id, %{^field => %{"valueRedacted" => true} = saved} = host} <- map(settings[kind]),
        path = path(kind, id, host, saved),
        path != nil,
        do: path
  end

  defp path("simlockDeviceHosts", id, host, saved),
    do: TokenFiles.path(:device, "simlock:#{id}:#{gateway(host["gatewayUrl"])}", saved)

  defp path(_eas, id, _host, saved), do: TokenFiles.path(:device, "eas:" <> id, saved)

  @doc """
  The settings a client reads: of a host's token, whether one is saved or which secret it
  is read from. Only the fields this MC knows, as one it does not may hold a secret.
  """
  def client_view(settings) do
    for {kind, %{token: field, limits: limits}} <- @kinds,
        is_map_key(settings, kind),
        reduce: settings do
      settings ->
        shown =
          for {id, %{"label" => label} = host} when is_binary(label) <- map(settings[kind]),
              into: %{} do
            host = Map.take(host, ["label", "gatewayUrl", "appId", field | Map.keys(limits)])
            {id, Map.replace_lazy(host, field, &shown/1)}
          end

        put(settings, kind, shown)
    end
  end

  defp shown(%{"secret" => ref}), do: %{"secret" => Map.take(map(ref), ["provider", "reference"])}
  defp shown(_saved), do: @saved

  @doc "The secret references the hosts hold, as `{{:device, id}, reference}`."
  def references(settings) do
    for {kind, %{token: field}} <- @kinds,
        {id, %{^field => %{"secret" => ref}}} <- map(settings[kind]),
        SecretProviders.reference?(ref),
        do: {{:device, id}, ref}
  end

  defp map(%{} = value), do: value
  defp map(_value), do: %{}
end
