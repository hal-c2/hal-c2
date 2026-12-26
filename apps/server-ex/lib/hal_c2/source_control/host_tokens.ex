defmodule HalC2.SourceControl.HostTokens do
  @moduledoc """
  The tokens the user saved for source control hosts, kept in settings as
  `sourceControlHosts`: host => `%{"provider", "token"}`, for Bitbucket with the
  `"email"` its API tokens sign in with. A token is one of

    * `%{"valueRedacted" => true}`: saved. The token itself is in the secret store
      (`HalC2.ProviderSecrets.store/1`), never in the settings document;
    * `%{"secret" => reference}`: read from a secret provider
      (`HalC2.SecretProviders`), which is not itself a secret;
    * `%{"value" => token}`: only in what a client sends, to save a new one.

  A write names the hosts it changes and leaves the others out (`written/2`), so a
  client saves one host without knowing what the rest hold.

  A saved token is used for its own host only, and instead of every other login for it
  (`fetch/2`). One that cannot be read is an error that names its secret provider: the
  host's command-line tool or the MC's environment may be signed in as somebody else.
  Agents get none of these tokens.
  """

  alias HalC2.{SecretProviders, SecretResolver}
  alias HalC2.SourceControl.EnvTokens

  @key "sourceControlHosts"
  @providers %{"github" => "GitHub", "bitbucket" => "Bitbucket"}
  @bitbucket "bitbucket.org"
  @saved %{"valueRedacted" => true}

  @plain_host ~r/\A[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?(?::\d{1,5})?\z/
  # What an HTTP header, and Bitbucket's `email:token`, can carry.
  @token ~r/\A[\x21-\x7e]{1,4096}\z/
  @email ~r/\A[^\s:@]+@[^\s:@]+\z/

  @type credential :: %{token: String.t(), email: String.t() | nil}

  @doc "The settings key the hosts are under."
  def key, do: @key

  @doc """
  The credential saved for `provider`'s `host`: `:none` when there is none, so the host's
  other sign-ins count, or `{:error, message}` when there is one that cannot be read, and
  then none of them does.
  """
  @spec fetch(String.t(), String.t()) :: {:ok, credential} | :none | {:error, String.t()}
  def fetch(provider, host) do
    settings = settings()
    wanted = canonical(host)

    settings
    |> entries(provider)
    |> Enum.filter(fn {key, _entry} -> canonical(key) == wanted end)
    # A key as a client saves it comes before one spelled another way by hand.
    |> Enum.min_by(fn {key, _entry} -> {key != wanted, key} end, fn -> nil end)
    |> case do
      nil -> :none
      {key, entry} -> read(key, entry, settings)
    end
  end

  @doc "The hosts of `provider` with a token or a reference to one, readable or not."
  @spec hosts(String.t()) :: [String.t()]
  def hosts(provider) do
    for({key, %{"token" => %{}}} <- entries(settings(), provider), do: canonical(key))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp entries(settings, provider) do
    for {key, %{"provider" => ^provider} = entry} <- map(settings[@key]),
        String.downcase(key) =~ @plain_host,
        do: {key, entry}
  end

  defp read(key, %{"token" => %{"secret" => ref}} = entry, settings) do
    label = SecretProviders.label(settings, ref["provider"])

    case SecretResolver.status(ref, settings) do
      {:ok, token} ->
        checked(token, entry, "The token for #{key} from the secret provider \"#{label}\"")

      {:error, message} ->
        {:error, message}

      _reading ->
        {:error,
         "The secret provider \"#{label}\" has not given the token for #{key} yet. " <>
           "Try again in a moment."}
    end
  end

  # `path/1` is a digest in a fixed name under the data directory's secrets.
  # sobelow_skip ["Traversal.FileModule"]
  defp read(key, %{"token" => %{} = _saved} = entry, _settings) do
    case File.read(path(key)) do
      {:ok, token} ->
        checked(token, entry, "The saved token for #{key}")

      _ ->
        {:error, "The saved token for #{key} could not be read. Save it again in Settings."}
    end
  end

  defp read(_key, _entry, _settings), do: :none

  defp checked(token, entry, what) do
    token = String.trim(token)

    if token =~ @token,
      do: {:ok, %{token: token, email: email(entry)}},
      else: {:error, "#{what} is not one a request can carry. Save it again in Settings."}
  end

  defp email(%{"email" => email}) when is_binary(email), do: if(email =~ @email, do: email)
  defp email(_entry), do: nil

  # GitHub's own servers share a sign-in, as gh has it: every address under github.com is
  # github.com, and every one under a tenancy of ghe.com that tenancy. Bitbucket Cloud's do
  # too.
  defp canonical(host) do
    host = EnvTokens.host_key(host)

    cond do
      String.ends_with?(host, ".github.com") -> "github.com"
      # Its SSH address is `altssh.bitbucket.org`.
      String.ends_with?(host, ".bitbucket.org") -> @bitbucket
      match = Regex.run(~r/([^.]+\.ghe\.com)\z/, host) -> List.last(match)
      true -> host
    end
  end

  @doc """
  The settings a client's `settings` ask for over `stored`. What a write leaves out is
  unchanged and `null` removes: a host, or one field of it, such as its token. So saving
  one host's token names that host alone, and a client that does not know this setting
  does not lose it.
  """
  def written(settings, stored) do
    held = map(stored[@key])

    case settings do
      %{@key => %{} = sent} ->
        put(settings, Enum.reduce(sent, held, &write/2))

      %{@key => sent} when not is_nil(sent) ->
        # `validate/2` refuses it.
        settings

      _ ->
        put(settings, held)
    end
  end

  defp write({host, nil}, hosts), do: Map.delete(hosts, host)

  defp write({host, %{} = sent}, hosts) do
    entry =
      hosts[host] |> map() |> Map.merge(sent) |> Map.reject(fn {_field, v} -> is_nil(v) end)

    Map.put(hosts, host, entry)
  end

  defp write({host, sent}, hosts), do: Map.put(hosts, host, sent)

  defp put(settings, hosts) when hosts == %{}, do: Map.delete(settings, @key)
  defp put(settings, hosts), do: Map.put(settings, @key, hosts)

  @doc """
  What makes the hosts a write changes unusable, or `:ok`. `next` is as `written/2` makes
  it. A message never holds the token. The references themselves are
  `HalC2.SecretProviders.validate/2`'s to check.
  """
  @spec validate(map, map) :: :ok | {:error, String.t()}
  def validate(next, current) do
    case next[@key] || %{} do
      %{} = hosts ->
        held = map(current[@key])

        hosts
        |> Enum.sort()
        |> Enum.find_value(:ok, fn {host, entry} ->
          message = held[host] != entry && invalid(host, entry, held[host])
          message && {:error, message}
        end)

      _ ->
        {:error, "The source control hosts are not a list of hosts."}
    end
  end

  defp invalid(host, %{"provider" => provider} = entry, held)
       when is_map_key(@providers, provider) do
    name = @providers[provider]
    email = entry["email"]

    cond do
      not (canonical(host) =~ @plain_host) ->
        "\"#{host}\" is not a host name, like github.com."

      canonical(host) != host ->
        "Save the token for #{host} under \"#{canonical(host)}\"."

      # gh talks plain http to it.
      host == "github.localhost" or String.ends_with?(host, ".github.localhost") ->
        "A token cannot be saved for #{host}: it is not reached over https."

      provider == "bitbucket" != (host == @bitbucket) ->
        "#{host} is not a #{name} host a token can be saved for."

      email != nil and not (is_binary(email) and email =~ @email) ->
        "The email for #{host} is not an email address."

      true ->
        invalid_token(host, entry, held)
    end
  end

  defp invalid(host, _entry, _held),
    do:
      "This MC cannot save a token for #{host} yet: it can for " <>
        "#{@providers |> Map.values() |> Enum.sort() |> Enum.join(" and ")} hosts."

  defp invalid_token(host, entry, held) do
    case entry["token"] do
      nil ->
        nil

      %{"secret" => ref} ->
        if not SecretProviders.reference?(ref),
          do: "The token for #{host} does not say which secret to read."

      %{"value" => value} when is_binary(value) and value != "" ->
        if String.trim(value) != "" and not (String.trim(value) =~ @token),
          do: "The token for #{host} has a space or another character no token has."

      %{"valueRedacted" => true} ->
        if not match?(%{"token" => @saved}, held) or held["provider"] != entry["provider"],
          do: "No token is saved for #{host}. Enter it again."

      %{"value" => ""} ->
        nil

      _ ->
        "The token for #{host} is not one this MC can read."
    end
  end

  @doc """
  The settings to store for `next`, given the stored `current`, whether they differ from
  `next`, and the secret-file changes they call for: a token written out is moved to the
  secret store, and one that is gone, or is read from a secret provider now, is forgotten.
  Forgetting one changes no settings, so a file its host was taken out of by hand is not
  written again. A host of a provider this MC does not know stays as it is written.
  """
  def seal(next, current) do
    case next[@key] do
      %{} = hosts ->
        {sealed, pending} =
          Enum.reduce(hosts, {%{}, %{}}, fn {host, entry}, {sealed, pending} ->
            {entry, change} = seal_entry(entry)
            {Map.put(sealed, host, entry), queue(pending, host, change)}
          end)

        gone = Map.keys(map(current[@key])) -- Map.keys(hosts)
        pending = Enum.reduce(gone, pending, &queue(&2, &1, :forget))
        {Map.put(next, @key, sealed), sealed != hosts, pending}

      _ ->
        pending =
          current[@key] |> map() |> Map.keys() |> Enum.reduce(%{}, &queue(&2, &1, :forget))

        {next, false, pending}
    end
  end

  defp queue(pending, _host, :keep), do: pending
  defp queue(pending, host, {:save, token}), do: Map.put(pending, path(host), token)

  defp queue(pending, host, :forget) do
    if File.exists?(path(host)), do: Map.put(pending, path(host), nil), else: pending
  end

  defp seal_entry(%{"provider" => provider} = entry) when is_map_key(@providers, provider) do
    case entry["token"] do
      %{"secret" => %{"provider" => provider, "reference" => reference} = ref} ->
        if SecretProviders.reference?(ref),
          do:
            {Map.put(entry, "token", %{
               "secret" => %{"provider" => provider, "reference" => reference}
             }), :forget},
          else: unusable(entry)

      %{"value" => token} when is_binary(token) and token != "" ->
        seal_token(entry, token)

      %{"valueRedacted" => true} ->
        {Map.put(entry, "token", @saved), :keep}

      %{"value" => ""} ->
        {Map.delete(entry, "token"), :forget}

      # Written into the file by hand.
      token when is_binary(token) ->
        seal_token(entry, token)

      token when token in [nil, %{}] ->
        {Map.delete(entry, "token"), :forget}

      _ ->
        unusable(entry)
    end
  end

  defp seal_entry(entry), do: {entry, :keep}

  defp seal_token(entry, token) do
    case String.trim(token) do
      "" -> {Map.delete(entry, "token"), :forget}
      token -> {Map.put(entry, "token", @saved), {:save, token}}
    end
  end

  # A token by hand that is neither kind may hold a secret, so it does not stay in the
  # document; the host says its token cannot be read rather than going without one.
  defp unusable(entry), do: {Map.put(entry, "token", @saved), :forget}

  @doc """
  The settings a client reads: of a host, whether its token is saved or which secret it
  is read from. Of a host this MC does not know only the provider is shown; the client's
  next write leaves the rest as it is (`written/2`).
  """
  def client_view(settings) do
    case settings do
      %{@key => %{} = hosts} ->
        shown =
          for {host, %{"provider" => provider} = entry} when is_binary(provider) <- hosts,
              # Written by hand: a blank one would make the client refuse every setting.
              String.trim(host) != "" and String.trim(provider) != "",
              into: %{},
              do: {host, shown(entry)}

        Map.put(settings, @key, shown)

      _ ->
        Map.delete(settings, @key)
    end
  end

  defp shown(%{"provider" => provider} = entry) when is_map_key(@providers, provider) do
    email = if email = email(entry), do: %{"email" => email}, else: %{}

    token =
      case entry["token"] do
        nil ->
          %{}

        %{"secret" => ref} ->
          %{"token" => %{"secret" => Map.take(ref, ["provider", "reference"])}}

        _ ->
          %{"token" => @saved}
      end

    %{"provider" => provider} |> Map.merge(email) |> Map.merge(token)
  end

  defp shown(%{"provider" => provider}), do: %{"provider" => provider}

  @doc "The secret references the hosts hold, as `{{:source_control, host}, reference}`."
  def references(settings) do
    for {host, %{"provider" => provider, "token" => %{"secret" => ref}}} <- map(settings[@key]),
        is_map_key(@providers, provider),
        SecretProviders.reference?(ref),
        do: {{:source_control, host}, ref}
  end

  defp settings do
    HalC2.Settings.settings() || %{}
  catch
    :exit, _ -> %{}
  end

  # A digest, as a key written by hand may be longer than a file name can be.
  defp path(host) do
    name = "host-token-#{Base.url_encode64(:crypto.hash(:sha256, host), padding: false)}.bin"
    Path.join([HalC2.Paths.data_dir(), "secrets", name])
  end

  defp map(%{} = value), do: value
  defp map(_value), do: %{}
end
