defmodule HalC2Plugins.CliProxyApi.OAuth do
  @moduledoc "OAuth provider discovery and the state of one proxy-managed sign-in."

  @providers [
    %{"id" => "claude", "label" => "Claude", "flow" => "redirect"},
    %{"id" => "codex", "label" => "Codex", "flow" => "redirect"},
    %{"id" => "antigravity", "label" => "Antigravity", "flow" => "redirect"},
    %{"id" => "devin", "label" => "Devin", "flow" => "redirect"},
    %{"id" => "kimi", "label" => "Kimi", "flow" => "device"},
    %{"id" => "kimi-ai", "label" => "Kimi AI", "flow" => "device"},
    %{"id" => "xai", "label" => "xAI", "flow" => "device"},
    %{"id" => "meta", "label" => "Meta / Muse", "flow" => "device"}
  ]

  def providers, do: @providers

  def merge(dynamic) do
    known = MapSet.new(@providers, & &1["id"])
    @providers ++ Enum.reject(dynamic, &MapSet.member?(known, &1["id"]))
  end

  def provider(id, dynamic \\ []), do: Enum.find(merge(dynamic), &(&1["id"] == id))

  def start(id, body, dynamic \\ [])

  def start(id, body, dynamic) when is_map(body) do
    with %{} = provider <- provider(id, dynamic),
         state when is_binary(state) and state != "" <- body["state"],
         url when is_binary(url) and url != "" <- body["url"] do
      flow = if body["flow"] in ["redirect", "device"], do: body["flow"], else: provider["flow"]

      {:ok,
       %{
         "provider" => id,
         "label" => provider["label"],
         "flow" => flow,
         "userCode" => body["user_code"] || body["userCode"],
         "expiresIn" => body["expires_in"] || body["expiresIn"],
         "url" => url,
         "state" => state,
         "status" => "wait",
         "error" => nil
       }}
    else
      _ -> {:error, "The proxy did not start a sign-in: #{inspect(body)}"}
    end
  end

  def start(id, body, _dynamic),
    do: {:error, "The proxy did not start a sign-in for #{id}: #{inspect(body)}"}

  def update(%{"status" => "wait"}, %{"status" => "ok"}), do: {:complete, nil}

  def update(%{"status" => "wait"} = session, %{"status" => "error"} = body),
    do:
      {:error,
       %{session | "status" => "error", "error" => body["error"] || "The sign-in failed."}}

  def update(%{"status" => "wait"} = session, _body), do: {:waiting, session}
  def update(session, _body), do: {:waiting, session}

  def query(input) do
    [provider: input["provider"]]
    |> put(:name, input["name"])
    |> put(:auth_index, input["authIndex"] || input["auth_index"])
  end

  defp put(query, key, value) when is_binary(value) and value != "",
    do: query ++ [{key, value}]

  defp put(query, key, value) when is_integer(value),
    do: query ++ [{key, value}]

  defp put(query, _key, _value), do: query

  def discover(%{"providers" => providers}) when is_list(providers), do: entries(providers)

  def discover(%{"plugins" => plugins}) when is_list(plugins) do
    plugins
    |> Enum.flat_map(fn
      %{} = plugin ->
        case plugin["oauthProviders"] || plugin["oauth_providers"] || plugin["oauth"] do
          list when is_list(list) -> list
          _ -> []
        end

      _ ->
        []
    end)
    |> entries()
  end

  def discover(providers) when is_list(providers), do: entries(providers)
  def discover(_body), do: []

  defp entries(entries) when is_list(entries) do
    for %{} = entry <- entries,
        id = entry["id"] || entry["provider"],
        is_binary(id) and id =~ ~r/^[a-z][a-z0-9-]*$/,
        flow = entry["flow"] || entry["oauthFlow"] || "redirect",
        flow in ["redirect", "device"] do
      label = if is_binary(entry["label"]) and entry["label"] != "", do: entry["label"], else: id
      %{"id" => id, "label" => label, "flow" => flow}
    end
  end
end
