defmodule HalC2.Mcp.Connectors do
  @moduledoc """
  The MCP servers the user configured once on this MC ("connectors"), given to
  every agent session beside HAL-C2's own `hal-c2` server (`HalC2.Mcp`), each
  adapter in its native shape. The list lives in the settings document under
  `mcpConnectors`; a project turns one off for its own threads by listing its
  id in its `disabledMcpConnectors` override.

  A connector is a stdio server (`command`, `args`, `env`) or an HTTP server
  (`url`, `headers`). An env or header entry the user marked sensitive keeps
  its value in the secret store (`seal/2`, `store/2` and `undo/2`, run by
  `HalC2.Settings` on every write): the document a client reads carries
  `"valueRedacted": true` and no value, and sending a redacted entry back
  means "keep what is stored".

  Connectors join a session when it starts, so an edit applies to sessions
  started after it. A thread kept to a plugin's tools (`HalC2.Mcp.kept_to/1`)
  and a sandboxed review get none: their agents were never offered anything
  but their own server. The name `hal-c2` is reserved, and the first
  connector of a name wins, so a connector can never shadow HAL-C2's server
  or another connector.

  A running plugin may contribute servers of its own beside them
  (`HalC2.Plugins.Extension`'s `mcp_servers/1`), with ids
  `plugin:<pluginId>:<name>` a project turns off as it does a connector. A
  trusted project's own `.mcp.json` servers (`HalC2.Mcp.ProjectConfig`) come
  last, with ids `project:<name>` and their `source`, so the user's connectors
  and plugins' servers win a name.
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
  The user's connectors of `settings` followed by `project` (plugins' servers and
  a trusted project's own, `HalC2.Mcp.ProjectConfig.connectors/3`), as
  `enabled/1` gives a session them: the user's win a name, and a project server is
  never marked sensitive, so it reads nothing from the secret store.
  """
  def with_project(settings, project) when is_map(settings) and is_list(project),
    do: enabled(Map.put(settings, "mcpConnectors", connectors(settings) ++ project))

  @doc """
  The connectors for the agent of `thread_id`: its project's view of the
  settings, then what running plugins contribute (`HalC2.Plugins.mcp_servers/3`),
  then the trusted project's `.mcp.json` servers unless `project: false` (for a
  provider that reads that file itself), and none for a thread kept to a
  plugin's tools, while the settings service is
  not there to read, or when the thread itself cannot be read (its project's
  turned-off connectors must not leak through).
  """
  def for_thread(thread_id, opts \\ []) do
    cond do
      Process.whereis(HalC2.Settings) == nil -> []
      HalC2.Mcp.kept_to(thread_id) != nil -> []
      true -> for_project(thread_id, project(thread_id), Keyword.get(opts, :project, true))
    end
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  # The user's connectors first, then the servers running plugins contribute for
  # the thread (`HalC2.Plugins.mcp_servers/3`), so a user connector of a name wins
  # and a project's `disabledMcpConnectors` turns either off.
  defp for_project(thread_id, {:ok, project_id, cwd}, project?) do
    settings = HalC2.Settings.for_project(project_id)
    plugins = HalC2.Plugins.mcp_servers(thread_id, project_id, cwd)
    own = if project?, do: HalC2.Mcp.ProjectConfig.connectors(project_id, cwd), else: []
    with_project(settings, plugins ++ own)
  end

  defp for_project(_thread_id, :unreadable, _project?), do: []

  # The thread's project and working directory (its worktree, else its project's
  # root) from its own stream. A thread whose stream cannot be read (streams down
  # or restarting, the thread not there) gets no connectors rather than the
  # environment's, which may hold ones its project turned off.
  defp project(thread_id) do
    case HalC2.Streams.get(thread_id, "thread", thread_id) do
      %{} = thread ->
        project_id = thread["projectId"]
        {:ok, project_id, thread["worktreePath"] || root(project_id)}

      _ ->
        :unreadable
    end
  rescue
    _ -> :unreadable
  catch
    :exit, _ -> :unreadable
  end

  defp root(project_id) when is_binary(project_id) do
    case HalC2.Shell.row(node(), project_id) do
      {"project", row} -> row["workspaceRoot"]
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  defp root(_project_id), do: nil

  defp connectors(settings) do
    case settings["mcpConnectors"] do
      list when is_list(list) -> Enum.filter(list, &is_map/1)
      _ -> []
    end
  end

  @doc """
  Whether `url` is one an HTTP connector can be given: `http://` or `https://`.
  Any other is dropped from a session, so a project's `.mcp.json` reports it
  (`HalC2.Mcp.ProjectConfig`).
  """
  def http_url?(url) when is_binary(url), do: String.starts_with?(url, ["http://", "https://"])
  def http_url?(_url), do: false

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
      |> source(connector["source"])
    else
      _ -> nil
    end
  end

  defp normalize(_connector), do: nil

  # Where a connector came from when it is not the user's: a project's file.
  defp source(connector, source) when is_binary(source), do: Map.put(connector, :source, source)
  defp source(connector, _source), do: connector

  defp transport(%{"transport" => "http", "url" => url}) when is_binary(url) do
    if http_url?(url), do: {:ok, {:http, url}}, else: :error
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
  The settings to store for `next`, given the stored `current`, and the secret
  changes that go with it (`%{secret name => value | nil}`, nil forgetting
  it), which the stored document alone cannot show. A sensitive env/header
  value moves to the secret store and leaves
  `%{"value" => "", "valueRedacted" => true}` behind, a redacted entry keeps
  what is stored (or says so when nothing is), and a value made plain,
  emptied or dropped forgets its secret. A sensitive value of an entry or
  connector that cannot be sealed (no id, no name) is dropped, never kept
  in the document.

  Nothing is written: the caller applies the changes with `store/2` around
  its own write of the document, so a failed write can put them back.
  """
  def seal(next, current) when is_map(next) and is_map(current) do
    {sealed, {secrets, kept}} =
      Enum.map_reduce(connectors(next), {%{}, MapSet.new()}, fn connector, acc ->
        seal_connector(connector, acc)
      end)

    secrets =
      for %{"id" => id} = connector <- connectors(current),
          is_binary(id) and id != "",
          kind <- @kinds,
          %{"name" => name, "sensitive" => true} <- entries(connector, kind),
          not MapSet.member?(kept, {id, kind, name}),
          reduce: secrets do
        secrets -> forget(secrets, id, kind, name)
      end

    settings =
      if is_list(next["mcpConnectors"]),
        do: Map.put(next, "mcpConnectors", sealed),
        else: next

    {settings, secrets}
  end

  def seal(next, _current), do: {next, %{}}

  @doc """
  Applies `seal/2`'s secret changes to `secrets` (the secret store) and returns
  what they replaced, for `undo/2`. A change that fails undoes the ones before
  it and raises.
  """
  def store(changes, secrets \\ HalC2.Secrets) do
    Enum.reduce(changes, %{}, fn {name, value}, replaced ->
      old = secrets.get(name)

      try do
        write(secrets, name, value)
      rescue
        error ->
          undo(replaced, secrets)
          reraise error, __STACKTRACE__
      end

      # Only a change that landed is undone: putting back the one that just failed
      # would fail again.
      Map.put(replaced, name, old)
    end)
  end

  @doc """
  Puts back what `store/2` replaced, as far as the secret store allows: one that
  cannot be put back is left, so a broken store fails the save instead of looping.
  """
  def undo(replaced, secrets \\ HalC2.Secrets) do
    for {name, value} <- replaced do
      try do
        write(secrets, name, value)
      rescue
        _ -> :error
      end
    end

    :ok
  end

  defp write(secrets, name, nil), do: secrets.delete(name)
  defp write(secrets, name, value), do: secrets.put(name, value)

  defp seal_connector(%{"id" => id} = connector, acc) when is_binary(id) and id != "" do
    Enum.reduce(@kinds, {connector, acc}, fn kind, {connector, acc} ->
      case kind_entries(connector, kind) do
        nil ->
          {connector, acc}

        entries ->
          {entries, acc} =
            Enum.map_reduce(entries, acc, fn entry, acc -> seal_entry(id, kind, entry, acc) end)

          {Map.put(connector, kind, entries), acc}
      end
    end)
  end

  # A connector without an id has nowhere to keep a secret: its sensitive
  # values are dropped rather than stored in the document.
  defp seal_connector(connector, acc) do
    connector =
      Enum.reduce(@kinds, connector, fn kind, connector ->
        case kind_entries(connector, kind) do
          nil -> connector
          entries -> Map.put(connector, kind, Enum.map(entries, &strip/1))
        end
      end)

    {connector, acc}
  end

  # A kind's entries as `entries/2` reads them for delivery, a lone map
  # included, so whatever reaches an agent went through sealing.
  defp kind_entries(connector, kind) do
    case connector[kind] do
      list when is_list(list) -> list
      %{} = entry -> [entry]
      _ -> nil
    end
  end

  defp seal_entry(id, kind, %{"name" => name, "sensitive" => true} = entry, {secrets, kept})
       when is_binary(name) and name != "" do
    kept = MapSet.put(kept, {id, kind, name})
    secret = secret(id, kind, name)

    cond do
      entry["valueRedacted"] == true ->
        if stored(secrets, secret) != nil,
          do: {redacted(entry), {secrets, kept}},
          else: {unset(entry), {forget(secrets, id, kind, name), kept}}

      is_binary(entry["value"]) and entry["value"] != "" ->
        {redacted(entry), {Map.put(secrets, secret, entry["value"]), kept}}

      true ->
        {unset(entry), {forget(secrets, id, kind, name), kept}}
    end
  end

  defp seal_entry(id, kind, %{"name" => name} = entry, {secrets, kept})
       when is_binary(name) and name != "",
       do: {Map.delete(entry, "valueRedacted"), {forget(secrets, id, kind, name), kept}}

  defp seal_entry(_id, _kind, entry, acc), do: {strip(entry), acc}

  defp strip(%{"sensitive" => true} = entry), do: unset(entry)
  defp strip(entry), do: entry

  defp redacted(entry), do: entry |> Map.put("value", "") |> Map.put("valueRedacted", true)
  defp unset(entry), do: entry |> Map.put("value", "") |> Map.delete("valueRedacted")

  # Forgets one entry's secret when there is one to forget, counting what
  # this seal already decided for it.
  defp forget(secrets, id, kind, name) do
    secret = secret(id, kind, name)
    if stored(secrets, secret) != nil, do: Map.put(secrets, secret, nil), else: secrets
  end

  defp stored(secrets, secret) do
    case secrets do
      %{^secret => value} -> value
      _ -> HalC2.Secrets.get(secret)
    end
  end

  # --- what a running session remembers -------------------------------------------

  @doc """
  `connectors` (as `enabled/1` returns them) with every env and header value
  replaced by a keyed digest of it, for a runtime that compares the
  connectors it started with against the ones a new turn would start with
  but must not keep their values: its state is snapshotted in plain to disk
  (`HalC2.Subprocess.Durable`). A changed value still changes the result,
  and an already hidden value is left as it is.
  """
  def fingerprint(connectors) when is_list(connectors), do: Enum.map(connectors, &hide/1)
  def fingerprint(_connectors), do: []

  defp hide(%{env: env, headers: headers} = connector),
    do: %{connector | env: hide_pairs(env), headers: hide_pairs(headers)}

  defp hide(connector), do: connector

  defp hide_pairs(pairs) when is_list(pairs) do
    Enum.map(pairs, fn
      {name, {:hmac, _} = digest} ->
        {name, digest}

      {name, value} when is_binary(value) ->
        {name, {:hmac, :crypto.mac(:hmac, :sha256, key(), value)}}

      {name, _value} ->
        {name, {:hmac, nil}}
    end)
  end

  defp hide_pairs(_pairs), do: []

  # The digest key, kept in the secret store so a fingerprint taken before an
  # MC restart still matches the same values after it. Without a store to
  # keep it in, one for this boot: a mismatch only restarts a session.
  @key "mcp-fingerprint-key"
  defp key do
    home = HalC2.Paths.data_dir()

    case :persistent_term.get({__MODULE__, :key, home}, nil) do
      nil ->
        key = load_key()
        :persistent_term.put({__MODULE__, :key, home}, key)
        key

      key ->
        key
    end
  end

  defp load_key do
    HalC2.Secrets.create(@key, :crypto.strong_rand_bytes(32))

    case HalC2.Secrets.get(@key) do
      <<_::binary-size(32)>> = key -> key
      _ -> :crypto.strong_rand_bytes(32)
    end
  rescue
    _ -> :crypto.strong_rand_bytes(32)
  end

  # The secret store's name for one entry's value: url-safe base64 keeps a
  # user's id or variable name inside one file name.
  defp secret(id, kind, name) do
    encode = &Base.url_encode64(&1, padding: false)
    "mcp-connector-#{encode.(id)}-#{kind}-#{encode.(name)}"
  end
end
