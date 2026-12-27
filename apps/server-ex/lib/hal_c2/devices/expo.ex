defmodule HalC2.Devices.Expo do
  @moduledoc """
  Whom the MC is signed in to Expo as for an EAS Simulator host: the token saved for the
  host, else `EXPO_TOKEN`, else the machine's `eas login` session.

  The first of them that is there is the one used. When it cannot be read, or Expo refuses
  it, the sign-in fails: another login would run cloud sessions on another account.
  """

  alias HalC2.Devices.HostTokens
  alias HalC2.SourceControl.Http

  @kind "easDeviceHosts"
  @credential ~r/\A[\x21-\x7e]+\z/
  @query """
  query HalC2ExpoViewer { meActor { __typename ... on UserActor { username } \
  ... on Robot { firstName } accounts { name appsPaginated(first: 100) { \
  edges { node { id fullName } } } } } }
  """

  @doc """
  The credential for EAS host `id` and where it came from (`"settings"`, `"env"` or
  `"eas-login"`), with the header that carries it to Expo.
  """
  @spec sign_in(String.t(), map) ::
          {:ok, %{source: String.t(), header: {String.t(), String.t()}}} | {:error, String.t()}
  def sign_in(id, settings), do: credential(HostTokens.token(@kind, id, settings))

  defp credential({:ok, token}),
    do: usable("settings", "The access token of this host", {"authorization", "Bearer "}, token)

  defp credential({:error, message}), do: {:error, message}

  defp credential(:none) do
    env = present(System.get_env("EXPO_TOKEN"))

    cond do
      env ->
        usable("env", "EXPO_TOKEN", {"authorization", "Bearer "}, env)

      session = login_session() ->
        usable("eas-login", "The eas login session", {"expo-session", ""}, session)

      true ->
        {:error,
         "There is no Expo sign-in on this machine: save an access token for this host, " <>
           "set EXPO_TOKEN, or run `eas login`."}
    end
  end

  defp usable(source, name, {header, prefix}, credential) do
    if credential =~ @credential,
      do: {:ok, %{source: source, header: {header, prefix <> credential}}},
      else: {:error, "#{name} is not a usable Expo credential. Replace it."}
  end

  # Where the Expo and EAS CLIs keep their sign-in.
  # sobelow_skip ["Traversal.FileModule"]
  defp login_session do
    with {:ok, text} <- File.read(Path.join([HalC2.Paths.user_home(), ".expo", "state.json"])),
         {:ok, %{"auth" => %{"sessionSecret" => secret}}} <- JSON.decode(text) do
      present(secret)
    else
      _ -> nil
    end
  end

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      value -> value
    end
  end

  defp present(_value), do: nil

  @doc """
  `device.easAccount`: whom Expo says the host's credential is, and the apps it can run.
  `accessToken` is one the user has typed and not saved.
  """
  def account(input) do
    credential =
      case present(input["accessToken"]) do
        nil -> sign_in(to_string(input["hostId"]), HalC2.Settings.settings())
        token -> credential({:ok, token})
      end

    with {:ok, %{source: source, header: header}} <- credential,
         {:ok, actor} <- viewer(header) do
      {:ok,
       %{
         "signedInAs" => actor["username"] || actor["firstName"] || actor["__typename"],
         "credentialSource" => source,
         "apps" =>
           for(
             account <- actor["accounts"] || [],
             %{"node" => app} <- get_in(account, ["appsPaginated", "edges"]) || [],
             do: Map.take(app, ["id", "fullName"])
           )
       }}
    else
      {:error, reason} ->
        {:error, %{"_tag" => "DeviceEasAccountError", "reason" => reason, "message" => reason}}
    end
  end

  # Expo's own words are left out: they can repeat what was sent.
  defp viewer(header) do
    case Http.request(:post, url(), [header], body: %{"query" => @query}) do
      {:ok, 200, _headers, body} ->
        case JSON.decode(body) do
          {:ok, %{"errors" => [_ | _]}} ->
            {:error, "Expo refused the account check."}

          {:ok, %{"data" => %{"meActor" => %{} = actor}}} ->
            {:ok, actor}

          {:ok, %{"data" => %{"meActor" => nil}}} ->
            {:error, "Expo says no account is signed in."}

          _ ->
            {:error, "Expo sent an answer HAL-C2 could not read."}
        end

      {:ok, status, _headers, _body} when status in [401, 403] ->
        {:error, "Expo rejected the credential (HTTP #{status})."}

      {:ok, status, _headers, _body} ->
        {:error, "Expo answered the account check with HTTP #{status}."}

      {:error, _reason} ->
        {:error, "Expo could not be reached."}
    end
  end

  defp url, do: Application.get_env(:hal_c2, :expo_graphql_url, "https://api.expo.dev/graphql")
end
