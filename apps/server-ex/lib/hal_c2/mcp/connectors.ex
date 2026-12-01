defmodule HalC2.Mcp.Connectors do
  @moduledoc """
  The MCP servers the user configured once on this MC ("connectors"), given to
  every agent session beside HAL-C2's own `hal-c2` server (`HalC2.Mcp`), each
  adapter in its native shape. The list lives in the settings document under
  `mcpConnectors`; a project turns one off for its own threads by listing its
  id in its `disabledMcpConnectors` override.

  A connector is a stdio server (`command`, `args`, `env`) or an HTTP server
  (`url`, `headers`). An env or header entry the user marked sensitive keeps
  its value in the secret store (`seal/2`, run by `HalC2.Settings` on every
  write, like `HalC2.ProviderSecrets`): the document a client reads carries
  `"valueRedacted": true` and no value, and sending a redacted entry back
  means "keep what is stored".

  Connectors join a session when it starts, so an edit applies to sessions
  started after it. A thread kept to a plugin's tools (`HalC2.Mcp.kept_to/1`)
  and a sandboxed review get none: their agents were never offered anything
  but their own server. The name `hal-c2` is reserved, and the first
  connector of a name wins, so a connector can never shadow HAL-C2's server
  or another connector.
  """

  @kinds ~w(env headers)
  @name ~r/^[A-Za-z0-9][A-Za-z0-9._-]*$/

  # --- the list a session gets -------------------------------------------------

  @doc """
  The enabled connectors of `settings` (a settings document, resolved for a
  project with `HalC2.Settings.for_project/1` where a project's
  `disabledMcpConnectors` should apply), normalized and with sealed values
  read back: `[%{id, name, transport, ...}]` with `env`/`headers` as
  `{name, value}` pairs. A malformed or reserved connector is skipped, never
  half-built.
  """
  def enabled(settings) when is_map(settings) do
    disabled = MapSet.new(List.wrap(settings["disabledMcpConnectors"]))

    settings
    |> connectors()
    |> Enum.reject(&(&1["enabled"] == false or MapSet.member?(disabled, &1["id"])))
    |> Enum.flat_map(&List.wrap(normalize(&1)))
    |> Enum.uniq_by(& &1.name)
  end

  def enabled(_settings), do: []

  @doc """
  The connectors for the agent of `thread_id`: its project's view of the
  settings, and none for a thread kept to a plugin's tools or while the
  settings service is not there to read.
  """
  def for_thread(thread_id) do
    cond do
      Process.whereis(HalC2.Settings) == nil -> []
      HalC2.Mcp.kept_to(thread_id) != nil -> []
      true -> enabled(HalC2.Settings.for_project(project(thread_id)))
    end
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  # The thread's project from its own stream, as `HalC2.Mcp` reads it: the
  # sidebar row lands a moment after the thread's first run can start, and a
  # thread that cannot be read falls back to the environment's settings.
  defp project(thread_id) do
    if Process.whereis(HalC2.Streams.Registry) do
      case HalC2.Streams.get(thread_id, "thread", thread_id) do
        %{} = thread -> thread["projectId"]
        _ -> nil
      end
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp connectors(settings) do
    case settings["mcpConnectors"] do
      list when is_list(list) -> Enum.filter(list, &is_map/1)
      _ -> []
    end
  end

  defp normalize(%{"id" => id, "name" => name} = connector)
       when is_binary(id) and is_binary(name) do
    name = String.trim(name)

    with true <- id != "" and name != "hal-c2" and Regex.match?(@name, name),
         {:ok, transport} <- transport(connector) do
      %{
        id: id,
        name: name,
        transport: transport,
        env: pairs(connector, id, "env"),
        headers: pairs(connector, id, "headers")
      }
    else
      _ -> nil
    end
  end

  defp normalize(_connector), do: nil

  defp transport(%{"transport" => "http", "url" => url}) when is_binary(url) do
    if String.starts_with?(url, ["http://", "https://"]),
      do: {:ok, {:http, url}},
      else: :error
  end

  defp transport(connector) do
    case connector["command"] do
      command when is_binary(command) and command != "" ->
        args = connector["args"] |> List.wrap() |> Enum.filter(&is_binary/1)
        {:ok, {:stdio, command, args}}

      _ ->
        :error
    end
  end

  # One kind's entries as `{name, value}` pairs, sealed values read back and
  # the last of a name winning, as an environment would take them.
  defp pairs(connector, id, kind) do
    connector
    |> entries(kind)
    |> Map.new(fn %{"name" => name} = entry -> {name, value(id, kind, entry)} end)
    |> Enum.sort()
  end

  defp entries(connector, kind) do
    connector
    |> Map.get(kind)
    |> List.wrap()
    |> Enum.filter(&(is_map(&1) and is_binary(&1["name"]) and &1["name"] != ""))
  end

  defp value(id, kind, %{"name" => name, "sensitive" => true, "valueRedacted" => true}),
    do: HalC2.Secrets.get(secret(id, kind, name)) || ""

  defp value(_id, _kind, %{"value" => value}) when is_binary(value), do: value
  defp value(_id, _kind, _entry), do: ""

  # --- provider shapes ----------------------------------------------------------

  @doc "Claude's `mcp_set_servers` map for `connectors`."
  def claude(connectors) do
    Map.new(connectors, fn connector ->
      config =
        case connector.transport do
          {:http, url} ->
            %{"type" => "http", "url" => url, "headers" => Map.new(connector.headers)}

          {:stdio, command, args} ->
            %{
              "type" => "stdio",
              "command" => command,
              "args" => args,
              "env" => Map.new(connector.env)
            }
        end

      {connector.name, config}
    end)
  end

  @doc "Codex's `mcp_servers` config for `connectors`."
  def codex(connectors) do
    Map.new(connectors, fn connector ->
      config =
        case connector.transport do
          {:http, url} ->
            %{"url" => url, "http_headers" => Map.new(connector.headers)}

          {:stdio, command, args} ->
            %{"command" => command, "args" => args, "env" => Map.new(connector.env)}
        end

      {connector.name, config}
    end)
  end

  @doc """
  Muse's `mcpServers` config for `connectors`. Only HTTP connectors: the
  shape Muse takes a stdio server in is not one this MC knows yet, and an
  optional server it refused would fail the run no worse than guessing.
  """
  def muse(connectors) do
    for %{transport: {:http, url}} = connector <- connectors, into: %{} do
      {connector.name,
       %{
         "transport" => "streamableHttp",
         "mode" => "optional",
         "url" => url,
         "headers" => Map.new(connector.headers)
       }}
    end
  end

  @doc """
  An ACP session's `mcpServers` for `connectors`: stdio is ACP's baseline,
  and an HTTP connector goes only to an agent that advertises HTTP MCP
  servers (`capabilities`), as HAL-C2's own server does.
  """
  def acp(connectors, capabilities) do
    http? = get_in(capabilities || %{}, ["mcpCapabilities", "http"]) == true

    Enum.flat_map(connectors, fn connector ->
      case connector.transport do
        {:stdio, command, args} ->
          [
            %{
              "name" => connector.name,
              "command" => command,
              "args" => args,
              "env" =>
                Enum.map(connector.env, fn {name, value} ->
                  %{"name" => name, "value" => value}
                end)
            }
          ]

        {:http, url} ->
          if http?,
            do: [
              %{
                "type" => "http",
                "name" => connector.name,
                "url" => url,
                "headers" =>
                  Enum.map(connector.headers, fn {name, value} ->
                    %{"name" => name, "value" => value}
                  end)
              }
            ],
            else: []
      end
    end)
  end

  # --- sealing -------------------------------------------------------------------

  @doc """
  The settings to store for `next`, given the stored `current`, and whether a
  secret changed (which the stored document alone cannot show): a sensitive
  env/header value moves to the secret store and leaves
  `%{"value" => "", "valueRedacted" => true}` behind, a redacted entry keeps
  what is stored (or says so when nothing is), and a value made plain,
  emptied or dropped forgets its secret.
  """
  def seal(next, current) when is_map(next) and is_map(current) do
    {sealed, {changed, kept}} =
      Enum.map_reduce(connectors(next), {false, MapSet.new()}, fn connector, acc ->
        seal_connector(connector, acc)
      end)

    changed =
      for %{"id" => id} = connector <- connectors(current),
          kind <- @kinds,
          %{"name" => name, "sensitive" => true} <- entries(connector, kind),
          not MapSet.member?(kept, {id, kind, name}),
          reduce: changed do
        changed -> forget(id, kind, name) or changed
      end

    settings =
      if is_list(next["mcpConnectors"]),
        do: Map.put(next, "mcpConnectors", sealed),
        else: next

    {settings, changed}
  end

  def seal(next, _current), do: {next, false}

  defp seal_connector(%{"id" => id} = connector, acc) when is_binary(id) and id != "" do
    Enum.reduce(@kinds, {connector, acc}, fn kind, {connector, acc} ->
      if is_list(connector[kind]) do
        {entries, acc} =
          Enum.map_reduce(connector[kind], acc, fn entry, acc ->
            seal_entry(id, kind, entry, acc)
          end)

        {Map.put(connector, kind, entries), acc}
      else
        {connector, acc}
      end
    end)
  end

  defp seal_connector(connector, acc), do: {connector, acc}

  defp seal_entry(id, kind, %{"name" => name, "sensitive" => true} = entry, {changed, kept})
       when is_binary(name) do
    kept = MapSet.put(kept, {id, kind, name})

    cond do
      entry["valueRedacted"] == true ->
        if HalC2.Secrets.get(secret(id, kind, name)) != nil,
          do: {redacted(entry), {changed, kept}},
          else: {unset(entry), {forget(id, kind, name) or changed, kept}}

      is_binary(entry["value"]) and entry["value"] != "" ->
        HalC2.Secrets.put(secret(id, kind, name), entry["value"])
        {redacted(entry), {true, kept}}

      true ->
        {unset(entry), {forget(id, kind, name) or changed, kept}}
    end
  end

  defp seal_entry(id, kind, %{"name" => name} = entry, {changed, kept}) when is_binary(name),
    do: {Map.delete(entry, "valueRedacted"), {forget(id, kind, name) or changed, kept}}

  defp seal_entry(_id, _kind, entry, acc), do: {entry, acc}

  defp redacted(entry), do: entry |> Map.put("value", "") |> Map.put("valueRedacted", true)
  defp unset(entry), do: entry |> Map.put("value", "") |> Map.delete("valueRedacted")

  defp forget(id, kind, name) do
    secret = secret(id, kind, name)
    existed = HalC2.Secrets.get(secret) != nil
    HalC2.Secrets.delete(secret)
    existed
  end

  # The secret store's name for one entry's value: url-safe base64 keeps a
  # user's id or variable name inside one file name.
  defp secret(id, kind, name) do
    encode = &Base.url_encode64(&1, padding: false)
    "mcp-connector-#{encode.(id)}-#{kind}-#{encode.(name)}"
  end
end
