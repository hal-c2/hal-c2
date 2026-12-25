defmodule HalC2.Mcp.ProjectConfig do
  @moduledoc """
  A project's own MCP servers, from the `.mcp.json` at its checkout (the thread's
  worktree, else the project root), offered to its agents as connectors
  (`HalC2.Mcp.Connectors`) beside the user's. The file is read only while the
  project is trusted (`HalC2.Projects.trusted?/1`), when a session starts: a change
  of trust starts every provider's session again, so it is read again then, and an
  edit to the file reaches the sessions started after it.

  `.mcp.json` is the provider-neutral file (Claude Code's project scope). Claude
  reads it itself in a trusted project, so `HalC2.Mcp.Connectors.for_thread/2`
  leaves these out for Claude; every other provider has only its own project file
  (`.codex/config.toml`, `.cursor/mcp.json`, `opencode.json`), which it loads
  itself under the same trust.

  `${VAR}` and `${VAR:-default}` in a server's command, arguments, env values, URL
  and header values are expanded from the project environment alone
  (`HalC2.ProjectEnvironment.load/2`: the variables the checkout's mise, direnv or
  dotenv file declares when the project turns that on), never from the MC's own
  environment, its secret store or a connector's secrets. A variable it does not
  set and that has no default leaves its server out.

  A file that is not valid JSON or not the documented shape, a server a variable
  leaves out, and an HTTP server whose URL is not `http://` or `https://` (which a
  session would drop, `HalC2.Mcp.Connectors.http_url?/1`), is a per-project error
  (`status/2`, shown in Settings), never a crash: the well-formed servers still
  load.
  """

  require Logger

  @file_name ".mcp.json"
  @name ~r/^[A-Za-z0-9][A-Za-z0-9._-]*$/
  @bad_url "the \"url\" must start with http:// or https://"
  @status_concurrency 4
  @variable ~r/\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-([^}]*))?\}/

  @doc "The file a project's MCP servers are read from, relative to its checkout."
  def file_name, do: @file_name

  @doc """
  The servers of `project_id`'s `.mcp.json` under `cwd` as connectors in the
  settings document's shape (`"id"` is `project:<name>`, `"source"` the file), or
  none when the project is untrusted, the file is absent or unreadable, or `cwd` is
  not known. `vars` is the project environment, read only when the file uses a
  variable (`HalC2.ProjectEnvironment.load/2` by default, which reads back the
  load the session's launch made in the same turn start,
  `HalC2.ProjectEnvironment.once/1`).
  """
  def connectors(project_id, cwd, vars \\ nil)

  def connectors(project_id, cwd, vars) when is_binary(project_id) and is_binary(cwd) do
    if HalC2.Projects.trusted?(project_id) do
      case read(cwd) do
        {:ok, servers, _errors} -> expand_all(servers, project_id, cwd, vars)
        _ -> []
      end
    else
      []
    end
  end

  def connectors(_project_id, _cwd, _vars), do: []

  @doc """
  The servers of the `.mcp.json` under `dir`: `{:ok, servers, errors}`, where
  `errors` names what was left out and why; `:none` without a file; `{:error,
  message}` when it cannot be read or is no JSON object of servers.
  """
  # `dir` is a project's root or a session's working directory, and only the
  # fixed `.mcp.json` under it is read.
  # sobelow_skip ["Traversal.FileModule"]
  def read(dir) when is_binary(dir) do
    case File.read(Path.join(dir, @file_name)) do
      {:ok, text} ->
        parse(text)

      {:error, :enoent} ->
        :none

      {:error, :enotdir} ->
        :none

      {:error, reason} ->
        {:error, "#{@file_name} could not be read: #{:file.format_error(reason)}"}
    end
  end

  @doc "`read/1` on `.mcp.json`'s text."
  def parse(text) when is_binary(text) do
    case HalC2.TextJSON.decode_file(text) do
      {:ok, %{"mcpServers" => %{} = servers}} ->
        {parsed, errors} =
          servers
          |> Enum.sort()
          |> Enum.reduce({[], []}, fn {name, config}, {ok, errors} ->
            case server(name, config) do
              {:ok, server} -> {[server | ok], errors}
              {:error, message} -> {ok, ["#{name}: #{message}" | errors]}
            end
          end)

        {:ok, Enum.reverse(parsed), Enum.reverse(errors)}

      {:ok, %{} = document} when not is_map_key(document, "mcpServers") ->
        {:ok, [], []}

      {:ok, _other} ->
        {:error, "#{@file_name} must be an object whose \"mcpServers\" is an object of servers"}

      {:error, _reason} ->
        {:error, "#{@file_name} is not valid JSON"}
    end
  end

  defp server(name, %{} = config) do
    cond do
      not Regex.match?(@name, name) or name == "hal-c2" ->
        {:error, "the name is not one a connector can take"}

      config["type"] in ["http", "streamable-http"] ->
        case config["url"] do
          url when is_binary(url) and url != "" ->
            with :ok <- url(url),
                 {:ok, headers} <- strings(config["headers"], "headers"),
                 do:
                   {:ok,
                    %{name: name, transport: :http, url: url, headers: headers, command: nil}}

          _ ->
            {:error, "an HTTP server needs a \"url\""}
        end

      config["type"] in [nil, "stdio"] ->
        with command when is_binary(command) and command != "" <- config["command"],
             {:ok, args} <- args(config["args"]),
             {:ok, env} <- strings(config["env"], "env") do
          {:ok, %{name: name, transport: :stdio, command: command, args: args, env: env}}
        else
          {:error, _} = error -> error
          _ -> {:error, "a stdio server needs a \"command\""}
        end

      true ->
        {:error, "the transport #{inspect(config["type"])} is not one HAL-C2 can give agents"}
    end
  end

  defp server(_name, _config), do: {:error, "a server must be an object"}

  # A URL a session would drop (`HalC2.Mcp.Connectors.http_url?/1`) is the server's
  # error. One that uses a variable is checked once it is expanded (`expand/2`).
  defp url(url) do
    if String.contains?(url, "${") or HalC2.Mcp.Connectors.http_url?(url),
      do: :ok,
      else: {:error, @bad_url}
  end

  defp args(nil), do: {:ok, []}

  defp args(list) when is_list(list) do
    if Enum.all?(list, &is_binary/1), do: {:ok, list}, else: {:error, "\"args\" must be strings"}
  end

  defp args(_args), do: {:error, "\"args\" must be a list of strings"}

  defp strings(nil, _kind), do: {:ok, []}

  defp strings(%{} = map, kind) do
    if Enum.all?(map, fn {_k, v} -> is_binary(v) end),
      do: {:ok, Enum.sort(map)},
      else: {:error, "\"#{kind}\" values must be strings"}
  end

  defp strings(_map, kind), do: {:error, "\"#{kind}\" must be an object of strings"}

  # --- expansion -----------------------------------------------------------------

  defp expand_all(servers, project_id, cwd, vars) do
    vars =
      if vars == nil and Enum.any?(servers, &uses_variables?/1),
        do: project_environment(project_id, cwd),
        else: Map.new(vars || [])

    Enum.flat_map(servers, fn server ->
      case expand(server, vars) do
        {:ok, server} ->
          [connector(server)]

        {:missing, names} ->
          Logger.warning(
            "#{@file_name} server #{server.name} left out: the project environment sets no #{Enum.join(names, ", ")}"
          )

          []

        {:error, message} ->
          Logger.warning("#{@file_name} server #{server.name} left out: #{message}")
          []
      end
    end)
  end

  defp project_environment(project_id, cwd) do
    {vars, _warnings} = HalC2.ProjectEnvironment.load(HalC2.Settings.for_project(project_id), cwd)
    Map.new(vars)
  rescue
    _ -> %{}
  catch
    :exit, _ -> %{}
  end

  defp uses_variables?(server),
    do: server |> strings_of() |> Enum.any?(&String.contains?(&1, "${"))

  defp strings_of(%{transport: :http} = server),
    do: [server.url | Enum.map(server.headers, &elem(&1, 1))]

  defp strings_of(server),
    do: [server.command | server.args] ++ Enum.map(server.env, &elem(&1, 1))

  @doc """
  `server` with every `${VAR}` and `${VAR:-default}` expanded from `vars` (a map):
  `{:ok, server}`, `{:missing, names}` when a variable without a default is not
  in `vars`, or `{:error, message}` when an HTTP server's expanded URL is not one a
  session can be given (`HalC2.Mcp.Connectors.http_url?/1`). Nothing else is
  consulted.
  """
  def expand(server, vars) do
    {server, missing} =
      case server.transport do
        :http ->
          {url, missing} = substitute(server.url, vars, [])
          {headers, missing} = substitute_pairs(server.headers, vars, missing)
          {%{server | url: url, headers: headers}, missing}

        :stdio ->
          {command, missing} = substitute(server.command, vars, [])

          {args, missing} =
            Enum.map_reduce(server.args, missing, &substitute(&1, vars, &2))

          {env, missing} = substitute_pairs(server.env, vars, missing)
          {%{server | command: command, args: args, env: env}, missing}
      end

    cond do
      missing != [] ->
        {:missing, missing |> Enum.uniq() |> Enum.sort()}

      server.transport == :http and not HalC2.Mcp.Connectors.http_url?(server.url) ->
        {:error, @bad_url}

      true ->
        {:ok, server}
    end
  end

  defp substitute_pairs(pairs, vars, missing) do
    Enum.map_reduce(pairs, missing, fn {name, value}, missing ->
      {value, missing} = substitute(value, vars, missing)
      {{name, value}, missing}
    end)
  end

  defp substitute(text, vars, missing) do
    Regex.scan(@variable, text, return: :index)
    |> Enum.reverse()
    |> Enum.reduce({text, missing}, fn [{start, length}, {n_start, n_length} | default],
                                       {acc, missing} ->
      name = binary_part(text, n_start, n_length)

      {value, missing} =
        case {vars, default} do
          {%{^name => value}, _} when is_binary(value) and value != "" ->
            {value, missing}

          {_, [{d_start, d_length}]} when d_start >= 0 ->
            {binary_part(text, d_start, d_length), missing}

          {%{^name => value}, _} when is_binary(value) ->
            {value, missing}

          _ ->
            {"", [name | missing]}
        end

      {binary_part(acc, 0, start) <>
         value <>
         binary_part(acc, start + length, byte_size(acc) - start - length), missing}
    end)
  end

  # A server as a connector in the settings document's shape, which
  # `HalC2.Mcp.Connectors.enabled/1` normalizes like the user's. Nothing is marked
  # sensitive, so no value is ever looked up in the secret store.
  defp connector(%{transport: :http} = server) do
    %{
      "id" => "project:" <> server.name,
      "name" => server.name,
      "transport" => "http",
      "url" => server.url,
      "headers" => entries(server.headers),
      "source" => @file_name
    }
  end

  defp connector(server) do
    %{
      "id" => "project:" <> server.name,
      "name" => server.name,
      "transport" => "stdio",
      "command" => server.command,
      "args" => server.args,
      "env" => entries(server.env),
      "source" => @file_name
    }
  end

  defp entries(pairs),
    do: Enum.map(pairs, fn {name, value} -> %{"name" => name, "value" => value} end)

  # --- what Settings shows ----------------------------------------------------------

  @doc """
  What Settings → MCP connectors shows of each project's `.mcp.json`, for this MC's
  projects that have one: `%{"projectId", "projectTitle", "source", "state",
  "errors", "servers"}`, where state is `loaded` (`errors` empty), `error` (the file
  or some of its servers could not be read), or `untrusted` (the file is there but
  not read). A server is `%{"name", "transport", "command", "args", "url",
  "envNames", "headerNames", "overriddenBy"}`, as the file has it (variables not
  expanded, env and header values never sent), `overriddenBy` saying when one of the
  user's connectors of the same name wins.
  """
  def status(projects \\ local_projects(), settings \\ settings()) do
    user = user_names(settings)

    projects =
      for %{"id" => id, "workspaceRoot" => root} = project <- projects,
          is_binary(id) and is_binary(root),
          do: project

    # Each project's environment may run mise and direnv (up to their timeout), so
    # projects load side by side, and one that runs past it is an error, not a hang.
    projects
    |> Task.async_stream(&project_status(&1, &1["workspaceRoot"], user),
      max_concurrency: @status_concurrency,
      timeout: status_timeout(),
      on_timeout: :kill_task
    )
    |> Enum.zip(projects)
    |> Enum.flat_map(fn
      {{:ok, nil}, _project} -> []
      {{:ok, status}, _project} -> [status]
      {{:exit, _reason}, project} -> [timed_out(project)]
    end)
  end

  # Past the project environment's own timeout, so only a load that hangs is cut off.
  defp status_timeout do
    Application.get_env(:hal_c2, :mcp_project_status_timeout_ms) ||
      Application.get_env(:hal_c2, :project_environment_timeout_ms, 10_000) + 5_000
  end

  defp timed_out(project) do
    project
    |> base()
    |> Map.merge(%{
      "state" => "error",
      "errors" => ["the project environment took too long to load, so its servers are not shown"]
    })
  end

  defp base(project) do
    id = project["id"]

    %{
      "projectId" => id,
      "projectTitle" => project["title"] || id,
      "source" => @file_name,
      "errors" => [],
      "servers" => []
    }
  end

  defp project_status(project, root, user) do
    base = base(project)

    cond do
      not HalC2.Projects.trusted?(project["id"]) ->
        if File.regular?(Path.join(root, @file_name)),
          do: Map.put(base, "state", "untrusted")

      true ->
        case read(root) do
          :none ->
            nil

          {:error, message} ->
            Map.merge(base, %{"state" => "error", "errors" => [message]})

          {:ok, servers, errors} ->
            {servers, unresolved} = resolvable(servers, project["id"], root)
            errors = errors ++ unresolved

            Map.merge(base, %{
              "state" => if(errors == [], do: "loaded", else: "error"),
              "errors" => errors,
              "servers" => Enum.map(servers, &shown(&1, user))
            })
        end
    end
  end

  # The servers a session would get, and an error for each one a variable leaves
  # out. They are shown as written: an expanded value never leaves the MC.
  defp resolvable(servers, project_id, root) do
    vars =
      if Enum.any?(servers, &uses_variables?/1),
        do: project_environment(project_id, root),
        else: %{}

    Enum.reduce(servers, {[], []}, fn server, {kept, errors} ->
      case expand(server, vars) do
        {:ok, _expanded} ->
          {kept ++ [server], errors}

        {:missing, names} ->
          {kept,
           errors ++
             [
               "#{server.name}: left out, the project environment sets no #{Enum.join(names, ", ")}"
             ]}

        {:error, message} ->
          {kept, errors ++ ["#{server.name}: #{message}"]}
      end
    end)
  end

  defp shown(server, user) do
    %{
      "name" => server.name,
      "transport" => Atom.to_string(server.transport),
      "command" => server[:command],
      "args" => server[:args] || [],
      "url" => server[:url],
      "envNames" => Enum.map(server[:env] || [], &elem(&1, 0)),
      "headerNames" => Enum.map(server[:headers] || [], &elem(&1, 0)),
      "overriddenBy" => if(MapSet.member?(user, server.name), do: "connector")
    }
  end

  defp user_names(settings) do
    for %{"name" => name} = connector <- List.wrap(settings["mcpConnectors"]),
        is_binary(name),
        connector["enabled"] != false,
        into: MapSet.new(),
        do: String.trim(name)
  end

  defp local_projects do
    for {{_mc, _id}, {"project", project}} <- HalC2.Shell.query(mc: :local, kind: "project"),
        project["deletedAt"] == nil,
        do: project
  end

  defp settings do
    if Process.whereis(HalC2.Settings), do: HalC2.Settings.settings(), else: %{}
  end
end
