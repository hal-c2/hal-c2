defmodule HalC2.Plugins do
  @moduledoc """
  MC plugins: Elixir source files in `<home>/plugins/*.ex` whose modules implement
  plugin behaviours (`HalC2.Plugins.Kind`): provider adapters, MCP tool packs, git
  hosts, notification channels, text-generation backends and extensions. A module
  may implement several.

  Plugin packages (`HalC2.Plugins.Package`) are directories `<home>/plugins/<id>/`
  with a `plugin.json`: their `mc/` sources compile to at most one plugin module, a
  package without them is UI parts only, and the MC serves the package's files to
  clients (`plugins.file`). A running extension answers its UI parts
  (`plugins.call`) and pushes state to them by topic (`publish/3`). Users install
  packages from a zip (`plugins.install`, `HalC2.Plugins.Zip`), which replaces the
  installed version and keeps its settings.

  The directory is compiled at boot and on `plugins.rescan`; a file or package that
  changed is compiled again, and one whose new code does not load keeps the old
  code running with the failure reported. An update of what runs is compiled in a VM of
  its own (`HalC2.Plugins.CompileCheck.build/1`) and loads once the version before has
  stopped, so no process of that version runs the new one's code. A file with no plugin
  module is skipped with a warning. A package's code is compiled only once the user let
  it run: one that is off or waits for consent is compiled when it is started.

  A plugin is off until the user enables it, except a bundled one (below) and a
  bundled package whose manifest says it is on by default (`defaultEnabled`,
  honoured only for ids that ship with the MC, so a package the user adds
  cannot turn itself on). What is enabled, and each plugin's
  settings, live in the MC's settings document under `plugins.<id>`
  (`%{"enabled", "settings"}`), so they survive restarts and reach every client
  with the settings push; secret fields sit in `<home>/secrets` with a marker in
  the document. An enabled plugin runs under its own supervisor, with its handling of
  events (`slack_event/2`), so stopping it drops what it has not heard yet: a crash
  restarts its process, and crashing more than `@max_restarts` times in `@max_seconds`
  stops it as failed with its last error until the user restarts it.

  Provider adapters (`HalC2.Plugins.ProviderAdapter`) are where turns run: the running
  ones are kept in the `HalC2.Plugins.Providers` table, which `provider/1` reads for
  every turn, and each has a sessions supervisor its thread processes run under
  (`sessions/1`), so a crash in one provider leaves the others' threads alone.
  Codex, Claude and the ACP agents are bundled modules, and the packages
  `HalC2.Plugins.Bundled.packages/0` lists are bundled packages
  (`HalC2.Plugins.Bundled`): the modules are on unless the user turns them
  off, a package only when its manifest says so. A plugin file with the same id
  replaces either, and so does a package with the same id, except that it
  replaces a bundled package only with a newer version: an older or equal copy
  is passed over, and listed on the bundled one as `passedOver`.

  A plugin's manifest may ask for `permissions` (`[%{id, label}]`); enabling it
  grants them, recorded under `plugins.<id>.granted` and shown in the listing. A
  package is enabled only with every permission it asks for accepted
  (`acceptPermissions`), and waits as `awaitingConsent` when an update asks for
  more; `HalC2.Plugins.Host` refuses what was not granted.

  Watchers (`subscribe/1`) get `{:hal_c2_plugins, mc, list}` whenever the list
  changes, and topic watchers (`subscribe_topic/3`)
  `{:hal_c2_plugin_topic, mc, id, topic, value}` whenever a plugin publishes. Both,
  and what each topic last carried, live in a table that outlives this server
  (`HalC2.Heir`), over its restart limit too: nobody is told to follow again.
  """

  use GenServer
  require Logger

  alias HalC2.ManagedPolicy.Limits
  alias HalC2.Plugins.{CompileCheck, Package, Zip}

  # The plugin API this MC offers; a plugin's manifest names the one it was built for.
  @api_version 1
  @marker "••••••"
  @max_restarts 3
  @max_seconds 5

  @providers __MODULE__.Providers
  # The ids whose loaded manifest declares `threadsStay`; see `threads_stay?/1`.
  @stays __MODULE__.Stays
  # `{type, %{plugin_id, module, pure, spec}}` per flow node type a running plugin offers; see
  # `node_types/0`.
  @node_types __MODULE__.NodeTypes
  # `{flowId, %{id, plugin_id, flow_id, name, revision, base}}` per flow a running plugin
  # ships, `flowId` being `plugin:<pluginId>:<flowId>`; see `shipped_flows/0`.
  @flows __MODULE__.Flows
  # `{type, reason}` per pure node type a running plugin declares whose sandbox could not
  # boot, so a flow says why it has no such type; see `why_missing/1`.
  @down __MODULE__.SandboxDown
  # The pure node types' sandbox, which `feat/flows-sandbox` (#1911) brings.
  @compile {:no_warn_undefined, HalC2.Plugins.Sandbox}
  # `{{:list, pid}, ref}`, `{{:topic, id, topic, pid}, ref}` and `{{:last, id, topic}, value}`.
  @watchers __MODULE__.Watchers
  # `{ref, id, method, pid}`: a call the host let run without `terminal:operate`, from the
  # reply until the caller is out of the plugin's code (`unscoped_calls/1`).
  @calls __MODULE__.Calls
  @heir __MODULE__.Heir
  # Who keeps the watchers: the root heir, which a restart of the supervisor above leaves.
  @watcher_heirs [HalC2.Heir, @heir]
  @shapes __MODULE__.Shapes
  # What `find/2` has to go by when it compiles what it finds itself, where it loads.
  @here %{here: true, built: %{}, copies: %{}}
  # The tables a scan fills (`sync/1`), held by the heir across a restart of the host.
  @scanned [@stays, @node_types, @flows, @down]
  @runs __MODULE__.Runs

  @kinds %{
    HalC2.Plugins.ProviderAdapter => "providerAdapter",
    HalC2.Plugins.McpToolPack => "mcpToolPack",
    HalC2.Plugins.GitHost => "gitHost",
    HalC2.Plugins.NotificationChannel => "notificationChannel",
    HalC2.Plugins.TextGeneration => "textGeneration",
    HalC2.Plugins.SpeechBackend => "speechBackend",
    HalC2.Plugins.UsageLimitSource => "usageLimitSource",
    HalC2.Plugins.UsageSource => "usageSource",
    HalC2.Plugins.Extension => "extension"
  }
  # A plugin of several kinds declares each kind's `Own` behaviour (`HalC2.Plugins.Kind`).
  @kinds Map.merge(@kinds, Map.new(@kinds, fn {kind, id} -> {Module.concat(kind, Own), id} end))

  # The heir starts first, and a restart of it takes this server with it.
  # So does the registry of the plugins' hooks (`HalC2.Plugins.Feed`).
  def child_spec(_) do
    server = %{id: __MODULE__, start: {__MODULE__, :start_link, [nil]}}
    hooks = {Registry, keys: :unique, name: HalC2.Plugins.Hooks}
    # The plugins' answers to `shape_run/1`, unlinked from the turn that asks, and the
    # compiles of updates, unlinked from the host.
    shapes = {Task.Supervisor, name: @shapes}
    # What the running plugins run under. Started before the host, it stops after it
    # and is waited for: the provider runtimes in it save as they stop, and the MC
    # stops `HalC2.Mcp`, whose credentials those saves read, only once they are down.
    # A restart of it takes the host with it; a restart of the host stops what is in it.
    runs = %{
      id: :runs,
      start: {DynamicSupervisor, :start_link, [[strategy: :one_for_one, name: @runs]]},
      type: :supervisor
    }

    HalC2.Heir.supervise(@heir, server, HalC2.Plugins.Supervisor, [hooks, shapes, runs])
  end

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The plugin API version this MC offers."
  def api_version, do: @api_version

  # Enabling or rescanning can compile a package, which takes longer than a call does.
  # Every call to this server queues behind such a scan (the first one runs in
  # `handle_continue`), so they all take this deadline: it only stops a call the
  # server never answers. `running?/2` alone takes a caller's short one, by design.
  # A rescan and an install take none: they are answered once every update they found
  # compiled, each of which has a deadline of its own.
  @compiles 60_000

  @doc """
  Looks in the plugins directory again: lists plugins put there since the last
  look, recompiles changed ones and stops those removed. Clients ask for it, and
  the MC does it after it loads new code in place (`HalC2.Upgrade`).
  """
  def rescan, do: GenServer.call(__MODULE__, :rescan, :infinity)

  @doc """
  Serves `plugins.<method>` (`HalC2.Rpc`) for a caller holding `scopes` (`:all` for the
  MC itself). A setting or call the plugin's manifest marks `exec` (it changes what the
  MC runs, or where a trust boundary lies) needs `terminal:operate` too; it is checked
  here, on the plugin's MC, in the same step as the save or the call. A call that hands a
  plugin a secret reference to keep (`HalC2.Plugins.Host.secret_references/3`) needs what
  putting one in a provider instance does: the MC then reads the user's vault for it.
  """
  def handle(method, input, scopes \\ :all)

  def handle("list", _input, _scopes),
    do: {:ok, %{"plugins" => GenServer.call(__MODULE__, :list, @compiles)}}

  def handle("rescan", _input, _scopes), do: {:ok, %{"plugins" => rescan()}}

  def handle("enable", %{"id" => id} = input, _scopes) do
    case input["acceptPermissions"] || [] do
      accepted when is_list(accepted) ->
        if Enum.all?(accepted, &is_binary/1),
          do: GenServer.call(__MODULE__, {:set_enabled, id, true, accepted}, @compiles),
          else: {:error, "acceptPermissions is a list of permission ids."}

      _ ->
        {:error, "acceptPermissions is a list of permission ids."}
    end
  end

  def handle("disable", %{"id" => id}, _scopes),
    do: GenServer.call(__MODULE__, {:set_enabled, id, false, []}, @compiles)

  def handle("restart", %{"id" => id}, _scopes),
    do: GenServer.call(__MODULE__, {:restart, id}, @compiles)

  # `fillMissing` saves only the keys the plugin has nothing saved for, as the MC holds
  # them when it takes the save: a one-time take-over of older settings that must not
  # replace what a client saved since it read the document.
  def handle("saveSettings", %{"id" => id, "settings" => %{} = settings} = input, scopes) do
    settings =
      if input["fillMissing"] == true, do: {:fill_missing, settings}, else: settings

    GenServer.call(__MODULE__, {:save_settings, id, settings, shell?(scopes)}, @compiles)
  end

  # Plugin code runs in the caller, so a slow plugin holds up only its own request. The
  # host decides on the manifest it holds whether the call needs `terminal:operate`; a
  # call it let run without is recorded until it ends, so a reload cannot load a version
  # that marks the method exec under it (`unscoped_calls/1`).
  def handle("call", %{"id" => id, "method" => method} = input, scopes) do
    with :ok <- may_reference(id, input["input"], scopes),
         {:ok, module, context, admitted} <-
           GenServer.call(__MODULE__, {:context, id, method, shell?(scopes)}, @compiles) do
      try do
        case safely(fn ->
               with(
                 {:ok, value} <- module.call(method, input["input"], context),
                 do: {:ok, json(value)}
               )
             end) do
          {:ok, value} ->
            {:ok, value}

          # A refusal a client can act on names its reason too (`HalC2.Plugins.Kinds`).
          {:error, %{"reason" => reason, "message" => message}} when is_binary(reason) ->
            {:error,
             %{
               "_tag" => "PluginCallFailed",
               "message" => "#{id}: #{text(message)}",
               "reason" => reason
             }}

          {:error, message} ->
            {:error, %{"_tag" => "PluginCallFailed", "message" => "#{id}: #{text(message)}"}}

          other ->
            {:error,
             %{"_tag" => "PluginCallFailed", "message" => "#{id}: answered #{inspect(other)}"}}
        end
      after
        if admitted, do: :ets.delete(@calls, admitted)
      end
    end
  end

  def handle("file", %{"id" => id, "path" => path}, _scopes) do
    with {:ok, dir, revision} <- GenServer.call(__MODULE__, {:file, id, path}, @compiles) do
      case Package.file(dir, path, revision) do
        {:ok, file} -> {:ok, file}
        {:error, message} -> {:error, %{"_tag" => "PluginFileNotFound", "message" => message}}
      end
    end
  end

  # Compiles a package's code without enabling it (`HalC2.Plugins.CompileCheck`), in the
  # caller, so the host answers others meanwhile; the listing keeps the last result.
  def handle("compile", %{"id" => id}, _scopes) do
    with {:ok, dir, hash} <- GenServer.call(__MODULE__, {:compile_target, id}, @compiles),
         {:ok, result} <- CompileCheck.run(dir, Path.wildcard(Path.join(dir, "mc/*.ex"))) do
      check = %{
        "ok" => result.ok,
        "error" =>
          with(
            %{} = first <- Enum.find(result.diagnostics, &(&1.severity == "error")),
            do: located(first)
          ),
        "diagnostics" =>
          for(
            d <- result.diagnostics,
            do: %{
              "file" => d.file,
              "line" => d.line,
              "message" => d.message,
              "severity" => d.severity
            }
          ),
        "checkedAt" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      }

      GenServer.call(__MODULE__, {:checked, id, hash, check}, @compiles)
    end
  end

  # A package from a zip the client uploaded (`attachments.createUploadUrl`), which is
  # used up either way; or from an address, once the user accepted that nothing vouches
  # for what it serves. It is installed off, as a package put in the plugins directory is.
  def handle("install", %{"attachmentId" => upload}, _scopes) when is_binary(upload) do
    result =
      case HalC2.Attachments.read(%{"id" => upload}) do
        {:ok, zip} -> install(zip)
        _ -> install_error("The uploaded zip is not on this MC.")
      end

    HalC2.Attachments.delete(%{"attachmentId" => upload})
    result
  end

  def handle("install", %{"url" => url} = input, _scopes) when is_binary(url) do
    cond do
      not String.starts_with?(url, ["https://", "http://"]) ->
        install_error("A plugin is downloaded over https.")

      input["acceptUnsigned"] != true ->
        {:error,
         %{
           "_tag" => "PluginUnsigned",
           "message" =>
             "The plugin at #{url} is not signed: nothing says who made it or that it is " <>
               "what they made. Install it only if you trust where it comes from."
         }}

      true ->
        case Zip.download(url) do
          {:ok, zip} -> install(zip)
          {:error, message} -> install_error(message)
        end
    end
  end

  def handle(method, _input, _scopes),
    do: {:error, "plugins.#{method} is not served by this MC yet"}

  # Unpacked and checked beside the plugins directory, in the caller; the host puts it in
  # place (`HalC2.Plugins.Package.replace/3`) and scans, one install at a time.
  # `into` is a name the MC makes under its own data directory.
  # sobelow_skip ["Traversal.FileModule"]
  defp install(zip) do
    into = Path.join(HalC2.Paths.data_dir(), ".plugin-zip-#{System.unique_integer([:positive])}")

    try do
      case Zip.unpack(zip, into) do
        {:ok, dir} -> GenServer.call(__MODULE__, {:install, dir}, :infinity)
        {:error, message} -> install_error(message)
      end
    after
      File.rm_rf(into)
    end
  end

  defp install_error(message),
    do: {:error, %{"_tag" => "PluginInstallError", "message" => message}}

  defp shell?(:all), do: true
  defp shell?(scopes), do: "terminal:operate" in scopes

  # What a settings write putting a secret reference in a provider instance needs
  # (`HalC2.Rpc.required_scopes/2`).
  @reference_scopes ~w(settings:write terminal:operate providers:manage)

  defp may_reference(_id, _input, :all), do: :ok

  defp may_reference(id, input, scopes) do
    missing = @reference_scopes -- HalC2.Auth.Scopes.effective(scopes)

    if missing != [] and "providers:configure" in granted(id) and references?(input),
      do: {:error, HalC2.Auth.Scopes.required_error(hd(missing))},
      else: :ok
  end

  defp references?(%{} = input),
    do: HalC2.SecretProviders.reference?(input) or Enum.any?(Map.values(input), &references?/1)

  defp references?(input) when is_list(input), do: Enum.any?(input, &references?/1)
  defp references?(_input), do: false

  # Records a call the host lets run without `terminal:operate` (`pid` nil: with it).
  defp admit({:reply, {:ok, module, context}, state}, _id, _method, nil),
    do: {:reply, {:ok, module, context, nil}, state}

  defp admit({:reply, {:ok, module, context}, state}, id, method, pid) do
    ref = make_ref()
    :ets.insert(@calls, {ref, id, method, pid})
    {:reply, {:ok, module, context, ref}, state}
  end

  defp admit(refused, _id, _method, _pid), do: refused

  # What a session without `terminal:operate` is told when it asks for an `exec` change.
  defp shell_required(what),
    do:
      {:error,
       %{
         "_tag" => "EnvironmentScopeRequiredError",
         "requiredScope" => "terminal:operate",
         "message" =>
           "#{what} changes what this MC runs, so it needs the terminal:operate scope, " <>
             "which this device was paired without."
       }}

  defp located(%{file: nil, message: message}), do: message
  defp located(%{line: nil} = d), do: "#{d.file}: #{d.message}"
  defp located(d), do: "#{d.file}:#{d.line}: #{d.message}"

  @doc """
  Sends `{:hal_c2_plugins, mc, list}` to `pid` on every change, under `ref`
  (`HalC2.Watchers`); returns the list.
  """
  def subscribe(pid, ref \\ nil),
    do: GenServer.call(__MODULE__, {:subscribe, pid, ref}, @compiles)

  @doc "Stops what `subscribe/2` started."
  def unsubscribe(pid, ref \\ nil), do: GenServer.cast(__MODULE__, {:unsubscribe, pid, ref})

  @doc """
  Sends `{:hal_c2_plugin_topic, mc, id, topic, value}` to `pid` whenever plugin `id`
  publishes on `topic`, under `ref` (`HalC2.Watchers`); answers `{:ok, value}` with
  what it last published, or nil. What a plugin published is forgotten once it stops
  and is not started again (turned off, failed, removed): it may hold what the
  plugin was to keep only while it ran.
  """
  def subscribe_topic(pid, id, topic, ref \\ nil),
    do: GenServer.call(__MODULE__, {:subscribe_topic, pid, id, topic, ref}, @compiles)

  @doc "Stops what `subscribe_topic/4` started."
  def unsubscribe_topic(pid, id, topic, ref \\ nil),
    do: GenServer.cast(__MODULE__, {:unsubscribe_topic, pid, id, topic, ref})

  @doc "Plugin `id` publishes `value` on `topic` (`HalC2.Plugins.Host.publish/3`)."
  def publish(id, topic, value),
    do: GenServer.cast(__MODULE__, {:publish, id, to_string(topic), json(value)})

  @doc """
  Forgets what the flow `flow_id` published (`HalC2.Flows.delete/1`). A flow's topics
  outlive plugin changes, unlike a plugin's, so they go only when the flow does.
  """
  def forget_flow(flow_id), do: GenServer.cast(__MODULE__, {:forget_flow, flow_id})

  @doc "The permissions plugin `id` was granted."
  def granted(id), do: config(id)["granted"] || []

  @doc "Records that plugin `id` was refused a call needing `permission`."
  def denied(id, permission), do: GenServer.cast(__MODULE__, {:denied, id, permission})

  # --- contributions ------------------------------------------------------------------

  @doc """
  The tools of the running MCP tool packs, and of the running extensions granted
  `agentTools`, for an agent in `thread_id`, as MCP tool definitions.
  """
  def tools(thread_id \\ nil) do
    packs =
      for {_id, module, settings} <- running("mcpToolPack"), do: pack_tools(module, settings)

    extensions =
      for {_id, module, context} <- tool_extensions(thread_id),
          do: extension_tools(module, context)

    List.flatten(packs ++ extensions)
  end

  @doc """
  Calls a running tool pack's or extension's tool for an agent in `thread_id`:
  `{:ok, value}`, `{:error, code, message, %{"plugin" => id}}` (with `"details"` when
  the plugin gave them), or nil when no running plugin has it. The code is the
  plugin's own when its error is structured, and `plugin_failed` when it crashed or
  gave anything else.
  """
  def call_tool(name, arguments, thread_id \\ nil) do
    pack =
      Enum.find_value(running("mcpToolPack"), fn {id, module, settings} ->
        if Enum.any?(pack_tools(module, settings), &(&1["name"] == name)),
          do: tool_answer(id, fn -> module.call_tool(name, arguments, settings) end)
      end)

    pack || call_extension_tool(tool_extensions(thread_id), name, arguments)
  end

  @doc """
  The agent tools of extension `id` alone, for an agent in `thread_id` kept to them
  (`HalC2.Mcp.kept_to/1`): no tool pack's, and no other extension's.
  """
  def tools_of(id, thread_id) do
    for {^id, module, context} <- tool_extensions(thread_id),
        tool <- extension_tools(module, context),
        do: tool
  end

  @doc "`call_tool/3` for an agent kept to the agent tools of extension `id` (`tools_of/2`)."
  def call_tool_of(id, name, arguments, thread_id) do
    tool_extensions(thread_id)
    |> Enum.filter(&(elem(&1, 0) == id))
    |> call_extension_tool(name, arguments)
  end

  @doc """
  The MCP servers the running extensions granted `agentTools` contribute to an agent
  session in `thread_id`, whose project is `project_id` and working directory `cwd`
  (`HalC2.Plugins.Extension`'s `mcp_servers/1`): connector maps as the user writes
  them (`HalC2.Mcp.Connectors`), each with the id `plugin:<pluginId>:<name>`. A
  plugin that crashes or answers anything but a list of maps contributes none.
  """
  def mcp_servers(thread_id, project_id, cwd) do
    for {id, module, settings} <- running("extension"),
        function_exported?(module, :mcp_servers, 1),
        "agentTools" in granted(id),
        context = %{
          id: id,
          settings: settings,
          thread_id: thread_id,
          project_id: project_id,
          cwd: cwd
        },
        server <- plugin_servers(module, context),
        do: Map.put(server, "id", "plugin:#{id}:#{server["name"]}")
  end

  defp plugin_servers(module, context) do
    case safely(fn -> {:servers, Enum.map(module.mcp_servers(context), &json/1)} end) do
      {:servers, servers} ->
        for %{"name" => name} = server <- servers, is_binary(name), do: server

      _ ->
        []
    end
  end

  defp call_extension_tool(extensions, name, arguments) do
    Enum.find_value(extensions, fn {id, module, context} ->
      if Enum.any?(extension_tools(module, context), &(&1["name"] == name)),
        do: tool_answer(id, fn -> module.call_agent_tool(name, arguments, context) end)
    end)
  end

  # A plugin's own error code reaches the agent, so it can tell invalid input from an
  # expired login or a rate limit: an error that is a map, or a JSON object, with a
  # `code` and a `message` (and optionally `details`) keeps them, and `plugin` names
  # the plugin, so its codes are never taken for HAL-C2's own. A crash, or any other
  # error, is `plugin_failed`.
  defp tool_answer(id, fun) do
    case safely(fn -> {:returned, fun.()} end) do
      {:returned, {:ok, value}} -> {:ok, value}
      {:returned, {:error, reason}} -> tool_error(id, reason)
      {:returned, other} -> plugin_failed(id, "answered #{inspect(other)}")
      {:error, crash} -> plugin_failed(id, crash)
    end
  end

  defp tool_error(id, reason) do
    case structured_error(reason) do
      {code, message, extra} -> {:error, code, message, Map.put(extra, "plugin", id)}
      nil -> plugin_failed(id, text(reason))
    end
  end

  defp plugin_failed(id, message),
    do: {:error, "plugin_failed", "#{id}: #{message}", %{"plugin" => id}}

  @doc false
  # `{code, message, extra}` of a structured tool error, or nil: `code` is a short word
  # (`invalid_input`, `rate-limited`, `Unauthenticated`), `message` a text, and `extra`
  # holds `details` when it is there and JSON.
  def structured_error(text) when is_binary(text) do
    # JSON allows whitespace around the object, so ` \n{"code": ...}` is one too.
    with true <- text =~ ~r/\A[ \t\n\r]*\{/,
         {:ok, %{} = error} <- JSON.decode(text) do
      structured_error(error)
    else
      _ -> nil
    end
  end

  def structured_error(%{} = error) do
    code = field(error, "code", :code)
    message = field(error, "message", :message)
    details = field(error, "details", :details)

    with true <- is_binary(code) and code =~ ~r/\A[A-Za-z][A-Za-z0-9_.:-]{0,63}\z/,
         true <- is_binary(message) and String.trim(message) != "",
         {:ok, extra} <- details(details) do
      {code, message, extra}
    else
      _ -> nil
    end
  end

  def structured_error(_reason), do: nil

  defp field(error, key, atom), do: Map.get(error, key, Map.get(error, atom))

  defp details(nil), do: {:ok, %{}}

  defp details(details) do
    {:ok, %{"details" => json(details)}}
  rescue
    _ -> :error
  end

  # `{id, module, context}` of the running extensions that may offer agents tools.
  defp tool_extensions(thread_id) do
    for {id, module, settings} <- running("extension"),
        function_exported?(module, :agent_tools, 1),
        "agentTools" in granted(id),
        do: {id, module, %{id: id, settings: settings, thread_id: thread_id}}
  end

  defp extension_tools(module, context) do
    case safely(fn -> module.agent_tools(context) end) do
      tools when is_list(tools) -> Enum.map(tools, &json/1)
      _ -> []
    end
  end

  @doc """
  Whether plugin `id` is running on this MC. A host too busy to answer in `timeout`,
  say while it compiles a package, counts it as running, so what waits for a plugin to
  stop keeps waiting. A host that is not there has taken its plugins down with it.
  """
  def running?(id, timeout \\ 5_000) do
    GenServer.call(__MODULE__, {:running?, id}, timeout)
  catch
    :exit, {:timeout, _} -> true
    :exit, _ -> false
  end

  @doc """
  The ids of the plugins on this MC, running or not: `HalC2.Flows.Shipped.prune/1` deletes
  the flows of the rest. Nil with no host here, or one too busy to answer in a minute,
  say while it compiles packages; the host prunes itself once that is done.
  """
  def installed do
    GenServer.call(__MODULE__, :installed, @compiles)
  catch
    :exit, _ -> nil
  end

  @doc """
  Whether plugin `id` declares that its threads never leave the machine
  (`"threadsStay"`): the version loaded here says so, running or not, or the package
  on disk does (`Package.threads_stay?/1`). The version loaded answers while a reload
  that failed leaves it running and the manifest on disk does not declare it.

  The loaded versions' declarations are in a table the host keeps (`sync/1`), so this
  never waits on the host, however busy it is compiling a package. With no host here,
  or one that has not scanned yet, the table says nothing and the disk answers.
  """
  def threads_stay?(id) do
    (:ets.whereis(@stays) != :undefined and :ets.member(@stays, id)) or Package.threads_stay?(id)
  rescue
    # The host went away between looking for the table and reading it.
    ArgumentError -> Package.threads_stay?(id)
  end

  @doc """
  The flow node types the running plugins offer, `%{plugin_id, module, pure, spec}`
  each. A plugin offers what its `plugin.json` declares under `contributes.nodeTypes`
  and either its module's `node_types/0` lists (`HalC2.Flows.NodeType` modules, run in
  the MC) or, for a `pure` type, its sandbox runs (`pure` is the module there); the spec's
  `type` is named `<pluginId>.<type>`, and its permissions are cut to the declared
  ones. A plugin's types are here only while it runs, and this never waits on the host.
  """
  def node_types do
    if :ets.whereis(@node_types) == :undefined,
      do: [],
      else: @node_types |> :ets.tab2list() |> Enum.map(&elem(&1, 1))
  rescue
    ArgumentError -> []
  end

  @doc """
  Why the pure node type `type` (`<pluginId>.<type>`), which a running plugin declares,
  is not offered: its sandbox's last boot failed, and this is what it said (the machine
  refuses user namespaces, say). Nil for any other type. Never waits on the host.
  """
  def why_missing(type) when is_binary(type) do
    case :ets.whereis(@down) != :undefined and :ets.lookup(@down, type) do
      [{_, reason}] -> reason
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  def why_missing(_type), do: nil

  @doc """
  The flows the running plugins ship (`contributes.flows`), `%{id, plugin_id, flow_id,
  name, revision, base}` each: `id` is the flow's on this MC (`HalC2.Flows.Shipped`),
  `base` the shipped file as `HalC2.Flows.Overrides.base/1` reads it, and `revision`
  the plugin's, which moves when the plugin does. Never waits on the host.
  """
  def shipped_flows do
    if :ets.whereis(@flows) == :undefined,
      do: [],
      else: @flows |> :ets.tab2list() |> Enum.map(&elem(&1, 1)) |> Enum.sort_by(& &1.id)
  rescue
    ArgumentError -> []
  end

  @doc "The shipped flow `id` (`plugin:<pluginId>:<flowId>`) while its plugin runs, or nil."
  def shipped_flow(id) when is_binary(id) do
    case :ets.whereis(@flows) != :undefined and :ets.lookup(@flows, id) do
      [{_, entry}] -> entry
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "The running plugin node type named `type` (`<pluginId>.<type>`), or nil."
  def node_type(type) when is_binary(type) do
    case :ets.whereis(@node_types) != :undefined and :ets.lookup(@node_types, type) do
      [{_, entry}] -> entry
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc """
  Runs the running plugin node type `type` on a flow node's `inputs` and `config`:
  `{:ok, outputs}` or `{:error, reason}`, as `HalC2.Flows.NodeType.run/3` answers. A
  type the MC runs is called in the caller; a pure one (`pure: true` in the manifest)
  runs in its plugin's sandbox (`HalC2.Plugins.Sandbox.run_node/6`), and gets only the
  ids and trigger from `ctx`, since what crosses there is JSON. A type that raises, or
  is not offered (its plugin is off), answers an error, which fails only that node. So
  does one that exports traces where the machine's policy turns telemetry off.
  """
  def run_node(type, inputs, config, ctx) when is_binary(type) do
    case node_type(type) do
      %{plugin_id: id, pure: module} when is_binary(module) ->
        HalC2.Plugins.Sandbox.run_node(
          id,
          module,
          inputs,
          config,
          Map.take(ctx, [:flow_id, :run_id, :node_id, :trigger, :owner])
        )

      %{module: module, spec: spec} ->
        exports? = "observability:export" in (spec["permissions"] || [])
        refusal = if exports?, do: Limits.switched_off("telemetry")
        run = fn -> module.run(inputs, config, ctx) end

        case if(refusal, do: {:error, refusal}, else: safely(run)) do
          {:ok, outputs} when is_map(outputs) -> {:ok, outputs}
          {:error, reason} -> {:error, text(reason)}
          other -> {:error, "#{type} answered #{inspect(other, limit: 5)}, not {:ok, outputs}."}
        end

      nil ->
        {:error, why_missing(type) || "No running plugin offers the node type #{type}."}
    end
  end

  @doc "Whether `id` is a running text-generation backend."
  def text_backend?(id), do: Enum.any?(running("textGeneration"), &(elem(&1, 0) == id))

  @doc "A JSON object matching `schema` from the text-generation backend `id`."
  def generate(id, prompt, schema) do
    case List.keyfind(running("textGeneration"), id, 0) do
      {^id, module, settings} ->
        with {:ok, %{} = out} <- safely(fn -> module.generate(prompt, schema, settings) end),
             do: {:ok, json(out)}

      nil ->
        {:error, "The text generation plugin #{id} is not running."}
    end
  end

  @doc """
  The running speech backends (`HalC2.Plugins.SpeechBackend`), each
  `%{"id", "languages", "streaming"}` with `"maxSeconds"` when the backend
  names one: what a client lists before the user chooses where recordings go.
  """
  def speech_backends do
    for {id, module, settings} <- running("speechBackend") do
      caps =
        if function_exported?(module, :speech_capabilities, 1) do
          case safely(fn -> module.speech_capabilities(settings) end) do
            %{} = caps -> json(caps)
            _ -> %{}
          end
        else
          %{}
        end

      %{
        "id" => id,
        "languages" => if(is_list(caps["languages"]), do: caps["languages"], else: []),
        "streaming" => caps["streaming"] == true
      }
      |> then(fn entry ->
        if is_number(caps["maxSeconds"]),
          do: Map.put(entry, "maxSeconds", caps["maxSeconds"]),
          else: entry
      end)
    end
  end

  @doc """
  The transcript of `recording` from the speech backend `id`
  (`HalC2.Plugins.SpeechBackend`): `{:ok, %{"text" => text}}` or an error.
  The recording goes to that backend only; a backend that is not running, or
  that fails, is an error rather than a try at another backend.
  """
  def transcribe(id, recording) when is_binary(id) and is_map(recording) do
    case List.keyfind(running("speechBackend"), id, 0) do
      {^id, module, settings} ->
        case safely(fn -> module.transcribe(recording, settings) end) do
          {:ok, %{} = out} -> {:ok, json(out)}
          {:error, message} -> {:error, text(message)}
          other -> {:error, "#{id} answered #{inspect(other, limit: 5)}, not a transcript."}
        end

      nil ->
        {:error, "The speech backend #{id} is not running."}
    end
  end

  def transcribe(_id, _recording), do: {:error, "A speech backend and a recording are needed."}

  # --- observability export -----------------------------------------------------------

  # The running extensions granted `observability:export` that take trace payloads: none
  # where the machine's policy turns telemetry off.
  defp trace_exporters do
    for {id, module, settings} <- running("extension"),
        Limits.switched_off("telemetry") == nil,
        "observability:export" in granted(id),
        function_exported?(module, :export_traces, 2),
        do: {id, module, settings}
  end

  @doc """
  Hands a client trace payload (OTLP JSON, as `HalC2.Traces.accept/1` took it) to
  every running trace exporter. `:ok` when none runs (the MC sends nothing
  anywhere itself) or every exporter took it; `{:error, :export}` when one
  refused it, so the client hears its export failed.
  """
  def export_traces(payload) do
    results =
      for {id, module, settings} <- trace_exporters() do
        context = %{id: id, settings: settings}

        case safely(fn -> module.export_traces(payload, context) end) do
          :ok ->
            :ok

          {:error, message} ->
            Logger.warning("plugin #{id} could not export client traces: #{text(message)}")
            :error

          other ->
            Logger.warning(
              "plugin #{id} answered #{inspect(other, limit: 5)} exporting client traces, not :ok"
            )

            :error
        end
      end

    if :error in results, do: {:error, :export}, else: :ok
  end

  @doc """
  How clients show this MC's trace, metric and log export (`ServerObservability`):
  what the running trace exporters say of themselves, the first that says
  anything, or no export at all when none runs.
  """
  def trace_export_status do
    status =
      Enum.find_value(trace_exporters(), fn {id, module, settings} ->
        if function_exported?(module, :trace_export_status, 1) do
          case safely(fn -> module.trace_export_status(%{id: id, settings: settings}) end) do
            %{} = status -> status
            _ -> nil
          end
        end
      end)

    %{
      "tracesEnabled" => status["tracesEnabled"] == true,
      "tracesUrl" => status["tracesUrl"],
      "metricsEnabled" => status["metricsEnabled"] == true,
      "metricsUrl" => status["metricsUrl"],
      "logsEnabled" => status["logsEnabled"] == true,
      "logsUrl" => status["logsUrl"]
    }
  end

  @doc "The id of the running git host plugin that serves `host`, or nil."
  def git_host(host) do
    Enum.find_value(running("gitHost"), fn {id, module, settings} ->
      if safely(fn -> module.host?(host, settings) end) == true, do: id
    end)
  end

  @doc "A repository's pull requests from the git host plugin `id`."
  def pull_requests(id, repository) do
    case List.keyfind(running("gitHost"), id, 0) do
      {^id, module, settings} ->
        with {:ok, items} when is_list(items) <-
               safely(fn -> module.list_pull_requests(repository, settings) end),
             do: {:ok, Enum.map(items, &json/1)}

      nil ->
        {:error, "The git host plugin #{id} is not running."}
    end
  end

  # --- usage limit sources ------------------------------------------------------

  @doc """
  Every running usage-limit-source plugin's sources as `{plugin_id, snapshot}`:
  the `UsageLimitSourceSnapshot`s the plugins shaped, each with `kind` set to
  its plugin's id and `checkedAt` and `accounts` filled in when left out. A
  plugin that fails to report, or reports what is not JSON, contributes
  nothing this round. Source ids are the plugins' own; on a clash between
  plugins the first reported wins.
  """
  def usage_limit_sources do
    running("usageLimitSource")
    |> Enum.flat_map(fn {id, module, settings} ->
      reported =
        safely(fn ->
          case module.usage_limit_sources(settings) do
            {:ok, snapshots} when is_list(snapshots) -> {:ok, Enum.map(snapshots, &json/1)}
            other -> other
          end
        end)

      case reported do
        {:ok, snapshots} when is_list(snapshots) ->
          for %{} = snapshot <- snapshots, is_binary(snapshot["id"]) do
            snapshot =
              snapshot
              |> Map.put("kind", id)
              |> Map.put_new_lazy("checkedAt", &HalC2.Orchestration.Entities.now/0)
              |> Map.put_new("accounts", [])

            {id, snapshot}
          end

        _ ->
          []
      end
    end)
    |> Enum.uniq_by(fn {_id, snapshot} -> snapshot["id"] end)
  end

  @doc """
  Redeems a reset credit through the usage-limit-source plugin `id` that
  reported the account (`HalC2.UsageLimitSources`).
  """
  def consume_usage_limit_reset_credit(id, source_id, account_id, credit_id) do
    case List.keyfind(running("usageLimitSource"), id, 0) do
      {^id, module, settings} ->
        if function_exported?(module, :consume_reset_credit, 4) do
          case safely(fn ->
                 case module.consume_reset_credit(source_id, account_id, credit_id, settings) do
                   {:ok, %{} = result} ->
                     try do
                       {:ok, json(result)}
                     rescue
                       _ ->
                         {:error,
                          "The plugin #{id} answered the reset credit request with a result that is not JSON; the credit may already be applied."}
                     end

                   other ->
                     other
                 end
               end) do
            {:ok, %{} = result} -> {:ok, result}
            {:error, message} -> {:error, text(message)}
            _ -> {:error, "The plugin #{id} answered the reset credit request unexpectedly."}
          end
        else
          {:error, "This usage limit source does not redeem reset credits."}
        end

      nil ->
        {:error, "The usage limit source is missing or disabled."}
    end
  end

  @doc """
  When the limit that stopped a turn lifts, as the usage-limit-source plugin whose
  source the turn ran through says (`c:HalC2.Plugins.UsageLimitSource.limit_reset/2`);
  nil when none does.
  """
  def usage_limit_reset(request) do
    Enum.find_value(running("usageLimitSource"), fn {_id, module, settings} ->
      if function_exported?(module, :limit_reset, 2) do
        case safely(fn -> module.limit_reset(request, settings) end) do
          {:ok, reset} -> HalC2.ProviderUsageLimits.iso(reset)
          _ -> nil
        end
      end
    end)
  end

  # --- usage sources ------------------------------------------------------------------

  @doc """
  Every running usage-source plugin's sources (`HalC2.Plugins.UsageSource`) as
  `{plugin_id, source}`, each source as the wire carries it, with an `id` and a list
  of `records`. A plugin that fails to report contributes nothing this read.
  """
  def usage_sources do
    for {id, module, settings} <- running("usageSource"),
        {:ok, sources} when is_list(sources) <- [
          safely(fn ->
            with {:ok, sources} when is_list(sources) <- module.usage_sources(settings),
                 do: {:ok, Enum.map(sources, &json/1)}
          end)
        ],
        %{"id" => source_id, "records" => records} = source when is_list(records) <- sources,
        is_binary(source_id) and source_id != "",
        do: {id, source}
  end

  # --- providers ----------------------------------------------------------------------

  @doc "Whether the plugin host is up but has not scanned yet, so it knows no provider."
  def starting?, do: Process.whereis(__MODULE__) != nil and rows() == nil

  @doc """
  The provider adapter behind a provider instance: `{:ok, driver, module}`,
  `{:missing, driver}` when no running plugin serves its driver, `:none` when no
  provider plugin runs at all, or nil when plugins are not running (the MC's
  built-in routing applies). An ACP agent is served by the plugin of its ACP
  driver (`HalC2.Acp.driver/1`), and its driver is the instance's own id.
  """
  def provider(instance) do
    case rows() do
      nil ->
        nil

      [] ->
        :none

      rows ->
        acp = HalC2.Acp.agent?(instance)
        acp_driver = if acp, do: HalC2.Acp.driver(instance)

        key =
          cond do
            # Each ACP driver has a plugin of its own: with it off or absent
            # the instance is missing its provider.
            acp ->
              acp_driver

            driver = get_in(HalC2.Settings.settings(), ["providerInstances", instance, "driver"]) ->
              driver

            true ->
              instance
          end

        # An ACP instance's driver, as the rest of the MC names it, is the
        # instance's own id; only the serving plugin's row is keyed by the
        # ACP driver behind it.
        driver = if acp, do: instance, else: key

        case List.keyfind(rows, key, 0) do
          {_, adapter} -> {:ok, driver, adapter.module}
          nil -> {:missing, driver}
        end
    end
  end

  @doc """
  What the provider plugin serving `driver` declares (its manifest's `provider:`
  map), or nil for the bundled adapters, whose runtimes the core knows.
  """
  def declared(driver) do
    case rows() && List.keyfind(rows(), driver, 0) do
      {_, %{bundled: false, provider: provider}} -> provider
      _ -> nil
    end
  end

  @doc """
  The capabilities the provider plugin serving `driver` declares, a bundled one's too;
  nil when no plugin serves it. With no plugin host running, the bundled manifests answer.
  """
  def capabilities(driver) do
    provider =
      case List.keyfind(rows() || [], driver, 0) do
        {_, %{provider: provider}} -> provider
        nil -> bundled_provider(driver)
      end

    provider && (provider[:capabilities] || [])
  end

  @doc """
  The instance settings the provider plugin serving `driver` declares in its
  manifest (`HalC2.Plugins.ProviderSettings`), as clients are shown them.
  With no plugin host running, the bundled manifests answer, so a settings
  save is checked the same either way.
  """
  def instance_settings(driver) when is_binary(driver) do
    HalC2.Plugins.ProviderSettings.wire(declared_fields(driver))
  end

  def instance_settings(_driver), do: []

  defp declared_fields(driver) do
    rows = rows() || []

    from_row =
      case List.keyfind(rows, driver, 0) do
        {_, %{provider: provider}} -> provider[:instance_settings]
        nil -> nil
      end

    from_row || (bundled_provider(driver) || %{})[:instance_settings] || []
  end

  defp bundled_provider(driver) do
    Enum.find_value(HalC2.Plugins.Bundled.modules(), fn module ->
      provider = module.manifest()[:provider] || %{}
      if to_string(provider[:driver] || "") == driver, do: provider
    end)
  rescue
    _ -> nil
  end

  @doc """
  The `ServerProvider` snapshots of the running provider plugins, and an
  unavailable one for each configured instance whose plugin is gone (its settings
  stay in the settings document); nil when plugins are not running, or have not
  finished their first scan yet (the built-in providers answer until then).
  """
  def providers do
    case rows() do
      nil ->
        nil

      rows ->
        instances = HalC2.Settings.settings()["providerInstances"] || %{}
        failures = failures()

        running =
          rows
          |> Enum.sort_by(fn {key, adapter} -> {adapter.rank, key} end)
          |> Enum.flat_map(fn {key, adapter} -> adapter_providers(key, adapter, instances) end)
          |> Enum.map(&with_instance_settings/1)

        missing =
          for {id, %{"driver" => key} = config} <- Enum.sort(instances),
              not is_map_key(failures, key),
              {:missing, driver} <- [provider(id)],
              do: unavailable(id, driver, config, not_installed(driver))

        failed =
          for {driver, reason} <- Enum.sort(failures),
              entry <- failed_providers(driver, instances, reason),
              do: entry

        running ++ missing ++ failed
    end
  end

  @doc "The modules of the running provider plugins other than the bundled ones."
  def adapters, do: for({_, %{bundled: false, module: module}} <- rows() || [], do: module)

  @doc """
  The supervisor a provider's thread processes run under: the sessions supervisor
  of the plugin serving `driver`, or `HalC2.Codex.Supervisor` when there is none.
  """
  def sessions(driver) do
    with [_ | _] = rows <- rows(),
         {_, %{sup: sup}} <- List.keyfind(rows, driver, 0),
         {_, pid, _, _} when is_pid(pid) <- List.keyfind(children(sup), :sessions, 0) do
      pid
    else
      _ -> HalC2.Codex.Supervisor
    end
  end

  defp children(sup) do
    Supervisor.which_children(sup)
  catch
    :exit, _ -> []
  end

  # A provider whose run is stopping is gone already: its `Run.Stopping` stops first,
  # before the processes that drive its turns, so the turn queued behind one finds it
  # gone however the run ends, though the host hears of a run that gave up only later.
  defp stopping(sup) do
    case List.keyfind(children(sup), HalC2.Plugins.Run.Stopping, 0) do
      {_, pid, _, _} when is_pid(pid) -> pid
      _ -> nil
    end
  end

  defp rows do
    if :ets.whereis(@providers) != :undefined,
      do:
        for(
          {_, row} = entry <- :ets.tab2list(@providers),
          not is_map_key(row, :failure),
          Map.get(row, :stopping) == nil or Process.alive?(row.stopping),
          do: entry
        )
  rescue
    ArgumentError -> nil
  end

  # What the provider list is made of, whichever run serves it; nil before a first scan.
  defp provider_offers do
    if :ets.whereis(@providers) != :undefined,
      do:
        for(
          {driver, row} <- Enum.sort(:ets.tab2list(@providers)),
          do: {driver, Map.drop(row, [:sup, :stopping])}
        )
  end

  # Why the provider plugins that do not start fail to, by driver (`sync/1`).
  defp failures do
    for {driver, %{failure: reason}} <- :ets.tab2list(@providers), into: %{}, do: {driver, reason}
  rescue
    ArgumentError -> %{}
  end

  # A provider entry carries the fields its driver's manifest declares, so
  # every client builds the instance's form from the same declaration the MC
  # validates against; an entry that already carries them keeps its own.
  defp with_instance_settings(%{"driver" => driver} = entry) do
    case {entry["instanceSettings"], instance_settings(driver)} do
      {[_ | _], _} -> entry
      {_, [_ | _] = fields} -> Map.put(entry, "instanceSettings", fields)
      _ -> entry
    end
  end

  defp with_instance_settings(entry), do: entry

  defp adapter_providers(key, adapter, instances) do
    if function_exported?(adapter.module, :providers, 1) do
      case safely(fn -> adapter.module.providers(adapter.settings) end) do
        list when is_list(list) ->
          Enum.map(list, &json/1)

        {:error, message} ->
          failed_providers(key, instances, could_not_start(key, adapter.provider, message))

        _ ->
          []
      end
    else
      configured =
        for {id, %{"driver" => ^key} = config} <- Enum.sort(instances), id != key do
          entry = HalC2.Plugins.ProviderAdapter.provider(adapter.provider, id, key)
          if name = config["displayName"], do: Map.put(entry, "displayName", name), else: entry
        end

      [HalC2.Plugins.ProviderAdapter.provider(adapter.provider, key, key) | configured]
    end
  end

  # The instances of a driver whose plugin does not start: its built-in one and those
  # settings add for it. They are on or off as the user left them.
  defp failed_providers(driver, instances, reason) do
    configured =
      for {id, %{"driver" => ^driver} = config} <- Enum.sort(instances),
          id != driver,
          do: {id, config}

    for {id, config} <- [{driver, instances[driver] || %{}} | configured],
        do:
          id
          |> unavailable(driver, config, reason)
          |> Map.put("enabled", HalC2.Settings.switch(HalC2.Settings.settings(), id) != false)
  end

  # `message` is the plugin's own text, which can quote what its instances are given.
  defp could_not_start(driver, provider, message, secrets \\ []) do
    fields = HalC2.Plugins.ProviderSettings.wire(provider[:instance_settings])
    secrets = secrets ++ HalC2.ProviderSecrets.values(driver, fields)

    "The provider plugin for \"#{driver}\" could not start: " <>
      HalC2.Redact.values(text(message), secrets)
  end

  defp not_installed(driver),
    do: "The provider plugin for \"#{driver}\" is not installed or not enabled on this MC."

  @doc """
  The entry of an instance that cannot run at all, whose settings entry is `config`:
  its driver is not on this MC or does not start, or its configuration is invalid.
  """
  def unavailable(id, driver, config, reason) do
    %{
      "instanceId" => id,
      "driver" => driver,
      "displayName" => config["displayName"] || driver,
      "enabled" => false,
      "installed" => false,
      "version" => nil,
      "status" => "error",
      "availability" => "unavailable",
      "unavailableReason" => reason,
      "message" => reason,
      "auth" => %{"status" => "unknown"},
      "checkedAt" => HalC2.Orchestration.Entities.now(),
      "models" => [],
      "slashCommands" => [],
      "skills" => []
    }
  end

  # --- notifications ------------------------------------------------------------------

  @doc """
  Tells the running notification channels that a turn in `thread_id` ended with
  `status`, unless a client has the thread in the foreground
  (`HalC2.BackgroundPolicy.watched?/1`), and the extension that started the thread
  (`tell_owner/3`).
  """
  def turn_finished(thread_id, status, failure \\ nil) do
    channels = running("notificationChannel")

    if channels != [] and not HalC2.BackgroundPolicy.watched?(thread_id) do
      notify(channels, %{
        "type" => "turn.finished",
        "threadId" => thread_id,
        "title" => thread(thread_id)["title"],
        "status" => status
      })
    end

    tell_owner(thread_id, status, failure: failure)
  end

  @doc """
  Tells the extension that started `thread_id` alone that a turn there ended, with the
  turn's `:failure`. `started: false` is a turn that ended before its agent started: its
  worktree could not be set up, or the user stopped it, or archived or deleted the
  thread, first. The plugin would otherwise wait for a turn that never comes.
  """
  def tell_owner(thread_id, status, opts \\ []) do
    with %{"plugin" => %{"id" => owner} = mark} <- thread(thread_id),
         {^owner, module, settings, sup} <- List.keyfind(runs("extension"), owner, 0),
         true <- function_exported?(module, :handle_event, 2) do
      # The failure rides along so the owner can tell a usage limit (wait for its
      # reset) from a turn that simply failed.
      event =
        %{
          "type" => "turn.finished",
          "threadId" => thread_id,
          "status" => status,
          "plugin" => mark
        }
        |> Map.merge(failure_event(opts[:failure]))
        |> Map.merge(if opts[:started] == false, do: %{"started" => false}, else: %{})

      context = %{id: owner, settings: settings, thread_id: thread_id}

      deliver(sup, fn _tasks ->
        with {:error, message} <- safely(fn -> module.handle_event(event, context) end),
             do:
               Logger.warning("plugin #{owner} failed handling a finished turn: #{text(message)}")
      end)
    end

    :ok
  end

  @doc """
  Hands the alert the MC decided on (`HalC2.Push`: `%{"type" => "alert", "due",
  "activity", "sentAt"}`) to every running notification channel. The MC decides
  that a thread needs the user; carrying that outside the MC — to a phone, a chat,
  a mailbox — is a channel's job, so with no channel on, an alert goes nowhere
  outside the clients that are connected. A channel that delivers to the phones
  reads their registrations through `HalC2.Plugins.Host.push_subscriptions/1`.
  """
  def alert(event) do
    notify(running("notificationChannel"), event)
    :ok
  end

  @doc """
  Whether a running extension hears turns (`observe/1`), so what drives a turn builds
  an event only for someone. Reads the hook registry, never this server.
  """
  def observing?, do: HalC2.Plugins.Feed.lookup(:observe) != []

  @doc """
  Hands `event` (`HalC2.Plugins.Extension`'s `observe/2`) to every running extension
  that hears turns, without waiting for any of them: a feed that is behind drops it
  and counts it (`HalC2.Plugins.Feed`). A turn's events go from the process driving
  it, so each feed hears them in order.
  """
  def observe(event) do
    for {pid, %{dropped: dropped}} <- HalC2.Plugins.Feed.lookup(:observe) do
      case Process.info(pid, :message_queue_len) do
        {:message_queue_len, waiting} ->
          if waiting < HalC2.Plugins.Feed.max_queue(),
            do: send(pid, {:observe, event}),
            else: :counters.add(dropped, 1, 1)

        nil ->
          :ok
      end
    end

    :ok
  end

  # A plugin's answer to `shape_run/2`, as JSON; one that raises, throws or exits, or
  # answers with what JSON cannot hold, has none, and never takes the starting turn down
  # with it.
  defp shaped(id, fun) do
    case fun.() do
      %{} = shape -> json(shape)
      _ -> nil
    end
  rescue
    e ->
      Logger.warning("plugin #{id} failed shaping a run: #{Exception.message(e)}")
      nil
  catch
    kind, reason ->
      Logger.warning("plugin #{id} failed shaping a run: #{inspect({kind, reason})}")
      nil
  end

  # How long a new conversation waits for the plugins that shape it.
  @shape_ms 300

  @doc """
  What the running extensions granted `runs:shape` add to a new conversation (`run`
  is what `shape_run/2` is called with), asked of all of them at once: their contexts
  joined in plugin order and the union of their denied tools, `%{"context",
  "deniedTools", "plugins"}`, or nil when none had anything. One that fails, or does
  not answer within #{@shape_ms} ms, is left out: a plugin never holds an agent back.
  """
  def shape_run(run) do
    # Each is asked with the settings saved last, read as it is asked: a save is seen at
    # once, whatever the plugin's feed is still busy with.
    asks =
      for {_pid, %{id: id, module: module, fields: fields}} <-
            HalC2.Plugins.Feed.lookup(:shape),
          "runs:shape" in granted(id),
          task =
            ask_shape(id, fn ->
              context = %{id: id, settings: current(id, fields), thread_id: run["threadId"]}
              module.shape_run(run, context)
            end),
          task,
          do: {id, task}

    answers =
      asks
      |> Enum.map(&elem(&1, 1))
      |> Task.yield_many(timeout: @shape_ms, on_timeout: :kill_task)
      |> Enum.zip(asks)
      |> Enum.flat_map(fn
        {{_task, {:ok, %{} = shape}}, {id, _}} -> [{id, shape}]
        {{_task, _}, {_id, _}} -> []
      end)
      |> Enum.flat_map(fn {id, shape} ->
        context = if is_binary(shape["context"]) and shape["context"] != "", do: shape["context"]
        denied = for name <- List.wrap(shape["deniedTools"]), is_binary(name), do: name
        if context || denied != [], do: [{id, context, denied}], else: []
      end)

    if answers != [] do
      contexts = for {_, context, _} <- answers, context, do: context

      %{
        "context" => if(contexts != [], do: Enum.join(contexts, "\n\n")),
        "deniedTools" => answers |> Enum.flat_map(&elem(&1, 2)) |> Enum.uniq(),
        "plugins" => Enum.map(answers, &elem(&1, 0))
      }
    end
  end

  # A shape asked apart from the asker, or nil when it cannot be (the supervisor of
  # shapes restarting): that plugin has no answer, the others are still awaited.
  defp ask_shape(id, fun) do
    Task.Supervisor.async_nolink(@shapes, fn -> shaped(id, fun) end)
  catch
    :exit, reason ->
      Logger.warning("plugin #{id} could not be asked to shape a run: #{inspect(reason)}")
      nil
  end

  @doc """
  What a `turn.finished` event says of the `failure` its turn ended with: `"error"`, and
  the structured `"errorClass"` and `"resetAt"` where the provider gave them.
  """
  def failure_event(%{"class" => class} = failure) when is_binary(class) do
    %{"errorClass" => class, "error" => failure["message"], "resetAt" => failure["resetAt"]}
  end

  def failure_event(%{"message" => message}) when is_binary(message), do: %{"error" => message}
  def failure_event(message) when is_binary(message), do: %{"error" => message}
  def failure_event(_failure), do: %{}

  @doc """
  Hands a Slack event (`HalC2.Slack.Bot`, `HalC2.Slack`) to every running extension
  granted `slack:read`, each in a process of its own under the plugin's run
  (`deliver/2`). `previous` maps a plugin's id to the process that handed it the event
  before this one in a series (`slack.status`): this one waits for that to finish, so
  the plugin hears the series in order. Answers `previous` with this event's processes
  in place.
  """
  def slack_event(%{"type" => type} = event, previous \\ %{}) do
    for {id, module, settings, sup} <- runs("extension"),
        "slack:read" in granted(id),
        function_exported?(module, :handle_event, 2),
        reduce: previous do
      previous ->
        before = previous[id]

        pid =
          deliver(sup, fn tasks ->
            if before do
              await_exit(before)
              # A run that stops ends its deliveries together, and the one before may go
              # first; its task supervisor answers only while the run is up, so this one
              # never reaches the plugin in between.
              DynamicSupervisor.count_children(tasks)
            end

            with {:error, message} <-
                   safely(fn -> module.handle_event(event, %{id: id, settings: settings}) end),
                 do: Logger.warning("plugin #{id} failed handling #{type}: #{text(message)}")
          end)

        if pid, do: Map.put(previous, id, pid), else: previous
    end
  end

  @doc """
  Tells every running extension granted `threads:create`, which runs agents on provider
  instances, that another account signed in to provider instance `instance`
  (`HalC2.ProviderUsageLimits` decides when): `%{"type" => "provider.account",
  "instanceId"}`. The account itself stays out of it.
  """
  def provider_account(instance), do: GenServer.cast(__MODULE__, {:provider_account, instance})

  @doc """
  Tells every running extension granted `providers:configure` that the user refreshed the
  models of provider instances `instances`: `%{"type" => "provider.models",
  "instanceIds"}`. One that lists its proxy's models reads them again.
  """
  def provider_models(instances), do: GenServer.cast(__MODULE__, {:provider_models, instances})

  # Runs `fun` in a process under the plugin run `sup`, given the task supervisor the run
  # gains on its first delivery, so stopping or replacing the run ends it: what was
  # handed to a run that is gone, or still waits behind a slow handler, never reaches the
  # plugin. Nil when the run is gone already.
  defp deliver(sup, fun) do
    spec = Supervisor.child_spec(Task.Supervisor, id: :deliveries)

    tasks =
      case Supervisor.start_child(sup, spec) do
        {:ok, tasks} -> tasks
        {:error, {:already_started, tasks}} -> tasks
        {:error, _} -> nil
      end

    if tasks do
      {:ok, pid} = Task.Supervisor.start_child(tasks, fn -> fun.(tasks) end)
      pid
    end
  catch
    :exit, _ -> nil
  end

  defp await_exit(pid) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    end
  end

  defp thread(thread_id) do
    state = HalC2.Streams.state(thread_id)
    HalC2.StreamState.get(state, "thread")[thread_id] || %{}
  end

  defp notify(channels, notification) do
    for {id, module, settings} <- channels do
      case safely(fn -> module.notify(notification, settings) end) do
        {:error, message} ->
          Logger.warning("plugin #{id} did not deliver a notification: #{message}")

        _ ->
          :ok
      end
    end
  end

  # `{id, module, settings}` of the running plugins of a kind, secrets included.
  defp running(kind),
    do: for({id, module, settings, _sup} <- runs(kind), do: {id, module, settings})

  # `running/1` with the supervisor of each plugin's run.
  defp runs(kind) do
    GenServer.call(__MODULE__, {:running, kind}, @compiles)
  catch
    :exit, _ -> []
  end

  defp pack_tools(module, settings) do
    case safely(fn -> module.tools(settings) end) do
      tools when is_list(tools) -> Enum.map(tools, &json/1)
      _ -> []
    end
  end

  # Plugin code runs in its caller; a plugin that raises answers an error instead.
  defp safely(fun) do
    fun.()
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, describe(reason)}
  end

  # A value a plugin hands the MC, as the wire carries it. Text that is not UTF-8 is
  # repaired and logged (`HalC2.TextJSON`) rather than failing the whole answer: a
  # bad provider entry otherwise failed every picker and `orchestrator_capabilities`.
  defp json(value),
    do:
      value
      |> HalC2.TextJSON.encode_to_iodata!("plugin value")
      |> IO.iodata_to_binary()
      |> JSON.decode!()

  defp text(message) when is_binary(message), do: message
  defp text(message), do: inspect(message)

  @doc false
  # The plugin's process, started by its supervisor (`self()`); the MC watches it for
  # crashes, and charges them only to the supervisor it is running or has just failed.
  # It reads the settings each time it starts, so a restart after a crash runs with the
  # ones saved last (a spec from before an update in place still carries a map).
  def start_worker(id, module, fields) when is_list(fields),
    do: start_worker(id, module, current(id, fields))

  def start_worker(id, module, settings) do
    with {:ok, pid} <- module.start_link(settings) do
      GenServer.cast(__MODULE__, {:worker, id, self(), pid})
      {:ok, pid}
    end
  end

  @doc false
  # The settings plugin `id` runs with now, from the `fields` its manifest declares: what
  # its feed reads each time it starts (`HalC2.Plugins.Feed`), so a restart after a save
  # runs with the saved ones.
  def settings_now(id, fields), do: current(id, fields)

  @doc """
  The value the running plugin `id` uses now for its setting `key`, as a flow's
  `setting` node reads it (`HalC2.Flows.Nodes.Setting`). A secret setting is refused:
  a run keeps what its nodes hand on.
  """
  def setting(id, key) when is_binary(id) and is_binary(key),
    do: GenServer.call(__MODULE__, {:setting, id, key}, @compiles)

  # --- server -------------------------------------------------------------------------

  @impl true
  def init(nil) do
    # What the last run of the host left running stops before this one starts its own.
    supervisor = Process.whereis(@runs)

    for {_, pid, _, _} <- DynamicSupervisor.which_children(supervisor),
        is_pid(pid),
        do: DynamicSupervisor.terminate_child(supervisor, pid)

    :ok = HalC2.Settings.watch(self())
    dir = Path.join(HalC2.Paths.data_dir(), "plugins")

    # Watchers of the last run stay registered, and its providers, the threads that
    # stay, node types and flows stay the answer until this run's first scan
    # replaces them (`sync/1` drops the keys it does not re-register): a reader in
    # the restart window sees what was there, not nothing. The providers table is
    # made in `sync/1`, not here: its being there is what says the host has
    # scanned (`rows/0`), and an empty one made at start read as having no agents,
    # so a thread move to this MC was refused while the host came back.
    claimed = HalC2.Heir.claim(@heir, [@calls, @providers | @scanned])

    # The last run's providers answer until the scan, though their runs stop above:
    # their `Run.Stopping` going says a run gave up only while its host runs (`rows/0`).
    if @providers in claimed,
      do:
        for(
          {key, row} <- :ets.tab2list(@providers),
          do: :ets.insert(@providers, {key, Map.delete(row, :stopping)})
        )

    if HalC2.Heir.claim(@watcher_heirs, [@watchers]) == [],
      do:
        :ets.new(
          @watchers,
          [:named_table, :protected, :set] ++ HalC2.Heir.option(@watcher_heirs)
        )

    # The calls a restart catches running still keep a reload from loading under them.
    if @calls not in claimed, do: new_calls()

    for name <- @scanned, name not in claimed, do: new_scanned(name)

    # A topic's last value has no watcher (`nil` filters it out) and stays as it was.
    for {key, entry} <- :ets.tab2list(@watchers),
        pid = watcher(key),
        do: :ets.insert(@watchers, {key, HalC2.Watchers.monitor_entry(entry, pid)})

    state = %{
      dir: dir,
      supervisor: supervisor,
      plugins: %{},
      refs: %{},
      release_retry: nil,
      # The updates being compiled (`compile_apart/5`), and who waits for them.
      compiling: nil
    }

    {:ok, state, {:continue, :scan}}
  end

  @impl true
  # Watchers that outlived a crash are told what this run holds.
  def handle_continue(:scan, state),
    do: {:noreply, state |> commit(find(state, @here)) |> reconcile() |> push()}

  @impl true
  def handle_call(:list, _from, state), do: {:reply, list(wake_sandboxes(state)), state}
  def handle_call(:installed, _from, state), do: {:reply, installed(state), state}

  # Answered by `look/3` once what changed runs.
  def handle_call(:rescan, from, state), do: {:noreply, look(state, {from, :list})}

  # `state.dir` is the MC's plugins directory, and `dir` a package `Zip.unpack/3` checked:
  # its folder is the manifest's id, a slug (`HalC2.Plugins.Package.read/1`).
  # sobelow_skip ["Traversal.FileModule"]
  def handle_call({:install, dir}, from, state) do
    id = Path.basename(dir)
    File.mkdir_p!(state.dir)
    Package.replace(state.dir, id, &File.rename!(dir, &1))
    {:noreply, look(state, {from, {:installed, id}})}
  end

  def handle_call({:running, kind}, _from, state) do
    running =
      for {id, %{sup: sup} = plugin} <- state.plugins,
          sup != nil and kind in plugin.kinds,
          do: {id, plugin.module, settings(plugin), sup}

    {:reply, running, state}
  end

  def handle_call({:setting, id, key}, _from, state) do
    reply =
      case state.plugins[id] do
        %{sup: sup} = plugin when sup != nil ->
          case Enum.find(fields(plugin), &(&1["key"] == key)) do
            nil -> {:error, "The plugin #{id} has no setting #{key}."}
            %{"secret" => true} -> {:error, "The setting #{key} of #{id} is secret."}
            _ -> {:ok, Map.get(settings(plugin), key)}
          end

        _ ->
          {:error, "The plugin #{id} is off."}
      end

    {:reply, reply, state}
  end

  def handle_call({:running?, id}, _from, state),
    do: {:reply, match?(%{sup: sup} when sup != nil, state.plugins[id]), state}

  def handle_call({:set_enabled, id, enabled, accepted}, _from, state) do
    case state.plugins[id] do
      nil ->
        {:reply, not_found(id), state}

      %{problem: {_, message}} when enabled ->
        {:reply, {:error, %{"_tag" => "PluginUnavailable", "message" => message}}, state}

      plugin ->
        requested = Enum.map(permissions(plugin), & &1["id"])
        # A package gets only what the user accepted; a plugin file what it asks for.
        missing = if plugin.package, do: requested -- (granted(id) ++ accepted), else: []

        saved = fn ->
          update_config(id, fn config ->
            config = Map.put(config, "enabled", enabled)
            if enabled, do: Map.put(config, "granted", requested), else: config
          end)
        end

        with {:consent, []} <- {:consent, if(enabled, do: missing, else: [])},
             :ok <- saved.() do
          # Enabling compiles it, which says more than a check did.
          plugin = %{
            plugin
            | failed: false,
              gave_up: nil,
              denied: if(enabled, do: [], else: plugin.denied),
              compile_check: if(enabled, do: nil, else: plugin.compile_check)
          }

          state = put_in(state.plugins[id], plugin) |> reconcile() |> push()

          # A package compiles when it is first enabled, and may not. An off package that
          # never ran has no code to check its saved settings with until then
          # (hal-c2/hal-c2#1674), so it stays off when its code refuses them.
          case state.plugins[id] do
            %{problem: {:load, message}} when enabled ->
              {:reply, {:error, %{"_tag" => "PluginUnavailable", "message" => message}}, state}

            %{sup: nil, module: module} = plugin when enabled and module != nil ->
              case validate(module, settings(plugin)) do
                {:error, message} -> turn_off_refused(state, plugin, message)
                :ok -> {:reply, {:ok, entry(plugin)}, state}
              end

            plugin ->
              {:reply, {:ok, entry(plugin)}, state}
          end
        else
          {:consent, missing} -> {:reply, {:error, consent_required(plugin, missing)}, state}
          # The settings document refused the save: nothing changed.
          {:error, error} -> {:reply, {:error, error}, state}
        end
    end
  end

  # The version listed, from the copy it loaded from: what enabling it would compile.
  def handle_call({:compile_target, id}, _from, state) do
    case state.plugins[id] do
      nil ->
        {:reply, not_found(id), state}

      %{files: files, hash: hash} when files != nil ->
        {:reply, {:ok, files, hash}, state}

      %{package: nil} = plugin ->
        {:reply,
         unavailable(
           "#{name(plugin)} is not a plugin package: it compiles when the MC looks for plugins."
         ), state}

      %{problem: {_, message}} = plugin ->
        {:reply, unavailable("#{name(plugin)} cannot be checked: #{message}"), state}
    end
  end

  # Kept while the listing shows the version that was checked.
  def handle_call({:checked, id, hash, check}, _from, state) do
    case state.plugins[id] do
      %{hash: ^hash} = plugin ->
        state = put_in(state.plugins[id], %{plugin | compile_check: check}) |> push()
        {:reply, {:ok, check}, state}

      nil ->
        {:reply, not_found(id), state}

      plugin ->
        {:reply, unavailable("#{name(plugin)} changed while it was checked. Check it again."),
         state}
    end
  end

  def handle_call({:restart, id}, _from, state) do
    case state.plugins[id] do
      nil ->
        {:reply, not_found(id), state}

      plugin ->
        if runnable?(plugin) do
          state =
            state |> stop(id) |> update_in([:plugins, id], &%{&1 | failed: false, gave_up: nil})

          state = state |> reconcile() |> push()
          {:reply, {:ok, entry(state.plugins[id])}, state}
        else
          {:reply, {:error, "#{name(plugin)} is not enabled."}, state}
        end
    end
  end

  # A save the code before this release queued (one a release upgrade's suspend held in
  # the mailbox) did not say whether its session may use the shell, so it is taken as one
  # that may not: what it changes outside `exec` settings is saved, the rest refused.
  def handle_call({:save_settings, id, input}, from, state),
    do: handle_call({:save_settings, id, input, false}, from, state)

  def handle_call({:save_settings, id, input, shell?}, _from, state) do
    case state.plugins[id] do
      %{module: module, package: package} = plugin when module != nil or package != nil ->
        fields = fields(plugin)
        current = config(id)["settings"] || %{}

        input =
          case input do
            {:fill_missing, input} -> Map.drop(input, Map.keys(current))
            input -> input
          end

        input = Map.take(input, Enum.map(fields, & &1["key"]))

        # The marker a secret field shows keeps what is stored for it, if anything.
        input =
          for %{"key" => key, "secret" => true} <- fields, input[key] == @marker, reduce: input do
            input -> Map.put(input, key, current[key])
          end

        # A value saved as null goes back to the field's default.
        next = current |> Map.merge(input) |> Map.reject(fn {_key, value} -> value == nil end)

        with :ok <- exec_allowed(plugin, fields, current, next, shell?),
             :ok <- check_types(fields, input),
             :ok <- validate(module, Map.merge(defaults(fields), reveal(id, fields, next))),
             old = settings(plugin),
             {sealed, store_secrets} = seal(id, fields, next),
             {:saved, :ok} <- {:saved, update_config(id, &put_settings(&1, sealed))} do
          store_secrets.()
          state = state |> apply_settings(plugin, old) |> push()
          {:reply, {:ok, entry(state.plugins[id])}, state}
        else
          {:error, message} when is_binary(message) ->
            {:reply, {:error, %{"_tag" => "PluginSettingsInvalid", "message" => message}}, state}

          {:error, %{}} = refused ->
            {:reply, refused, state}

          # The settings document refused the save: nothing changed, the secrets neither.
          {:saved, error} ->
            {:reply, error, state}
        end

      _ ->
        {:reply, not_found(id), state}
    end
  end

  def handle_call({:subscribe, pid, ref}, _from, state) do
    watch({:list, pid}, ref)
    {:reply, list(wake_sandboxes(state)), state}
  end

  def handle_call({:subscribe_topic, pid, id, topic, ref}, _from, state) do
    watch({:topic, id, topic, pid}, ref)

    last =
      case :ets.lookup(@watchers, {:last, id, topic}) do
        [{_, value}] -> value
        [] -> nil
      end

    {:reply, {:ok, last}, state}
  end

  # A call without `terminal:operate` is recorded as it is let run, in the same step as
  # the decision, and the caller drops the record once it is out of the plugin's code.
  def handle_call({:context, id, method, shell?}, {pid, _} = from, state) do
    case state.plugins[id] do
      %{manifest: %{exec_calls: calls}} = plugin when not shell? ->
        if method in calls,
          do: {:reply, shell_required("#{name(plugin)}'s #{method}"), state},
          else: admit(handle_call({:context, id}, from, state), id, method, pid)

      _ ->
        admit(
          handle_call({:context, id}, from, state),
          id,
          method,
          if(shell?, do: nil, else: pid)
        )
    end
  end

  # What a plugin's MC part is called with, while it runs.
  def handle_call({:context, id}, _from, state) do
    reply =
      case state.plugins[id] do
        nil ->
          not_found(id)

        %{sup: nil} = plugin ->
          not_running(plugin)

        plugin ->
          if "extension" in plugin.kinds,
            do: {:ok, plugin.module, %{id: id, settings: settings(plugin), thread_id: nil}},
            else:
              {:error,
               %{"_tag" => "PluginCallFailed", "message" => "#{name(plugin)} answers no calls."}}
      end

    {:reply, reply, state}
  end

  # A package serves its files while it runs, and what the plugin list shows of it
  # (icon, screenshots, settings page) always.
  def handle_call({:file, id, path}, _from, state) do
    reply =
      case state.plugins[id] do
        nil ->
          not_found(id)

        %{package: nil} = plugin ->
          {:error,
           %{"_tag" => "PluginFileNotFound", "message" => "#{name(plugin)} has no files."}}

        plugin ->
          if plugin.sup != nil or path in shown_files(plugin),
            do: {:ok, plugin.files || plugin.package, revision(plugin)},
            else: not_running(plugin)
      end

    {:reply, reply, state}
  end

  @impl true
  def handle_cast({:worker, id, sup, pid}, state) do
    if current?(state, id, sup),
      do: {:noreply, put_in(state.refs[Process.monitor(pid)], {:worker, id, sup})},
      else: {:noreply, state}
  end

  # Sent by a worker started before an update in place, still queued. It does not say
  # which supervisor started it, and the plugin may have stopped and started again since,
  # so it is no one's. Workers the host already heard of are kept by `code_change/3`.
  def handle_cast({:worker, _id, _pid}, state), do: {:noreply, state}

  def handle_cast({:unsubscribe, pid, ref}, state) do
    unwatch({:list, pid}, ref)
    {:noreply, state}
  end

  def handle_cast({:unsubscribe_topic, pid, id, topic, ref}, state) do
    unwatch({:topic, id, topic, pid}, ref)
    {:noreply, state}
  end

  # Only a running plugin publishes: one sent as a plugin stopped, or after it was
  # removed, is not passed on.
  def handle_cast({:publish, id, topic, value}, state) do
    # A flow publishes as `flow:<flowId>` (`HalC2.Flows.Nodes.TopicPublish`).
    if match?(%{sup: sup} when sup != nil, state.plugins[id]) or
         String.starts_with?(id, "flow:") do
      for {{:topic, _, _, pid}, entry} <-
            :ets.match_object(@watchers, {{:topic, id, topic, :_}, :_}),
          do: HalC2.Watchers.tell(pid, entry, {:hal_c2_plugin_topic, node(), id, topic, value})

      :ets.insert(@watchers, {{:last, id, topic}, value})
    end

    {:noreply, state}
  end

  def handle_cast({:forget_flow, flow_id}, state) do
    forget_topics("flow:" <> flow_id)
    {:noreply, state}
  end

  def handle_cast({:provider_account, instance}, state) do
    tell_extensions(state, "threads:create", %{
      "type" => "provider.account",
      "instanceId" => instance
    })

    {:noreply, state}
  end

  def handle_cast({:provider_models, instances}, state) do
    tell_extensions(state, "providers:configure", %{
      "type" => "provider.models",
      "instanceIds" => instances
    })

    {:noreply, state}
  end

  def handle_cast(:sync_provider_routes, state) do
    sync_active_routes(state)
    {:noreply, state}
  end

  def handle_cast({:denied, id, permission}, state) do
    case state.plugins[id] do
      %{denied: denied} = plugin ->
        if permission in denied do
          {:noreply, state}
        else
          {:noreply,
           put_in(state.plugins[id], %{plugin | denied: denied ++ [permission]}) |> push()}
        end

      nil ->
        {:noreply, state}
    end
  end

  @impl true
  # The host's own writes and `plugins` records a client's save filtered
  # (`HalC2.Plugins.Host.seal_records/3`) reach the plugins here.
  def handle_info({:hal_c2_settings, _mc, _settings}, state) do
    state = reconcile(state)
    tell_extensions(state, "threads:create", %{"type" => "providers.changed"})
    {:noreply, push(state)}
  end

  def handle_info({:hal_c2_providers_changed, _mc}, state) do
    tell_extensions(state, "threads:create", %{"type" => "providers.changed"})
    {:noreply, state}
  end

  def handle_info({ref, built}, %{compiling: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, compiled(state, built)}
  end

  # The compile died, not the code it compiled, which the next scan tries again.
  def handle_info({:DOWN, ref, :process, _, reason}, %{compiling: %{ref: ref} = c} = state) do
    message = "The compile stopped: #{describe(reason)}"
    {:noreply, compiled(state, Map.new(c.keys, &{&1, {:busy, message}}))}
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    {owner, refs} = Map.pop(state.refs, ref)
    state = %{state | refs: refs}

    case owner do
      {:worker, id, sup} when is_map_key(state.plugins, id) ->
        if not current?(state, id, sup) or reason in [:normal, :shutdown] or
             match?({:shutdown, _}, reason) do
          {:noreply, state}
        else
          state =
            update_in(
              state.plugins[id],
              # `:noproc` means the worker died before its monitor was set up
              # (its start cast lost the race), so its own reason is not known.
              &%{
                &1
                | restarts: &1.restarts + 1,
                  last_error:
                    if(reason == :noproc and &1.last_error,
                      do: &1.last_error,
                      else: describe(reason)
                    )
              }
            )

          {:noreply, push(state)}
        end

      # Only a supervisor that gave up stops without being asked.
      {:supervisor, id} when is_map_key(state.plugins, id) ->
        plugin = state.plugins[id]
        Logger.warning("plugin #{id} stopped after crashing repeatedly: #{plugin.last_error}")
        clear_plugin_routes(id)
        state = put_in(state.plugins[id], %{plugin | sup: nil, failed: true, gave_up: pid})
        {:noreply, state |> sync() |> push()}

      nil ->
        :ets.match_delete(@watchers, {{:list, pid}, :_})
        :ets.match_delete(@watchers, {{:topic, :_, :_, pid}, :_})
        {:noreply, state}

      _gone ->
        {:noreply, state}
    end
  end

  # A running plugin's sandbox booted (`HalC2.Plugins.Sandbox`): its pure node types'
  # specs, until it boots again or the plugin stops. The listing is pushed, since a boot
  # after a refusal clears its `sandboxError`.
  def handle_info({:sandbox_specs, id, specs}, state),
    do: {:noreply, sandbox(state, id, %{pure_specs: specs, pure_down: nil}, &push/1)}

  # Its boot failed: its pure types say why (`why_missing/1`) until one boots.
  def handle_info({:sandbox_down, id, reason}, state),
    do: {:noreply, sandbox(state, id, %{pure_specs: %{}, pure_down: reason}, & &1)}

  def handle_info(:release_instances, state),
    do: {:noreply, release_instances(%{state | release_retry: nil})}

  def handle_info(:resync_after_code_change, state), do: {:noreply, sync(state)}

  def handle_info(_other, state), do: {:noreply, state}

  defp sandbox(state, id, fields, then) do
    case state.plugins[id] do
      %{sup: sup, pure: pure} = plugin when sup != nil and pure != nil ->
        put_in(state.plugins[id], Map.merge(plugin, fields)) |> sync() |> then.()

      _ ->
        state
    end
  end

  defp new_calls,
    do: :ets.new(@calls, [:named_table, :public, :set] ++ HalC2.Heir.option(@heir))

  defp new_scanned(name),
    do:
      :ets.new(
        name,
        [:named_table, :protected, :set, read_concurrency: true] ++ HalC2.Heir.option(@heir)
      )

  # A host updated in place by a release upgrade from before crashes were charged to the
  # supervisor that reported them: its workers are the running supervisors'. One from
  # before `threadsStay` has no table of declarations (`init/1` does not run again), and
  # `sync/1` would crash on it: it is made and filled here, since the servers that resume
  # before this one, or never stopped, read it (`threads_stay?/1`), and one left empty
  # would let the threads of a plugin leave. One from before its tables had an heir hands
  # them to it now.
  #
  # `sync/1` cannot run in here: it asks the provider plugins' supervisors and the
  # flows' streams, which the release handler may hold suspended until every server has
  # taken its new code, so the upgrade would wait on them until it timed out. The host
  # fills its other tables once it resumes.
  @impl true
  def code_change(_old, state, _extra) do
    if :ets.whereis(@calls) == :undefined, do: new_calls()

    for name <- @scanned do
      if :ets.whereis(name) == :undefined,
        do: new_scanned(name),
        else: :ets.setopts(name, HalC2.Heir.option(@heir))
    end

    plugins =
      Map.new(state.plugins, fn {id, plugin} ->
        {id,
         plugin
         |> Map.put_new(:gave_up, nil)
         |> Map.put_new(:compile_check, nil)
         |> Map.put_new(:bundled_package, false)
         |> Map.put_new(:passed_over, nil)
         |> Map.put_new(:replaces_bundled, nil)
         |> Map.put_new(:migration_held, false)
         |> Map.put_new(:pure, nil)
         |> Map.put_new(:pure_specs, %{})
         |> Map.put_new(:pure_down, nil)}
      end)

    refs =
      Map.new(state.refs, fn
        {ref, {:worker, id}} -> {ref, {:worker, id, plugins[id][:sup]}}
        entry -> entry
      end)

    # One from before instances were released has no retry of a refused release, and one
    # from before updates compiled apart is compiling none.
    state = state |> Map.put_new(:release_retry, nil) |> Map.put_new(:compiling, nil)
    sync_stays(plugins)
    send(self(), :resync_after_code_change)
    {:ok, %{state | plugins: plugins, refs: refs}}
  end

  # One `HalC2.Watchers` entry per watched list or topic, so dropping one leaves the others.
  defp watch(key, ref) do
    entry =
      case :ets.lookup(@watchers, key) do
        [{_, entry}] -> entry
        [] -> nil
      end

    :ets.insert(@watchers, {key, HalC2.Watchers.add_entry(entry, watcher(key), ref)})
  end

  defp unwatch(key, ref) do
    with [{_, entry}] <- :ets.lookup(@watchers, key) do
      case HalC2.Watchers.remove_entry(entry, ref) do
        nil -> :ets.delete(@watchers, key)
        entry -> :ets.insert(@watchers, {key, entry})
      end
    end
  end

  defp watcher({:list, pid}), do: pid
  defp watcher({:topic, _id, _topic, pid}), do: pid
  defp watcher({:last, _id, _topic}), do: nil

  # --- discovery ----------------------------------------------------------------------

  # Looks at the plugins directory again for the `{from, what}` that asked. New code never
  # loads under a process of the version it replaces (hal-c2/hal-c2#3618), and compiling
  # loads: with such a process running, what changed is compiled in a VM of its own
  # meanwhile, and this one goes on serving the version that runs. One compile runs at a
  # time: who asks during it is answered after it too, as it looks at the directory again
  # when it ends.
  defp look(%{compiling: %{asked: asked} = compiling} = state, who),
    do: %{state | compiling: %{compiling | asked: [who | asked]}}

  defp look(state, who), do: look(state, %{@here | here: false}, [who])

  defp look(state, ready, asked) do
    found = find(state, ready)
    waiting = Enum.filter(found, &to_compile?/1)

    cond do
      waiting == [] ->
        state |> commit(found) |> looked(asked)

      replaces_running?(state, found, waiting) ->
        compile_apart(state, found, waiting, ready, asked)

      true ->
        state
        |> commit(find(state, %{ready | here: true, copies: copies(found)}))
        |> looked(asked)
    end
  end

  defp looked(state, asked) do
    state = state |> reconcile() |> push()

    for {from, what} <- asked do
      GenServer.reply(
        from,
        case what do
          :list -> list(state)
          {:installed, id} -> {:ok, %{"plugin" => Enum.find(list(state), &(&1["id"] == id))}}
        end
      )
    end

    state
  end

  # Whether loading what `waiting` compiles to could put new code under a process that
  # runs: this scan replaces or removes a running plugin, or finds a plugin file, whose
  # modules and id are known only once it compiled.
  defp replaces_running?(state, found, waiting) do
    kept = MapSet.new(found, &{&1.id, &1.hash})
    running = for {id, %{sup: sup} = plugin} <- state.plugins, sup != nil, do: {id, plugin.hash}

    running != [] and
      (Enum.any?(waiting, &(&1.package == nil)) or not Enum.all?(running, &(&1 in kept)))
  end

  defp compile_apart(state, found, waiting, ready, asked) do
    targets =
      for plugin <- waiting, do: {{plugin.file, plugin.hash}, kind(plugin), plugin.sources}

    %{ref: ref} =
      Task.Supervisor.async_nolink(@shapes, HalC2.Plugins.CompileCheck, :build, [targets])

    keys = Enum.map(targets, &elem(&1, 0))
    ready = %{ready | copies: copies(found)}
    %{state | compiling: %{ref: ref, keys: keys, ready: ready, asked: asked}}
  end

  # The directory may have changed while it compiled, so it is looked at again: what is
  # there now and compiled is taken, and what is newer yet compiles in turn.
  defp compiled(%{compiling: %{ready: ready, asked: asked}} = state, built) do
    ready = %{ready | built: Map.merge(ready.built, built)}
    look(%{state | compiling: nil}, ready, asked)
  end

  defp kind(%{package: nil}), do: :file
  defp kind(_plugin), do: :package

  # The copies `find/2` staged, for a look that follows to take instead of its own.
  defp copies(found),
    do:
      for(
        %{files: files} = p when files != nil <- found,
        into: %{},
        do: {{p.file, p.hash}, files}
      )

  # What is in the plugins directory now, with the bundled plugins it leaves standing: new
  # and changed files and packages compiled, unchanged ones as they are. Nothing stops or
  # starts, and with `here` false in `ready` nothing loads either: `ready.built` holds
  # what is compiled already, and what is not yet waits (`to_compile?/1`).
  defp find(state, ready) do
    previous = Enum.group_by(Map.values(state.plugins), & &1.file)

    files =
      state.dir
      |> Path.join("*.ex")
      |> Path.wildcard()
      |> Enum.flat_map(&load(&1, previous[&1] || [], ready))

    # A bundled plugin stands in unless a file replaces it (an update), which then
    # counts as that bundled plugin: on by default, and run as the core knows it.
    bundled = Enum.map(HalC2.Plugins.Bundled.modules(), &bundled/1)
    ids = MapSet.new(bundled, & &1.id)

    # The bundled packages (`HalC2.Plugins.Bundled.package_dirs/0`) ship with the
    # MC. A package of the user's with the same id replaces one only when its
    # version is newer (`passed_over/2`); a plugin file with the same id replaces
    # one whatever its version. Removing the replacement brings the bundled one back.
    shipped = Map.new(HalC2.Plugins.Bundled.package_dirs(), &{Path.basename(&1), version(&1)})

    {home, passed} =
      state.dir
      |> Package.dirs()
      |> Enum.map(&{&1, passed_over(&1, shipped)})
      |> Enum.split_with(fn {_, passed} -> passed == nil end)

    packages =
      Enum.flat_map(home, fn {dir, _} ->
        load_package(dir, previous[dir] || [], ids, {false, shipped[Path.basename(dir)]}, ready)
      end)

    replaced = MapSet.new(files ++ packages, & &1.id)

    # A package whose staged copy was passed over (`load_copy/6`) says why as the others do.
    passed =
      for {dir, why} <- passed ++ home,
          id = Path.basename(dir),
          why = why || (id not in replaced && passed_over(dir, shipped)),
          why,
          into: %{},
          do: {id, why}

    bundled_packages =
      for dir <- HalC2.Plugins.Bundled.package_dirs(),
          not MapSet.member?(replaced, Path.basename(dir)),
          plugin <- load_package(dir, previous[dir] || [], ids, {true, nil}, ready),
          do: %{plugin | passed_over: passed[plugin.id]}

    packages =
      Enum.map(packages, &%{&1 | replaces_bundled: Map.get(shipped, &1.id)})

    loaded = files ++ packages ++ bundled_packages
    loaded = Enum.map(loaded, &%{&1 | bundled: MapSet.member?(ids, &1.id)})
    loaded ++ Enum.reject(bundled, fn b -> Enum.any?(loaded, &(&1.id == b.id)) end)
  end

  # Takes in what `find/2` found, in one step of this server: stops plugins whose file is
  # gone or whose code was replaced, and only then loads the code that replaces it.
  defp commit(state, loaded) do
    kept = MapSet.new(loaded, &{&1.id, &1.hash})

    state =
      Enum.reduce(state.plugins, state, fn {id, plugin}, state ->
        if MapSet.member?(kept, {id, plugin.hash}), do: state, else: stop(state, id)
      end)

    {others, loaded} =
      loaded
      |> Enum.map(&load_code(&1, state.plugins[&1.id]))
      |> Enum.split_with(&(&1.id == nil))

    for %{file: file} <- others do
      Logger.warning(
        "#{Path.basename(file)} is not a plugin: none of its modules implements a plugin behaviour"
      )
    end

    for plugin <- loaded, do: say_failed(plugin, state.plugins[plugin.id])

    plugins =
      Map.new(loaded, fn plugin ->
        case state.plugins[plugin.id] do
          # The same code keeps running, but from where it is now: an identical
          # replacement removed leaves the bundled package in its place (#1980).
          %{hash: hash} = old when hash == plugin.hash ->
            {plugin.id,
             %{
               old
               | reload_error: plugin.reload_error,
                 file: plugin.file,
                 package: plugin.package,
                 bundled_package: plugin.bundled_package,
                 passed_over: plugin.passed_over,
                 replaces_bundled: plugin.replaces_bundled
             }}

          _ ->
            {plugin.id, plugin}
        end
      end)

    Enum.each(plugins, fn {id, plugin} -> revoke_dropped(id, plugin) end)
    plugins = migrate(plugins)
    drop_copies(plugins)
    %{state | plugins: plugins}
  end

  # Why the package at `dir` in the plugins directory does not replace the bundled
  # package with its id (`shipped`: id => the bundled one's version), or nil when it
  # does or none ships. Only a newer version replaces one: every bundled package
  # keeps the version it started with, so a copy installed from the checkout or an
  # older MC would otherwise go on running in place of every fix after it (#2158).
  defp passed_over(dir, shipped) do
    id = Path.basename(dir)

    with {:ok, bundled} <- Map.fetch(shipped, id),
         ours = version(dir),
         false <- newer?(ours, bundled) do
      %{
        "version" => ours,
        "reason" =>
          if(ours,
            do: "version #{ours} is not newer than the bundled #{bundled}",
            else: "its plugin.json gives no version"
          )
      }
    else
      _ -> nil
    end
  end

  defp newer?(ours, bundled) do
    with true <- is_binary(ours) and is_binary(bundled),
         {:ok, ours} <- Version.parse(ours),
         {:ok, bundled} <- Version.parse(bundled),
         do: Version.compare(ours, bundled) == :gt,
         else: (_ -> false)
  end

  # The version a package's `plugin.json` gives, read without the checks `Package.read/1`
  # makes, which the scan makes of the package that loads. `dir` is a package directory
  # the scan listed itself (the bundled root or `<home>/plugins`), never a client's path.
  # sobelow_skip ["Traversal.FileModule"]
  defp version(dir) do
    with {:ok, text} <- File.read(Path.join(dir, "plugin.json")),
         {:ok, %{"version" => version}} when is_binary(version) <-
           HalC2.TextJSON.decode_file(text),
         do: version,
         else: (_ -> nil)
  end

  # A bundled package's upgrade migration (`HalC2.Plugins.Migration`), once, on
  # the first scan that has it: the old core feature's settings move into its
  # own, it is turned on when the user used the feature, and it is granted
  # exactly what the feature exercised. A document the MC cannot read refuses
  # the save, as every save is refused then; the next scan tries again.
  # Until one saves, its package is held (`migration_held`): the choice it
  # would have recorded — off, for a user who turned the old feature off —
  # is not in the settings, so the package's own default must not start it.
  # While the document the MC started with still cannot be read
  # (`HalC2.Settings.unreadable?/0`) the settings say nothing about what the
  # file holds, so that choice is unknown and its package is held then too.
  defp migrate(plugins) do
    Map.new(plugins, fn {id, plugin} ->
      {id, %{plugin | migration_held: migration_held?(id, plugin)}}
    end)
  end

  defp migration_held?(id, %{bundled_package: true} = plugin) do
    case plugin.manifest[:migration] do
      nil ->
        false

      migration ->
        asked = Enum.map(permissions(plugin), & &1["id"])
        meta? = meta_used?(migration)
        migrate_doc = &HalC2.Plugins.Migration.apply(&1, id, migration, asked, meta?)

        HalC2.Settings.unreadable?() or
          (match?({:migrated, _}, migrate_doc.(HalC2.Settings.settings())) and
             not match?(
               {:ok, _},
               HalC2.Settings.update(fn settings -> elem(migrate_doc.(settings), 1) end)
             ))
    end
  end

  defp migration_held?(_id, _plugin), do: false

  # A bundled package whose migration this scan has yet to save (or cannot
  # yet read the settings for): the choice it records — off, for a user who
  # turned the old feature off — is not in the settings yet, so the package
  # only looks runnable on its own default. Compiling runs its code, so it
  # waits like a package that is off: `migrate/1` settles the choice later
  # in the scan, and `start/2` compiles it then if it stays runnable.
  defp migration_pending?(%{bundled_package: true, manifest: manifest, id: id} = plugin) do
    case manifest[:migration] do
      nil ->
        false

      migration ->
        asked = Enum.map(permissions(plugin), & &1["id"])

        HalC2.Settings.unreadable?() or
          match?(
            {:migrated, _},
            HalC2.Plugins.Migration.apply(
              HalC2.Settings.settings(),
              id,
              migration,
              asked,
              meta_used?(migration)
            )
          )
    end
  end

  defp migration_pending?(_plugin), do: false

  # Whether the store holds meta under one of the migration's prefixes: the old
  # feature's own data (a push registration, say), which no migration moves.
  defp meta_used?(migration) do
    prefixes = migration[:from_store_meta] || []

    prefixes != [] and Process.whereis(HalC2.Store) != nil and
      Enum.any?(prefixes, &(HalC2.Store.metas(HalC2.Store.path(), &1) != %{}))
  end

  # A version that stops asking for a permission gives it up, so a later one that
  # asks again waits for the user like any new permission.
  defp revoke_dropped(_id, %{problem: {_, _}}), do: :ok

  defp revoke_dropped(id, plugin) do
    granted = granted(id)
    kept = Enum.filter(granted, &(&1 in Enum.map(permissions(plugin), fn p -> p["id"] end)))
    if kept != granted, do: update_config(id, &Map.put(&1, "granted", kept)), else: :ok
  end

  # Loads what `plugin` was compiled to elsewhere, now that `old`, the version before it,
  # has stopped. One whose code this VM refuses (`@on_load`) leaves the old one to start
  # again.
  defp load_code(%{hash: hash} = plugin, %{hash: hash}), do: plugin

  defp load_code(%{binaries: binaries, file: file} = plugin, old) do
    refused =
      Enum.find_value(binaries, fn {module, binary} ->
        with false <- current?(module, binary),
             {:error, reason} <- load_binary(module, file, binary),
             do: "#{inspect(module)} could not be loaded: #{inspect(reason)}",
             else: (_loaded -> nil)
      end)

    cond do
      refused ->
        previous = if old && old.file == file, do: [old], else: []
        unload(binaries)
        restore(previous)
        blank = fn -> %{blank(plugin.id, file, plugin.hash) | package: plugin.package} end
        hd(failed(previous, refused, blank))

      # The manifest of a plugin file was read where it compiled, which is not this MC.
      plugin.package == nil and plugin.module != nil and binaries != [] ->
        case manifest(plugin.module) do
          %{id: id} = manifest when id == plugin.manifest.id -> %{plugin | manifest: manifest}
          _ -> plugin
        end

      true ->
        plugin
    end
  end

  # A process of this server's plugins that is still in code two versions old is stopped:
  # a module has room for one version before the current.
  defp load_binary(module, file, binary) do
    purge(module, file)
    :code.load_binary(module, String.to_charlist(file), binary)
  end

  defp load(file, previous, ready) do
    source = File.read!(file)
    hash = :crypto.hash(:sha256, source)
    blank = fn -> blank(Path.basename(file, ".ex"), file, hash) end

    case previous do
      [%{hash: ^hash} | _] ->
        Enum.map(previous, &%{&1 | reload_error: nil})

      _ ->
        case built(ready, %{blank.() | sources: [file]}, previous) do
          # No plugin, so it has no id and is not listed, but other code may call it.
          {:ok, modules, []} ->
            [%{blank.() | id: nil, binaries: modules}]

          {:ok, modules, plugins} ->
            for {module, kinds, manifest} <- plugins,
                do: %{plugin(module, kinds, manifest, file, hash) | binaries: modules}

          {:waits, plugin} ->
            previous ++ [plugin]

          {_, message} ->
            failed(previous, message, blank)
        end
    end
  end

  # A package's manifest, then its `mc/` sources, compiled in name order to at most
  # one plugin module; a package without sources is UI parts only. Compiling runs
  # the package's code, so a package compiles only once the user let it run: one
  # that is off or waits for consent compiles when it starts (`start/2`).
  # `shipped` is the version of the bundled package a package in the plugins directory
  # would replace, which it then must be newer than; nil when it replaces none.
  defp load_package(dir, previous, bundled, {bundled_package, _shipped} = from, ready) do
    id = Path.basename(dir)

    case {Package.read(dir), previous} do
      {{:ok, _, _, hash}, [%{hash: hash} | _]} ->
        Enum.map(previous, &%{&1 | reload_error: nil, bundled_package: bundled_package})

      {{:error, _, hash}, [%{hash: hash} | _]} ->
        Enum.map(previous, &%{&1 | bundled_package: bundled_package})

      {{:ok, _, _, hash}, _} ->
        case staged(ready, id, dir, hash) do
          {:ok, copy} ->
            load_copy(id, dir, copy, previous, bundled, from, ready)

          # The package changed under the copy (an install replacing it), or the cache
          # could not take it: the version that ran stays, and a rescan loads it again.
          # The failure keeps no hash, so a rescan of the same package retries the copy.
          {:error, message} ->
            failed(previous, message, fn ->
              %{blank(id, dir, nil) | package: dir, bundled_package: bundled_package}
            end)
        end

      {{:error, message, hash}, _} ->
        failed(previous, message, fn ->
          %{blank(id, dir, hash) | package: dir, bundled_package: bundled_package}
        end)
    end
  end

  # `copy` is the staged copy `stage/2` made under the MC's cache, never a client's path.
  # sobelow_skip ["Traversal.FileModule"]
  defp load_copy(id, dir, copy, previous, bundled, {bundled_package, shipped}, ready) do
    case Package.read(copy) do
      # The scan read the folder's version before copying it; checked again on the copy
      # that would run, a folder changed meanwhile to a version no newer is passed over.
      {:ok, manifest, _, _} when shipped != nil ->
        if newer?(manifest.version, shipped) do
          load_copy(id, dir, copy, previous, bundled, {bundled_package, nil}, ready)
        else
          File.rm_rf(Path.dirname(copy))
          []
        end

      {:ok, manifest, sources, hash} ->
        plugin = %{
          blank(id, dir, hash)
          | manifest: manifest,
            sources: sources,
            package: dir,
            files: copy,
            pure: Package.pure(copy),
            bundled: MapSet.member?(bundled, id),
            bundled_package: bundled_package,
            problem: api_problem(manifest.api_version)
        }

        if to_compile?(plugin), do: compile_package(plugin, previous, ready), else: [plugin]

      {:error, message, hash} ->
        File.rm_rf(Path.dirname(copy))

        failed(previous, message, fn ->
          %{blank(id, dir, hash) | package: dir, bundled_package: bundled_package}
        end)
    end
  end

  # Whether `plugin` has sources that are to run and are not compiled: a package the user
  # let run, or a plugin file.
  defp to_compile?(%{sources: []}), do: false
  defp to_compile?(%{package: nil}), do: true
  defp to_compile?(plugin), do: runnable?(plugin) and not migration_pending?(plugin)

  # The package compiled; when it does not, `failed/3` keeps the version that ran.
  # One refused for a call running under it keeps that version and its hash, which
  # differs from the new package's, so the next scan tries the new one again.
  defp compile_package(plugin, previous, ready) do
    with :ok <- unscoped_calls(plugin),
         {:ok, modules, {module, kinds}} <- built(ready, plugin, previous) do
      [%{plugin | module: module, kinds: kinds, binaries: modules, sources: []}]
    else
      {:waits, plugin} ->
        [plugin]

      {:busy, message} ->
        failed(previous, message, fn -> %{plugin | sources: [], hash: nil} end)

      {:error, message} ->
        failed(previous, message, fn -> %{plugin | sources: []} end)
    end
  end

  # What `plugin` compiled to elsewhere, or compiles to here, where that loads it; else it
  # waits.
  defp built(%{built: built, here: here}, plugin, previous) do
    key = {plugin.file, plugin.hash}

    case built do
      %{^key => result} ->
        result

      _ when here ->
        with {:error, _} = failed <- build(kind(plugin), plugin.sources) do
          restore(previous)
          failed
        end

      _ ->
        {:waits, plugin}
    end
  end

  @doc false
  # The `sources` of a `:package` or a plugin `:file` compiled in this VM, which loads
  # them: `{:ok, modules, plugin}`, `modules` being `{module, binary}` and `plugin` the
  # package's `{module, kinds}` or the file's list of `{module, kinds, manifest}`, or
  # `{:error, message}`. It runs in this server or in a VM of its own
  # (`HalC2.Plugins.CompileCheck.build/1`).
  def build(:package, sources) do
    with {:ok, modules} <- compile_all(sources),
         {:ok, module, kinds} <- package_module(modules) |> unload_unless_ok(modules),
         do: {:ok, modules, {module, kinds}}
  end

  def build(:file, [file]) do
    with {:ok, modules} <- compile(file) do
      {:ok, modules,
       for(
         {module, _} <- modules,
         (kinds = kinds(module)) != [],
         do: {module, kinds, manifest(module)}
       )}
    end
  end

  # A call runs the module loaded when it dispatches, not the one the host decided on.
  # A version that marks a method exec, loaded while a call of it the host let run
  # without `terminal:operate` is under way, would run that method without the scope
  # (hal-c2/hal-c2#1817), so it does not load until those calls end. This server asks in
  # the same step as it loads the version, and lets calls run itself: none is meanwhile.
  defp unscoped_calls(%{id: id, manifest: %{exec_calls: [_ | _] = exec}} = plugin) do
    for {ref, _, _, pid} <- :ets.tab2list(@calls),
        not Process.alive?(pid),
        do: :ets.delete(@calls, ref)

    case for([method] <- :ets.match(@calls, {:_, id, :"$1", :_}), method in exec, do: method)
         |> Enum.uniq() do
      [] ->
        :ok

      methods ->
        {:busy,
         "#{name(plugin)}'s #{Enum.join(methods, ", ")} is running for a session without " <>
           "terminal:operate, which this version needs for it: it loads once that call ends."}
    end
  end

  defp unscoped_calls(_plugin), do: :ok

  # A version of a package loads from a copy of its directory, which then serves its
  # files: clients get the version that runs, whatever the directory holds since.
  # Each copy sits in a directory named for the package, as the manifest's id must be.
  defp staged(%{copies: copies}, id, dir, hash) do
    key = {dir, hash}

    case copies do
      %{^key => copy} -> {:ok, copy}
      _ -> stage(id, dir)
    end
  end

  defp stage(id, dir) do
    copy = Path.join([copies_dir(), id, "#{System.unique_integer([:positive])}", id])

    case Package.copy(dir, copy) do
      :ok ->
        {:ok, copy}

      {:error, _} = error ->
        File.rm_rf(Path.dirname(copy))
        error
    end
  end

  defp copies_dir, do: Path.join(HalC2.Paths.cache_dir(), "plugin-packages")

  # Removes the copies no loaded version serves.
  defp drop_copies(plugins) do
    kept = MapSet.new(for {_, %{files: files}} <- plugins, files != nil, do: Path.dirname(files))

    for copy <- Path.wildcard(Path.join(copies_dir(), "*/*")),
        not MapSet.member?(kept, copy),
        do: File.rm_rf(copy)
  end

  # A file or package that did not load: the version that loaded (its code, or a
  # package of UI parts only) keeps running, and the next scan tries again; without
  # one it is listed with the reason.
  defp failed(previous, message, blank) do
    case previous do
      [old | _]
      when old.module != nil or (old.files != nil and old.sources == [] and old.problem == nil) ->
        Enum.map(previous, &%{&1 | reload_error: message})

      _ ->
        [%{blank.() | problem: {:load, message}}]
    end
  end

  # Logs why `plugin` did not load; `old` is what was listed before.
  defp say_failed(%{reload_error: message} = plugin, _old) when message != nil,
    do: say_failed(plugin.file, message)

  defp say_failed(%{hash: hash}, %{hash: hash}) when hash != nil, do: :ok
  defp say_failed(%{problem: {:load, message}, file: file}, _old), do: say_failed(file, message)
  defp say_failed(%{}, _old), do: :ok

  defp say_failed(file, message),
    do: Logger.warning("plugin #{Path.basename(file)} did not load: #{message}")

  defp compile_all(sources) do
    Enum.reduce_while(sources, {:ok, []}, fn source, {:ok, modules} ->
      case compile(source) do
        {:ok, compiled} ->
          {:cont, {:ok, modules ++ compiled}}

        {:error, message} ->
          unload(modules)
          {:halt, {:error, "mc/#{Path.basename(source)}: #{message}"}}
      end
    end)
  end

  # The modules a package compiled before one of its files failed: none of the new
  # version may run, so they are unloaded and `restore/1` loads the old ones again.
  defp unload(modules) do
    for {module, _} <- modules, :code.soft_purge(module), do: :code.delete(module)
  end

  defp unload_unless_ok({:error, _} = error, modules) do
    unload(modules)
    error
  end

  defp unload_unless_ok(ok, _modules), do: ok

  @doc false
  # Also the rule `CompileCheck` checks a package by.
  def package_module(modules) do
    case for({module, _} <- modules, (kinds = kinds(module)) != [], do: {module, kinds}) do
      [] when modules == [] ->
        {:ok, nil, []}

      [] ->
        {:error,
         "mc/ has no module that implements a plugin behaviour, such as HalC2.Plugins.Extension."}

      [{module, kinds}] ->
        {:ok, module, kinds}

      many ->
        {:error,
         "mc/ has more than one plugin module (#{Enum.map_join(many, ", ", &inspect(elem(&1, 0)))}); a package has one."}
    end
  end

  # The file's last good modules are loaded again wherever the code now loaded is not
  # theirs: a module that failed to compile is unloaded, and one a refused update loaded
  # is current (`unload/1` cannot delete it while the last good code, now the module's old
  # code, is still being run). Loading needs the old code gone, so a process still in it is
  # killed: running the last good version is worth more than finishing a call in it, and
  # its supervisor starts it again.
  defp restore([]), do: :ok

  defp restore([%{file: file, binaries: binaries} | _]) do
    for {module, binary} <- binaries, not current?(module, binary) do
      load_binary(module, file, binary)
      # The refused version is now the old code; a process still in it would keep the
      # next update from loading.
      purge(module, file)
    end
  end

  defp purge(module, file) do
    unless :code.soft_purge(module) do
      Logger.warning(
        "plugin #{Path.basename(file)}: stopping processes still in #{inspect(module)}"
      )

      :code.purge(module)
    end
  end

  defp current?(module, binary) do
    with true <- :code.is_loaded(module) != false,
         {:ok, {^module, md5}} <- :beam_lib.md5(binary) do
      md5 == module.module_info(:md5)
    else
      _ -> false
    end
  end

  defp compile(file) do
    if Application.get_env(:hal_c2, :plugin_compile_cache, false),
      do: compile_cached(file),
      else: compile_now(file)
  end

  # With `:plugin_compile_cache` set, a source compiled before is not compiled again: the
  # modules it gave are loaded, unless they are the code loaded already. It is for a test
  # suite that loads the same package afresh in every test (hal-c2/hal-c2#2679), and is
  # off otherwise, as a source whose compile-time code reads anything besides itself
  # (`__DIR__`, a file, the environment) would compile differently again. `file` is a
  # source of a package the host's own scan found, the file `compile_now/1` would compile,
  # never a client's path.
  # sobelow_skip ["Traversal.FileModule"]
  defp compile_cached(file) do
    case File.read(file) do
      {:ok, source} ->
        key = {__MODULE__, :compiled, :crypto.hash(:sha256, source)}

        case :persistent_term.get(key, nil) do
          nil ->
            result = compile_now(file)
            with {:ok, modules} <- result, do: HalC2.PersistentTerm.put(key, modules)
            result

          modules ->
            for {module, binary} <- modules,
                not current?(module, binary),
                do: load_binary(module, file, binary)

            {:ok, modules}
        end

      {:error, _} ->
        compile_now(file)
    end
  end

  defp compile_now(file) do
    {result, diagnostics} =
      Code.with_diagnostics([log: false], fn ->
        try do
          {:ok, Code.compile_file(file)}
        rescue
          e -> {:error, Exception.message(e)}
        catch
          # A module body or macro that throws or exits as it compiles is a
          # package that does not load, not a reason to take the host down.
          kind, reason -> {:error, Exception.format_banner(kind, reason)}
        end
      end)

    case {result, Enum.find(diagnostics, &(&1.severity == :error))} do
      {{:error, _}, %{message: message}} -> {:error, message}
      _ -> result
    end
  end

  defp kinds(module) do
    behaviours = Keyword.get_values(module.module_info(:attributes), :behaviour) |> List.flatten()
    Enum.uniq(for behaviour <- behaviours, kind = @kinds[behaviour], do: kind)
  end

  defp manifest(module), do: safely(fn -> module.manifest() end)

  defp plugin(module, kinds, manifest, file, hash) do
    case manifest do
      %{id: id} = manifest ->
        %{
          blank(to_string(id), file, hash)
          | module: module,
            kinds: kinds,
            manifest: manifest,
            problem: api_problem(manifest[:api_version])
        }

      other ->
        id = module |> Module.split() |> List.last() |> Macro.underscore()

        message =
          "#{inspect(module)}.manifest/0 must return a map with an id, got #{inspect(other)}"

        %{blank(id, file, hash) | kinds: kinds, problem: {:load, message}}
    end
  end

  defp api_problem(@api_version), do: nil

  defp api_problem(api) when is_integer(api) and api < @api_version,
    do:
      {:incompatible,
       "Built for plugin API #{api}, which this MC no longer offers (it offers #{@api_version})."}

  defp api_problem(api),
    do:
      {:incompatible,
       "Needs plugin API #{inspect(api)}. Update the MC first (it offers #{@api_version})."}

  defp bundled(module) do
    %{id: id} = manifest = module.manifest()

    %{
      blank(id, nil, :bundled)
      | module: module,
        kinds: ["providerAdapter"],
        manifest: manifest,
        bundled: true
    }
  end

  defp blank(id, file, hash) do
    %{
      id: id,
      file: file,
      hash: hash,
      module: nil,
      # The file's compiled modules, `{module, binary}`, to restore after a failed reload.
      binaries: [],
      kinds: [],
      manifest: %{},
      problem: nil,
      reload_error: nil,
      sup: nil,
      failed: false,
      gave_up: nil,
      restarts: 0,
      last_error: nil,
      bundled: false,
      # A package that ships with the MC (`HalC2.Plugins.Bundled.package_dirs/0`),
      # as opposed to one in the user's plugins directory.
      bundled_package: false,
      # For a bundled package, the package of the user's with its id that does not
      # replace it, `%{"version", "reason"}`; for a package of the user's, the version
      # of the bundled package it replaces.
      passed_over: nil,
      replaces_bundled: nil,
      # Its bundled migration ran against the settings but could not be saved,
      # or the settings cannot be read yet, so the choice it would have
      # recorded is not there yet; held back from starting on a default that
      # choice was about to overrule.
      migration_held: false,
      # The package's directory, for a plugin package, and the copy of it this version
      # loaded from and serves files from.
      package: nil,
      files: nil,
      # The package's `mc/` sources while they wait to be compiled.
      sources: [],
      # The copy's `pure/` directory, which its sandbox runs (`HalC2.Plugins.Sandbox`),
      # and the specs of the node types there, as the sandbox last said when it booted.
      pure: nil,
      pure_specs: %{},
      # What its sandbox said when its last boot failed, until one boots.
      pure_down: nil,
      # The permissions host calls were refused for, since it was last enabled.
      denied: [],
      # What the last `plugins.compile` of this version found, as the listing shows it.
      compile_check: nil
    }
  end

  # --- running ------------------------------------------------------------------------

  defp runnable?(plugin) do
    (plugin.module != nil or plugin.package != nil) and plugin.problem == nil and
      not plugin.migration_held and enabled?(plugin) and consented?(plugin)
  end

  # A package runs only with every permission it asks for granted, so an update
  # that asks for more waits for the user.
  defp consented?(%{package: nil}), do: true

  defp consented?(plugin),
    do: Enum.all?(permissions(plugin), &(&1["id"] in granted(plugin.id)))

  defp consent_required(plugin, missing) do
    labels = Enum.map_join(missing, "; ", &String.downcase(Package.permission_label(&1)))

    %{
      "_tag" => "PluginConsentRequired",
      "message" => "#{name(plugin)} needs your approval to: #{labels}.",
      "permissions" => missing
    }
  end

  # Enabling is refused, and the plugin left off, when its code refuses the settings it
  # would start on; the user changes them, still off, and turns it on again.
  defp turn_off_refused(state, plugin, message) do
    case update_config(plugin.id, &Map.put(&1, "enabled", false)) do
      :ok ->
        state = put_in(state.plugins[plugin.id], %{plugin | failed: false, last_error: nil})
        state = state |> reconcile() |> push()

        {:reply,
         {:error, %{"_tag" => "PluginSettingsInvalid", "message" => refused(plugin, message)}},
         state}

      {:error, error} ->
        {:reply, {:error, error}, state}
    end
  end

  defp refused(plugin, message),
    do:
      "#{name(plugin)} does not run on its saved settings: #{message} " <>
        "Change that in its settings, then turn it on."

  defp not_running(plugin),
    do: {:error, %{"_tag" => "PluginNotRunning", "message" => "#{name(plugin)} is not running."}}

  # Bundled plugins are on until the user turns them off; others the other way
  # round. A manifest's `defaultEnabled` counts only for a package that ships
  # with the MC, keyed on its id, so a package replacing a bundled one keeps
  # the default and no other package can turn itself on. What the user chose,
  # once saved, wins over either default.
  defp enabled?(plugin) do
    case config(plugin.id)["enabled"] do
      true -> true
      false -> false
      _ -> plugin.bundled or default_enabled?(plugin)
    end
  end

  defp default_enabled?(plugin),
    do:
      plugin.manifest[:default_enabled] == true and
        plugin.id in HalC2.Plugins.Bundled.packages()

  # Starts what is enabled and stopped (unless it failed), stops what is not enabled.
  defp reconcile(state) do
    state.plugins
    |> Enum.reduce(state, fn {id, plugin}, state ->
      cond do
        plugin.sup != nil and not runnable?(plugin) -> stop(state, id)
        plugin.sup == nil and not plugin.failed and runnable?(plugin) -> start(state, plugin)
        true -> state
      end
    end)
    |> sync()
    |> release_instances()
  end

  # A plugin's provider instances (`HalC2.Plugins.Host.provider_instances/3`) last only
  # while it is installed, on and granted `providers:configure`: once it is turned off,
  # removed or updated to stop asking, the ones its record names leave the settings
  # document with the record, noted as released for the plugin to add again when it is
  # back on. (The save that deletes one of them takes its id out of the record itself:
  # `HalC2.Plugins.Host.seal_records/3`.) Every settings change comes back here, so one
  # an instance's own save raced past is taken out by the next; a release the settings
  # could not save (a file that is not JSON, a failed write) is tried again.
  defp release_instances(state) do
    keep =
      for {id, plugin} <- state.plugins,
          enabled?(plugin),
          "providers:configure" in granted(id),
          into: MapSet.new(),
          do: id

    sync_active_routes(state)

    release = fn settings ->
      Enum.reduce(settings["plugins"] || %{}, settings, fn {id, _config}, settings ->
        case HalC2.Plugins.Host.added_instances(settings, id) do
          [] ->
            settings

          ids ->
            if MapSet.member?(keep, id),
              do: settings,
              else:
                settings
                |> Map.update("providerInstances", %{}, &Map.drop(&1, ids))
                |> put_in(["plugins", id, "providerInstances"], [])
                |> put_in(
                  ["plugins", id, "releasedInstances"],
                  Enum.uniq(HalC2.Plugins.Host.released_instances(settings, id) ++ ids)
                )
        end
      end)
    end

    settings = HalC2.Settings.settings()

    released? =
      release.(settings) == settings or
        (not HalC2.Settings.unreadable?() and match?({:ok, _}, HalC2.Settings.update(release)))

    cond do
      released? or state.release_retry != nil ->
        state

      true ->
        retry_ms = Application.get_env(:hal_c2, :plugin_release_retry_ms, 5_000)
        %{state | release_retry: Process.send_after(self(), :release_instances, retry_ms)}
    end
  end

  # The running provider adapters, by the driver they serve, for `provider/1`, and the
  # plugins whose loaded manifest declares `threadsStay`, for `threads_stay?/1`. The
  # second follows the loaded versions (a scan, so an uninstall, drops a plugin from
  # it) and is rebuilt as the plugins load when the host starts again.
  # The node types plugin `id` offers: those its manifest declares that its module lists
  # (run in the MC) or, `pure: true`, whose `module` its sandbox answered a spec for.
  # What the running plugins offer flows: the node types, why the declared pure ones a
  # sandbox could not boot are missing (a held flow says it), and each shipped flow's
  # revision.
  defp offering do
    {@node_types |> :ets.tab2list() |> Enum.map(&elem(&1, 0)) |> Enum.sort(),
     @down |> :ets.tab2list() |> Enum.sort(),
     @flows
     |> :ets.tab2list()
     |> Enum.map(fn {key, entry} -> {key, entry.revision} end)
     |> Enum.sort()}
  end

  defp offered(id, plugin) do
    declared =
      Map.new(
        get_in(plugin.manifest, [:package, "contributes", "nodeTypes"]) || [],
        &{&1["type"], &1}
      )

    in_mc(id, plugin, declared) ++ pure(id, plugin, declared)
  end

  defp in_mc(id, %{module: module}, declared) when module != nil do
    listed =
      if function_exported?(module, :node_types, 0),
        do: safely(fn -> module.node_types() end),
        else: []

    for type_module <- List.wrap(listed),
        is_atom(type_module),
        spec = safely(fn -> type_module.spec() end),
        is_map(spec),
        local = spec["type"],
        %{} = declaration <- [declared[local]],
        declaration["pure"] != true do
      allowed = declaration["permissions"] || []
      permissions = Enum.filter(spec["permissions"] || allowed, &(&1 in allowed))
      namespaced(id, local, type_module, nil, Map.put(spec, "permissions", permissions))
    end
  end

  defp in_mc(_id, _plugin, _declared), do: []

  # Pure types have no row until the plugin's sandbox has booted and answered their
  # specs (`pure_specs`, which `HalC2.Plugins.Sandbox` sends); they need no permission.
  defp pure(id, plugin, declared) do
    specs = Map.get(plugin, :pure_specs) || %{}

    for {local, %{"pure" => true, "module" => module}} <- declared,
        spec = specs[module],
        is_map(spec),
        do: namespaced(id, local, nil, module, Map.put(spec, "permissions", []))
  end

  defp pure_declared(plugin) do
    for %{"type" => type, "pure" => true} <-
          get_in(plugin.manifest, [:package, "contributes", "nodeTypes"]) || [],
        do: type
  end

  defp namespaced(id, local, module, pure, spec) do
    type = "#{id}.#{local}"
    spec = spec |> HalC2.Flows.NodeType.spec() |> Map.merge(%{"type" => type, "pluginId" => id})
    {type, %{plugin_id: id, module: module, pure: pure, spec: spec}}
  end

  # The flows plugin `id` ships, read from its files once per revision.
  defp shipped(id, plugin) do
    revision = revision(plugin)
    dir = plugin.files || plugin.package

    for %{"id" => flow_id, "path" => path} = flow <-
          get_in(plugin.manifest, [:package, "contributes", "flows"]) || [],
        is_binary(dir),
        key = HalC2.Flows.Shipped.id(id, flow_id),
        entry = known(key, revision) || read_shipped(dir, path),
        do:
          {key,
           %{
             id: key,
             plugin_id: id,
             flow_id: flow_id,
             name: flow["name"] || flow_id,
             keep_trigger_values: flow["keepTriggerValues"] != false,
             revision: revision,
             base: entry
           }}
  end

  defp known(key, revision) do
    case :ets.lookup(@flows, key) do
      [{_, %{revision: ^revision, base: base}}] -> base
      _ -> nil
    end
  end

  defp read_shipped(dir, path) do
    case Package.read_flow(dir, path) do
      {:ok, base} -> base
      {:error, _} -> nil
    end
  end

  # Asks no other process, so `code_change/3` can run it.
  defp sync_stays(plugins) do
    stays = for {id, %{manifest: %{package: %{"threadsStay" => true}}}} <- plugins, do: {id}
    for {id} <- :ets.tab2list(@stays), {id} not in stays, do: :ets.delete(@stays, id)
    :ets.insert(@stays, stays)
  end

  defp sync(state) do
    sync_stays(state.plugins)

    bundled = HalC2.Plugins.Bundled.modules()

    rows =
      for {id, %{sup: sup} = plugin} <- state.plugins,
          sup != nil and "providerAdapter" in plugin.kinds do
        provider = plugin.manifest[:provider] || %{}

        {to_string(provider[:driver] || id),
         %{
           id: id,
           module: plugin.module,
           sup: sup,
           stopping: stopping(sup),
           provider: provider,
           bundled: plugin.bundled,
           settings: settings(plugin),
           rank: Enum.find_index(bundled, &(&1.manifest().id == id)) || length(bundled)
         }}
      end

    # One whose plugin failed to start is no provider, but its instances say why.
    failed =
      for {id, %{failed: true, sup: nil} = plugin} <- state.plugins,
          "providerAdapter" in plugin.kinds and runnable?(plugin),
          driver = to_string((plugin.manifest[:provider] || %{})[:driver] || id),
          List.keyfind(rows, driver, 0) == nil do
        settings = settings(plugin)

        secrets =
          for %{"key" => key, "secret" => true} <- fields(plugin),
              is_binary(settings[key]),
              do: settings[key]

        error = plugin.last_error || "it stopped"
        failure = could_not_start(driver, plugin.manifest[:provider] || %{}, error, secrets)
        {driver, %{id: id, failure: failure}}
      end

    rows = rows ++ failed

    offers_before = provider_offers()

    # Made here, once a scan says which providers run (`init/1`).
    if :ets.whereis(@providers) == :undefined,
      do:
        :ets.new(
          @providers,
          [:named_table, :protected, :set, read_concurrency: true] ++ HalC2.Heir.option(@heir)
        )

    keys = MapSet.new(rows, &elem(&1, 0))
    for {key, _} <- :ets.tab2list(@providers), key not in keys, do: :ets.delete(@providers, key)
    :ets.insert(@providers, rows)
    # A client that read the list before, such as one that connected while the MC
    # started, reads it again.
    if provider_offers() != offers_before, do: HalC2.Settings.notify_providers()

    # A provider whose plugin was not here yet now says which of its settings are secrets.
    HalC2.Settings.seal_provider_settings()

    types =
      for {id, %{sup: sup} = plugin} <- state.plugins,
          sup != nil,
          row <- offered(id, plugin),
          do: row

    offered_before = offering()
    keys = MapSet.new(types, &elem(&1, 0))
    for {key, _} <- :ets.tab2list(@node_types), key not in keys, do: :ets.delete(@node_types, key)
    :ets.insert(@node_types, types)

    down =
      for {id, %{sup: sup} = plugin} <- state.plugins,
          sup != nil,
          reason = Map.get(plugin, :pure_down),
          reason != nil,
          type <- pure_declared(plugin),
          do: {"#{id}.#{type}", reason}

    keys = MapSet.new(down, &elem(&1, 0))
    for {key, _} <- :ets.tab2list(@down), key not in keys, do: :ets.delete(@down, key)
    :ets.insert(@down, down)

    flows =
      for {id, %{sup: sup} = plugin} <- state.plugins,
          sup != nil,
          row <- shipped(id, plugin),
          do: row

    keys = MapSet.new(flows, &elem(&1, 0))
    for {key, _} <- :ets.tab2list(@flows), key not in keys, do: :ets.delete(@flows, key)
    :ets.insert(@flows, flows)

    # The flows that use them follow: a removed plugin's flows go, a plugin's flow is
    # made or rebased, and a flow is held or let go (`HalC2.Flows.Shipped`). Not before
    # flows start: their boot asks for `installed/0`, which answers only once this scan
    # is done, prunes, and refreshes.
    if Process.whereis(HalC2.Flows.Lives) do
      HalC2.Flows.Shipped.prune(installed(state))
      if offering() != offered_before, do: HalC2.Flows.Shipped.refresh()
    end

    # What a plugin that does not run published, gone: one stopped, removed, or removed
    # while the host was down (the heir keeps the values; this run never held the id).
    # A flow's (`flow:<flowId>`) stays until the flow goes (`forget_flow/1`).
    running = for {id, %{sup: sup}} <- state.plugins, sup != nil, into: MapSet.new(), do: id

    for {{:last, id, _}, _} <- :ets.match_object(@watchers, {{:last, :_, :_}, :_}),
        id not in running,
        not String.starts_with?(id, "flow:"),
        do: forget_topics(id)

    state
  end

  # The plugins on this MC, running or not.
  defp installed(state), do: Map.keys(state.plugins)

  # What plugin `id` last published, gone: see `subscribe_topic/4`.
  defp forget_topics(id), do: :ets.match_delete(@watchers, {{:last, id, :_}, :_})

  defp start(state, %{sources: [_ | _]} = plugin) do
    case compile_package(plugin, [], @here) do
      [%{problem: nil} = compiled] ->
        start(put_in(state.plugins[plugin.id], compiled), compiled)

      [failed] ->
        say_failed(failed, nil)
        put_in(state.plugins[plugin.id], failed)
    end
  end

  # A plugin never runs on settings its code refuses: saved while it had no code to
  # check them with (an off package), or written to the settings document by hand.
  defp start(state, %{module: module} = plugin) when module != nil do
    case validate(module, settings(plugin)) do
      :ok ->
        run(state, plugin)

      {:error, message} ->
        put_in(state.plugins[plugin.id], %{
          plugin
          | failed: true,
            last_error: refused(plugin, message)
        })
    end
  end

  defp start(state, plugin), do: run(state, plugin)

  defp run(state, plugin) do
    %{id: id, module: module} = plugin

    children =
      if module != nil and function_exported?(module, :start_link, 1),
        do: [%{id: module, start: {__MODULE__, :start_worker, [id, module, fields(plugin)]}}],
        else: []

    # The extension's turn feed and run hooks (`observe/1`, `shape_run/1`).
    children =
      if "extension" in plugin.kinds and module != nil and HalC2.Plugins.Feed.hooks?(module),
        do: children ++ [{HalC2.Plugins.Feed, {id, module, fields(plugin)}}],
        else: children

    # Its pure code's sandbox, booted now so its node types' specs come in.
    children =
      if plugin.pure,
        do:
          children ++
            [
              {HalC2.Plugins.Sandbox,
               {id, plugin.pure,
                [
                  boot: true,
                  notify: self(),
                  max_restarts: @max_restarts,
                  max_seconds: @max_seconds
                ]}}
            ],
        else: children

    # A provider's thread processes (`sessions/1`).
    children =
      if "providerAdapter" in plugin.kinds,
        do: [
          %{
            id: :sessions,
            start: {HalC2.Plugins.Run.Sessions, :start_link, [nil]},
            type: :supervisor
          }
          | children
        ],
        else: children

    # Last, so the first to stop however the run ends: turned off, or given up after
    # crashing repeatedly (`HalC2.Plugins.Run.Stopping`).
    children =
      if "providerAdapter" in plugin.kinds,
        do: children ++ [{HalC2.Plugins.Run.Stopping, stopped_failure(plugin)}],
        else: children

    spec = %{
      id: id,
      start:
        {HalC2.Plugins.Run, :start_link,
         [
           id,
           children,
           [strategy: :one_for_one, max_restarts: @max_restarts, max_seconds: @max_seconds]
         ]},
      restart: :temporary,
      type: :supervisor
    }

    if "providers:configure" in granted(id) do
      HalC2.Plugins.ProviderRoutes.mark_active(id)
    end

    case DynamicSupervisor.start_child(state.supervisor, spec) do
      {:ok, sup} ->
        state = put_in(state.refs[Process.monitor(sup)], {:supervisor, id})
        put_in(state.plugins[id], %{plugin | sup: sup, failed: false, gave_up: nil})

      {:error, reason} ->
        clear_plugin_routes(id)
        put_in(state.plugins[id], %{plugin | failed: true, last_error: describe(reason)})
    end
  end

  # Whether `sup` is the supervisor the plugin runs, or the one that gave up and left it
  # failed (`gave_up`, until the plugin is enabled or started again); a crash reported by
  # an earlier supervisor is not this plugin's now. A worker the host heard of before an
  # update in place, while the plugin was stopped, kept no supervisor and is no one's.
  defp current?(_state, _id, sup) when not is_pid(sup), do: false

  defp current?(state, id, sup) do
    case state.plugins[id] do
      %{sup: ^sup} -> true
      %{gave_up: ^sup} -> true
      _ -> false
    end
  end

  # A running plugin takes the settings the user saved: live when its process says it
  # has (`settings_changed/3`), or else by starting again with them. A plugin without a
  # process reads them per call, and keeps running with its provider sessions.
  defp apply_settings(state, %{sup: nil}, _old), do: state

  defp apply_settings(state, %{id: id, module: module, sup: sup} = plugin, old) do
    with {_, pid, _, _} when is_pid(pid) <- List.keyfind(children(sup), module, 0),
         false <- live?(module, pid, settings(plugin), old) do
      state |> stop(id) |> reconcile()
    else
      _ ->
        with {_, pid, _, _} when is_pid(pid) <- List.keyfind(children(sup), :feed, 0),
             do: HalC2.Plugins.Feed.settings_changed(pid, settings(plugin))

        sync(state)
    end
  end

  defp live?(module, pid, settings, old) do
    function_exported?(module, :settings_changed, 3) and
      safely(fn -> module.settings_changed(pid, settings, old) end) == :ok
  end

  defp stop(state, id) do
    clear_plugin_routes(id)

    case state.plugins[id] do
      %{sup: sup} = plugin when sup != nil ->
        {refs, state} =
          Enum.split_with(state.refs, fn {_ref, owner} -> owner == {:supervisor, id} end)
          |> then(fn {mine, rest} -> {mine, %{state | refs: Map.new(rest)}} end)

        for {ref, _} <- refs, do: Process.demonitor(ref, [:flush])

        # Its provider goes before its processes do, so the turn queued behind one
        # they drive finds it gone instead of starting on what is stopping, and the
        # turn they drive fails saying why (`TurnWatch.stopping/2`).
        if :ets.whereis(@providers) != :undefined,
          do: :ets.match_delete(@providers, {:_, %{id: id}})

        HalC2.Orchestration.TurnWatch.stopping(sup, stopped_failure(plugin))

        DynamicSupervisor.terminate_child(state.supervisor, sup)
        put_in(state.plugins[id], Map.merge(plugin, %{sup: nil, pure_specs: %{}, pure_down: nil}))

      _ ->
        state
    end
  end

  # Hands `event` to every running extension granted `permission`.
  defp tell_extensions(state, permission, %{"type" => type} = event) do
    for {id, %{sup: sup, module: module} = plugin} <- state.plugins,
        sup != nil and "extension" in plugin.kinds,
        permission in granted(id),
        function_exported?(module, :handle_event, 2) do
      context = %{id: id, settings: settings(plugin)}

      # Starting the delivery asks the run's supervisor, which this process does not wait on.
      spawn(fn ->
        deliver(sup, fn _tasks ->
          with {:error, message} <- safely(fn -> module.handle_event(event, context) end),
               do: Logger.warning("plugin #{id} failed handling #{type}: #{text(message)}")
        end)
      end)
    end
  end

  defp sync_active_routes(state) do
    running =
      for {id, plugin} <- state.plugins,
          plugin.sup != nil,
          "providers:configure" in granted(id),
          into: MapSet.new(),
          do: id

    case HalC2.Plugins.ProviderRoutes.sync_active(running) do
      {:ok, [_ | _] = cleared} ->
        HalC2.Plugins.Host.reprobe_instances(cleared)
        HalC2.Settings.notify_providers()

      _ ->
        :ok
    end
  end

  defp clear_plugin_routes(id) do
    case HalC2.Plugins.ProviderRoutes.deactivate(id) do
      {:ok, %{"cleared" => [_ | _] = cleared}} ->
        HalC2.Plugins.Host.reprobe_instances(cleared)
        HalC2.Settings.notify_providers()

      _ ->
        :ok
    end
  end

  defp stopped_failure(plugin),
    do: ~s(The provider plugin "#{name(plugin)}" stopped while this turn ran.)

  defp describe({exception, _stack}) when is_exception(exception),
    do: Exception.message(exception)

  defp describe({:shutdown, {:failed_to_start_child, _, reason}}), do: describe(reason)
  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason), do: inspect(reason)

  # --- settings -----------------------------------------------------------------------

  defp config(id), do: get_in(HalC2.Settings.settings(), ["plugins", id]) || %{}

  # `:ok`, or the settings document's `{:error, error}` when it refuses the save (a
  # settings.json it cannot read): nothing is saved then. Settings between a crash
  # and its restart refuses the same way: the toggle is answered with that error
  # and the host keeps running, instead of the `noproc` exit taking it down too.
  defp update_config(id, fun) do
    {settings, version} = HalC2.Settings.get()
    plugins = settings["plugins"] || %{}
    next = Map.put(settings, "plugins", Map.put(plugins, id, fun.(plugins[id] || %{})))

    case HalC2.Settings.put(next, version, :host) do
      {:ok, _} -> :ok
      {:error, :stale} -> update_config(id, fun)
      {:error, error} -> {:error, error}
    end
  catch
    :exit, {:noproc, _} ->
      {:error,
       %{
         "_tag" => "ServerSettingsError",
         "settingsPath" => Path.join(HalC2.Paths.config_dir(), "settings.json"),
         "operation" => "write",
         "message" => "Settings are not running right now, so this change was not saved."
       }}
  end

  # Each accepted save moves the plugin's `settingsRevision` on, kept with its settings
  # so it survives restarts: a client tells the listing a save set off, or a later one,
  # from an older listing that arrives after the save's answer.
  defp put_settings(config, sealed),
    do: config |> Map.put("settings", sealed) |> Map.update("settingsRevision", 1, &(&1 + 1))

  defp fields(plugin) do
    for field <- plugin.manifest[:settings] || [] do
      %{
        "key" => to_string(field[:key]),
        "label" => field[:label] || to_string(field[:key]),
        "secret" => field[:secret] == true,
        "type" => field[:type] && to_string(field[:type]),
        "description" => field[:description],
        "default" => field[:default],
        "options" => field[:options] && json(field[:options]),
        "exec" => if(field[:exec] == true, do: true)
      }
      |> Map.reject(fn {_key, value} -> value == nil end)
    end
  end

  # A save without the shell's scope may not change a field the manifest marks `exec`:
  # what the plugin would use for it (a saved null being the default) stays the same.
  defp exec_allowed(_plugin, _fields, _current, _next, true), do: :ok

  defp exec_allowed(plugin, fields, current, next, false) do
    used = &Map.merge(defaults(fields), reveal(plugin.id, fields, &1))
    {before, after_save} = {used.(current), used.(next)}

    case Enum.find(fields, &(&1["exec"] == true and before[&1["key"]] != after_save[&1["key"]])) do
      nil -> :ok
      field -> shell_required("#{name(plugin)}'s #{field["label"]} setting")
    end
  end

  defp defaults(fields),
    do: for(%{"key" => key, "default" => value} <- fields, into: %{}, do: {key, value})

  # A plugin's settings as it uses them: defaults, then what the user saved, with
  # secrets read back from the secret store.
  defp settings(plugin), do: current(plugin.id, fields(plugin))

  defp current(id, fields),
    do: Map.merge(defaults(fields), reveal(id, fields, config(id)["settings"] || %{}))

  # Values of the declared type; a field without one takes anything.
  defp check_types(fields, input) do
    Enum.find_value(fields, :ok, fn %{"key" => key} = field ->
      value = input[key]

      if value != nil and not Package.typed?(field, value),
        do: {:error, "#{field["label"]} (#{key}) must be #{expected(field)}."}
    end)
  end

  defp expected(%{"type" => "boolean"}), do: "on or off"
  defp expected(%{"type" => "number"}), do: "a number"
  defp expected(%{"type" => "list"}), do: "a list of text"
  defp expected(%{"type" => "object"}), do: "an object or a list"
  defp expected(%{"type" => "choice"}), do: "one of the choices offered"
  defp expected(_field), do: "text"

  # A marker with nothing stored behind it (the document was written by hand, or came
  # from another machine) leaves the field at its default.
  defp reveal(id, fields, settings) do
    for %{"key" => key, "secret" => true} <- fields, settings[key] == @marker, reduce: settings do
      settings ->
        case File.read(secret_path(id, key)) do
          {:ok, value} -> Map.put(settings, key, value)
          {:error, _} -> Map.delete(settings, key)
        end
    end
  end

  # Secrets move to the secret store; the document keeps only that one is set.
  # `{document, store}`: `store` writes the store, once the document is saved.
  defp seal(id, fields, settings) do
    for %{"key" => key, "secret" => true} <- fields, reduce: {settings, fn -> :ok end} do
      {settings, store} ->
        case settings[key] do
          @marker ->
            {settings, store}

          value when is_binary(value) and value != "" ->
            {Map.put(settings, key, @marker),
             fn ->
               store.()
               write_secret(secret_path(id, key), value)
             end}

          _ ->
            {Map.delete(settings, key),
             fn ->
               store.()
               File.rm(secret_path(id, key))
             end}
        end
    end
  end

  defp validate(module, settings) do
    if module != nil and function_exported?(module, :validate_settings, 1) do
      case safely(fn -> module.validate_settings(settings) end) do
        :ok -> :ok
        {:error, message} -> {:error, text(message)}
        other -> {:error, "validate_settings/1 answered #{inspect(other)}."}
      end
    else
      :ok
    end
  end

  defp secret_path(id, key) do
    name = Base.url_encode64("#{id}/#{key}", padding: false)
    Path.join([HalC2.Paths.data_dir(), "secrets", "plugin-#{name}.bin"])
  end

  defp write_secret(path, value) do
    File.mkdir_p!(Path.dirname(path))
    File.chmod!(Path.dirname(path), 0o700)
    tmp = path <> ".tmp"
    File.write!(tmp, value)
    File.chmod!(tmp, 0o600)
    File.rename!(tmp, path)
  end

  # --- listing ------------------------------------------------------------------------

  defp list(state) do
    plugins = state.plugins |> Map.values() |> Enum.sort_by(& &1.id)
    sandbox = sandbox_check(plugins)
    Enum.map(plugins, &entry(&1, sandbox))
  end

  # Listing the plugins asks a running plugin's sandbox whose boot failed to boot again
  # (`HalC2.Plugins.Sandbox.wake/1`, which does only where the boot could not start: this
  # machine refused it, say), so a machine the user fixed runs its nodes without turning
  # it off and on; a boot sends `{:sandbox_specs, ...}`, which pushes the listing.
  defp wake_sandboxes(state) do
    for {id, %{sup: sup, pure: pure} = plugin} <- state.plugins,
        sup != nil and pure != nil and Map.get(plugin, :pure_down) != nil,
        do: HalC2.Plugins.Sandbox.wake(id)

    state
  end

  # The sandbox probe is machine-global, so a listing asks it once for all its pure plugins.
  defp sandbox_check(plugins) do
    if Enum.any?(plugins, &(&1.pure != nil)), do: HalC2.Plugins.Sandbox.check()
  end

  defp entry(plugin), do: entry(plugin, sandbox_check([plugin]))

  defp entry(plugin, sandbox) do
    config = config(plugin.id)

    enabled = enabled?(plugin)
    package = plugin.manifest[:package] || %{}

    status =
      case plugin.problem do
        {:load, _} -> "error"
        {:incompatible, _} -> "incompatible"
        nil when plugin.sup != nil -> "running"
        nil when plugin.failed -> "failed"
        nil when enabled -> if consented?(plugin), do: "disabled", else: "awaitingConsent"
        nil -> "disabled"
      end

    %{
      "id" => plugin.id,
      "name" => name(plugin),
      "version" => plugin.manifest[:version],
      "kind" => List.first(plugin.kinds),
      "kinds" => plugin.kinds,
      "apiVersion" => plugin.manifest[:api_version],
      "file" => plugin.file && Path.basename(plugin.file),
      "source" =>
        cond do
          plugin.bundled_package -> "bundled"
          plugin.package -> "package"
          plugin.file -> "file"
          true -> "bundled"
        end,
      "bundled" => plugin.bundled_package or plugin.bundled,
      "passedOver" => plugin.passed_over,
      "replacesBundled" => plugin.replaces_bundled,
      "description" => plugin.manifest[:description],
      "author" => package["author"],
      "homepage" => package["homepage"],
      "license" => package["license"],
      "icon" => package["icon"],
      "screenshots" => package["screenshots"] || [],
      "contributes" => package["contributes"] || %{},
      "runsCode" => (plugin.module != nil or plugin.sources != []) and not plugin.bundled,
      "sandboxed" => plugin.pure != nil,
      "sandboxError" => sandbox_error(plugin, sandbox),
      "denied" => plugin.denied,
      "revision" => revision(plugin),
      "enabled" => enabled,
      "status" => status,
      "error" => with({_, message} <- plugin.problem, do: message),
      "reloadError" => plugin.reload_error,
      "compileCheck" => plugin.compile_check,
      "lastError" => plugin.last_error,
      "restarts" => plugin.restarts,
      "settingsSchema" => fields(plugin),
      "settings" => Map.merge(defaults(fields(plugin)), config["settings"] || %{}),
      "settingsRevision" => config["settingsRevision"] || 0,
      "permissions" =>
        for(
          permission <- permissions(plugin),
          do: Map.put(permission, "granted", permission["id"] in (config["granted"] || []))
        )
    }
    |> Map.merge(provider_entry(plugin))
  end

  # Why a plugin with pure code could not start its sandbox on this machine, from the
  # probe the sandbox keeps (`HalC2.Plugins.Sandbox.check/0`), so the list says it before
  # a flow runs a pure node.
  defp sandbox_error(%{pure: nil}, _sandbox), do: nil
  defp sandbox_error(_plugin, {:error, reason}), do: reason
  defp sandbox_error(_plugin, _ok), do: nil

  defp permissions(plugin) do
    for permission <- plugin.manifest[:permissions] || [] do
      %{
        "id" => to_string(permission[:id]),
        "label" => permission[:label] || to_string(permission[:id]),
        "reason" => permission[:reason]
      }
      |> Map.reject(fn {_key, value} -> value == nil end)
    end
  end

  # What the plugin list shows of a package, served even while it is off.
  defp shown_files(plugin) do
    package = plugin.manifest[:package] || %{}

    [
      package["icon"],
      get_in(package, ["contributes", "settingsPage"])
      | Enum.map(package["screenshots"] || [], & &1["path"])
    ]
    |> Enum.filter(&is_binary/1)
  end

  # Changes whenever the plugin's files change.
  defp revision(%{hash: hash}) when is_binary(hash),
    do: hash |> Base.encode16(case: :lower) |> binary_part(0, 16)

  defp revision(_plugin), do: nil

  # What a provider plugin declares for clients that have never heard of it.
  defp provider_entry(%{manifest: manifest} = plugin) do
    if "providerAdapter" in plugin.kinds do
      provider = manifest[:provider] || %{}

      %{
        "provider" =>
          %{
            "driver" => to_string(provider[:driver] || plugin.id),
            "name" => provider[:name],
            "capabilities" => Enum.map(provider[:capabilities] || [], &to_string/1),
            "defaultEnabled" => provider[:default_enabled],
            "instanceSettings" =>
              HalC2.Plugins.ProviderSettings.wire(provider[:instance_settings] || [])
          }
          |> Map.reject(fn {_key, value} -> value == nil end)
      }
    else
      %{}
    end
  end

  defp name(plugin), do: plugin.manifest[:name] || plugin.id

  defp not_found(id),
    do: {:error, %{"_tag" => "PluginNotFound", "message" => "No plugin #{id} is installed."}}

  defp unavailable(message), do: {:error, %{"_tag" => "PluginUnavailable", "message" => message}}

  defp push(state) do
    list = list(state)

    for {{:list, pid}, entry} <- :ets.match_object(@watchers, {{:list, :_}, :_}),
        do: HalC2.Watchers.tell(pid, entry, {:hal_c2_plugins, node(), list})

    state
  end
end
