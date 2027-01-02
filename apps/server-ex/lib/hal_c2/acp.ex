defmodule HalC2.Acp do
  @moduledoc """
  The Agent Client Protocol agents an MC can run (`HalC2.Acp.ThreadRuntime`), and
  their entries in `ServerConfig.providers`: the built-in OpenCode and Grok, more
  instances of them, and `acpRegistry` instances running an agent from the ACP
  Registry (`HalC2.Acp.Catalog`). Everything is keyed by provider instance id.

  Built-in agents are off until enabled in the MC's settings (`providers.<driver>`
  or a `providerInstances` entry), so nothing is spawned for
  users who never opted in; a registry instance is on once added. An enabled agent's model list comes from the `model`
  config option of a throwaway session, which lists the models of the providers it
  is connected to; it is read once, at boot or when the agent is first enabled.
  """

  require Logger

  import HalC2.Acp.Elicitation, only: [is_request: 1, is_end: 1]

  alias HalC2.Acp.ModelOptions
  alias HalC2.JsonRpc.Connection

  @agents %{
    "opencode" => %{binary: "opencode", label: "OpenCode"},
    "grok" => %{binary: "grok", label: "Grok"},
    # The Cursor SDK behind ACP (`packages/cursor-acp`), run by Node.
    "cursor" => %{binary: "node", label: "Cursor"},
    # Pi in its own RPC mode (`HalC2.Pi`), not ACP: listed here for its provider entry.
    "pi" => %{binary: "pi", label: "Pi"},
    # Muse Code over its own session protocol (`HalC2.Muse`), not ACP, like Pi.
    "muse" => %{binary: "muse", label: "Muse Code"},
    # Google's Antigravity agent, from the MC's managed runtime (`HalC2.Acp.Antigravity`).
    "antigravity" => %{binary: "agy_acp_server.par", label: "Antigravity"}
  }

  # The Cursor sidecar: bundled under priv/ in a release, from packages/ in a checkout.
  @cursor_checkout Path.expand("../../../../packages/cursor-acp/src/main.ts", __DIR__)

  @opencode_minimum "1.14.19"
  @pi_minimum "0.80.5"
  @pi_thinking_minimum "0.84.3"
  @pi_modes ~w(approval-required auto-accept-edits full-access)
  # Deferring to the model in the user's own Pi settings.
  @pi_default %{
    "slug" => "default",
    "name" => "Pi default",
    "isCustom" => false,
    "isDefault" => true,
    "capabilities" => nil
  }
  @compact %{
    "name" => "compact",
    "description" => "Summarize the conversation and reduce context usage"
  }

  # Instances of this driver run an agent from the ACP Registry (`HalC2.Acp.Catalog`).
  @registry "acpRegistry"
  @server ~w(serverUrl serverPassword)
  @cli_version ~r/\d+\.\d+\.\d+(?:-[0-9A-Za-z.]+)?/

  @doc "Instance ids of the ACP agents: the built-in agents and configured instances."
  def instances do
    configured =
      for {id, %{"driver" => driver}} <-
            Enum.sort(HalC2.Settings.settings()["providerInstances"] || %{}),
          driver == @registry or Map.has_key?(@agents, driver),
          do: id

    Enum.uniq(Map.keys(@agents) ++ configured)
  end

  @doc "Whether a provider instance runs over ACP."
  def agent?(instance), do: instance(instance) != nil

  @doc """
  Whether instances of `driver` run in the core's ACP runtime (`HalC2.Acp.ThreadRuntime`),
  of which a thread has one whatever the driver: a run on one such agent stops the agent
  process another left running, background work and all. Pi and Muse run in runtimes
  of their own, and a driver a plugin of someone else's claims runs in that plugin's.
  """
  def shared_runtime?(driver) do
    (driver == @registry or Map.has_key?(@agents, driver)) and driver not in ["pi", "muse"] and
      HalC2.Plugins.declared(driver) == nil
  end

  # `{driver, instance settings}`; a built-in agent's id is its own default instance. What
  # pairs a program or an address with a key takes both from the same `settings`: a save
  # between two reads would pair one instance's with another's.
  defp instance(id, settings \\ HalC2.Settings.settings()) do
    case (settings["providerInstances"] || %{})[id] do
      # Not a set of settings (`HalC2.Settings.config_problem/2`): it has none.
      %{"driver" => driver, "config" => config} = entry when not is_map(config) ->
        instance(id, driver, Map.delete(entry, "config"))

      %{"driver" => driver} = entry ->
        instance(id, driver, entry)

      _ ->
        builtin(id)
    end
  end

  defp instance(_id, @registry, entry), do: {@registry, entry}

  defp instance(id, driver, entry),
    do: if(Map.has_key?(@agents, driver), do: {driver, entry}, else: builtin(id))

  defp builtin(id), do: if(Map.has_key?(@agents, id), do: {id, %{}})

  @doc "Whether `driver` is one of the built-in agents, which are off until turned on."
  def built_in?(driver), do: Map.has_key?(@agents, driver)

  @doc "The driver an instance runs (\"grok\", \"opencode\", \"pi\", ...), or nil."
  def driver(instance) do
    case instance(instance) do
      {driver, _entry} -> driver
      nil -> nil
    end
  end

  @doc "The version instance `id` last reported; nil until it has."
  def version(id), do: :persistent_term.get({__MODULE__, id, :version}, nil)

  @doc """
  Whether the OpenCode server on this machine that instance `id` names runs another version
  than the CLI installed here, as it does from an update until it restarts. Asks the server,
  for up to ten seconds, so it is for the end of an update and no read of the instance.
  """
  @spec server_behind?(String.t()) :: boolean
  def server_behind?(id) do
    settings = HalC2.Settings.settings()

    with {"opencode", entry} <- instance(id, settings),
         {server, password} when is_binary(server) <- server(id, entry, settings),
         true <- HalC2.Acp.OpenCode.Server.local?(server),
         running when is_binary(running) <- HalC2.Acp.OpenCode.Server.version(server, password) do
      running != version(id)
    else
      _ -> false
    end
  end

  @doc """
  Whether `instance` runs GitHub Copilot CLI from the registry. Cancelling its prompt
  also kills the background agents it started (upstream #26715).
  """
  def copilot?(instance) do
    case instance(instance) do
      {@registry, entry} -> get_in(entry, ["config", "agentId"]) == "github-copilot-cli"
      _ -> false
    end
  end

  @doc """
  A driver setting of an instance: its own `config` value, else the driver's in
  `providers.<driver>`; blank strings count as unset, and a secret is read back from
  where it is kept.
  """
  def setting(id, key) do
    settings = HalC2.Settings.settings()

    with {driver, entry} <- instance(id, settings) do
      own = own_setting(id, entry, key)
      if own == nil, do: driver_setting(driver, settings, key), else: own
    end
  end

  defp own_setting(id, entry, key),
    do: read_setting({:instance, id}, key, get_in(entry, ["config", key]))

  defp driver_setting(driver, settings, key),
    do: read_setting({:provider, driver}, key, get_in(settings, ["providers", driver, key]))

  # Text may stand for a secret, as a reference to one does; anything else, a list, a
  # switch or a custom model's own fields, is the setting itself.
  defp read_setting(scope, key, value) do
    if is_binary(value) or HalC2.SecretProviders.reference?(value),
      do: HalC2.ProviderSecrets.setting(scope, key, value),
      else: value
  end

  def label(instance) do
    case instance(instance) do
      {_, %{"displayName" => name}} when is_binary(name) -> name
      {@registry, entry} -> get_in(entry, ["config", "agentId"]) || instance
      {driver, _} -> @agents[driver].label
      nil -> instance
    end
  end

  @doc """
  The command and environment that start an instance's agent for a thread's
  runtime mode: the binary set in its settings, or a registry agent's install;
  `:acp_commands` overrides it (tests). `trusted: false` adds Cursor's
  project-settings deferral flag. `review: true`, for an agent reading a pull request
  in a review sandbox, leaves out what the instance and any plugin route set for it,
  variables and arguments, and its stored key: the sandbox gives it a gateway and a
  token of its own (`HalC2.ReviewSandbox.proxy_env/4`).
  """
  def command(instance, runtime_mode \\ nil, opts \\ []) do
    review? = opts[:review] == true
    settings = HalC2.Settings.settings()
    own_env = if review?, do: [], else: instance_env(instance, settings)
    routed = if review?, do: & &1, else: &apply_route_args(instance, &1)
    override = Application.get_env(:hal_c2, :acp_commands, %{})[instance]

    case override || instance(instance, settings) do
      [_ | _] = command ->
        command =
          if instance == "cursor" and opts[:trusted] == false,
            do: command ++ ["--workspace-untrusted"],
            else: command

        {:ok, command, own_env}

      {@registry, entry} ->
        with {:ok, [exe | rest], env} <-
               HalC2.Acp.Catalog.command(entry["config"] || %{}, own_env),
             do: {:ok, [exe | routed.(rest)], env}

      {"cursor", _entry} ->
        migrate_cursor_credentials(instance)
        credentials = cursor_credentials(instance)

        cursor_args =
          ["--mode", runtime_mode || "approval-required"] ++
            if(opts[:trusted] == false, do: ["--workspace-untrusted"], else: [])

        command = [node_command(), cursor_script() | routed.(cursor_args)]

        {:ok, command,
         [
           {"HAL_C2_CURSOR_CREDENTIALS", credentials},
           {"HAL_C2_CURSOR_PLATFORM", cursor_platform()} | own_env
         ]}

      {"pi", entry} ->
        {:ok, [binary(instance, "pi", entry, "pi", settings) | routed.(["--mode", "rpc"])],
         own_env}

      {"muse", _entry} ->
        HalC2.Muse.launch(instance,
          runtime_mode: runtime_mode,
          trusted: opts[:trusted],
          review: review?,
          settings: settings
        )

      {"antigravity", _entry} ->
        config = HalC2.Acp.Antigravity.config(instance, settings)

        with {:ok, command, env} <-
               HalC2.Acp.Antigravity.command(instance, own_env, review: review?, config: config) do
          {:ok, if(review?, do: command, else: append_route_args(instance, command)), env}
        end

      {driver, entry} ->
        binary = binary(instance, driver, entry, @agents[driver].binary, settings)

        {:ok, [binary | routed.(args(driver, runtime_mode))], spawn_env(driver, own_env)}

      nil ->
        {:error, "unknown ACP agent #{instance}"}
    end
  end

  # Grok is told HAL-C2 started it (`GROK_OAUTH2_REFERRER`); a health probe
  # (`read/3` sets `:acp_probe`) also turns its own updater off, so checking
  # Grok never starts an update nobody asked for. Sessions and text
  # generation keep the caller's environment.
  defp spawn_env("grok", env) do
    env = put_env(env, "GROK_OAUTH2_REFERRER", "hal-c2")

    if Process.get(:acp_probe),
      do: probe_env(put_env(env, "GROK_DISABLE_AUTOUPDATER", "1")),
      else: env
  end

  defp spawn_env(_driver, env) do
    if Process.get(:acp_probe), do: probe_env(env), else: env
  end

  defp probe_env(env) do
    Enum.reduce(HalC2.Subprocess.Env.probe_vars(), env, fn {name, value}, env ->
      put_env(env, name, value)
    end)
  end

  defp put_env(env, name, value),
    do: Enum.reject(env, fn {key, _} -> key == name end) ++ [{name, value}]

  defp cursor_script do
    released = Application.app_dir(:hal_c2, "priv/cursor-acp/main.mjs")
    if File.exists?(released), do: released, else: @cursor_checkout
  end

  defp node_command do
    # It runs Cursor, so a policy that says how Cursor starts leaves no other.
    policy? = HalC2.ManagedPolicy.Providers.held?("cursor")

    case not policy? && System.get_env("HAL_C2_NODE_COMMAND") do
      command when command in [false, nil, ""] -> "node"
      command -> command
    end
  end

  @doc """
  The executable an instance runs: its `binaryPath` setting, else the installed one of its
  driver's that runs (`HalC2.ProviderCli`). `settings` are those its variables are read
  from too (`instance_env/2`), where both are.
  """
  def binary_path(id, settings \\ HalC2.Settings.settings()) do
    case instance(id, settings) do
      {driver, entry} -> binary(id, driver, entry, @agents[driver][:binary] || driver, settings)
      nil -> nil
    end
  end

  @doc """
  The path of `command` on `PATH`, or nil. On Windows a command without an extension
  also finds the installer's `.exe`, `.cmd` and `.bat` (`HalC2.Subprocess` runs the
  scripts through `cmd.exe`).
  """
  def find_executable(command) do
    candidates =
      if windows?() and Path.extname(command) == "",
        do: [command | for(ext <- ~w(.exe .cmd .bat), do: command <> ext)],
        else: [command]

    Enum.find_value(candidates, &HalC2.Executable.find/1)
  end

  @doc "`command` as the MC starts it: its path when found, as given otherwise."
  def executable(command), do: find_executable(command) || command

  @doc "Whether this MC runs on Windows (`config :hal_c2, os_type:` stands in for `:os.type()` in tests)."
  def windows?, do: match?({:win32, _}, Application.get_env(:hal_c2, :os_type, :os.type()))

  @doc false
  def route_launch_args(id) when is_binary(id) do
    case HalC2.Plugins.ProviderRoutes.get(id) do
      %{route: route} ->
        {route["prependLaunchArgs"] || [], route["appendLaunchArgs"] || []}

      nil ->
        {[], []}
    end
  end

  defp apply_route_args(instance, args) when is_binary(instance) do
    {prepend, append} = route_launch_args(instance)
    prepend ++ args ++ append
  end

  defp append_route_args(instance, command) when is_binary(instance) do
    {prepend, append} = route_launch_args(instance)
    command ++ prepend ++ append
  end

  @doc """
  The variables set on an instance in settings, such as an API key, as `{name, value}`
  pairs; sensitive ones come from the secret store (`HalC2.ProviderSecrets`). Any
  active ephemeral plugin route (`HalC2.Plugins.ProviderRoutes`) overlays its `env`
  on top without modifying `settings.json`. Grok takes `GROK_HOME` as it is written, so
  one starting with `~` is given as the folder in the user's home.
  """
  def instance_env(id, settings \\ HalC2.Settings.settings()) when is_binary(id) do
    instance = instance(id, settings)

    base =
      case instance do
        {_driver, entry} -> HalC2.ProviderSecrets.environment(id, entry)
        nil -> []
      end

    env =
      case HalC2.Plugins.ProviderRoutes.get(id) do
        %{route: %{"env" => %{} = env}} when map_size(env) > 0 ->
          base
          |> Map.new()
          |> Map.merge(env)
          |> Enum.to_list()

        _ ->
          base
      end

    if match?({"grok", _entry}, instance), do: Enum.map(env, &grok_home/1), else: env
  end

  defp grok_home({"GROK_HOME", dir}),
    do: {"GROK_HOME", HalC2.Paths.expand_home(dir, HalC2.Paths.user_home())}

  defp grok_home(pair), do: pair

  @doc false
  # Pure availability check (no probe side effect) used when listing local route targets.
  def installed?(id) when is_binary(id) do
    case instance(id) do
      {@registry, entry} ->
        registry_readiness(id, entry) == :ok

      {"pi", entry} ->
        HalC2.Executable.find(binary(id, "pi", entry, "pi")) != nil

      {"muse", entry} ->
        executable?(binary(id, "muse", entry, "muse"))

      {"antigravity", _entry} ->
        match?(
          {:ok, _},
          HalC2.Acp.Antigravity.resolve(HalC2.Acp.Antigravity.config(id)["binaryPath"])
        )

      {_driver, _entry} ->
        found?(id)

      nil ->
        false
    end
  end

  defp args("opencode", _mode), do: ["acp"]

  # Grok applies permissions itself; full access skips its prompts entirely.
  defp args("grok", "full-access"), do: ["agent", "--always-approve", "stdio"]
  defp args("grok", "approval-required"), do: ["--permission-mode", "default", "agent", "stdio"]

  defp args("grok", "auto-accept-edits"),
    do: ["--permission-mode", "acceptEdits", "agent", "stdio"]

  defp args("grok", "auto"), do: ["--permission-mode", "auto", "agent", "stdio"]
  defp args("grok", _mode), do: ["agent", "stdio"]

  defp executable?(command), do: find_executable(command) != nil

  # A path the user wrote as `~/bin/grok` names their home directory, as a shell would.
  defp binary(id, driver, entry, default, settings \\ HalC2.Settings.settings()) do
    [
      get_in(entry, ["config", "binaryPath"]),
      get_in(settings, ["providers", driver, "binaryPath"])
    ]
    |> Enum.find("", &(is_binary(&1) and String.trim(&1) != ""))
    |> String.trim()
    |> case do
      "" -> hd(HalC2.ProviderCli.command(id, [default], settings))
      "~" -> HalC2.Paths.user_home()
      "~/" <> rest -> Path.join(HalC2.Paths.user_home(), rest)
      path -> path
    end
  end

  @doc """
  The copy of instance `id`'s agent that `command` runs, taken as it is started
  (`HalC2.ProviderCli.starting/2`).
  """
  @spec starting(String.t(), [String.t()]) :: HalC2.ProviderCli.start() | nil
  def starting(id, command) do
    if driver(id) == "antigravity",
      do: HalC2.Acp.Antigravity.starting(id, command),
      else: HalC2.ProviderCli.starting(id, command)
  end

  @doc """
  Whether the copy `started` of instance `id`'s agent died with `reason` before it opened,
  and another installed one now runs in its place: `:next`, so the caller starts it again,
  else `:none` (`HalC2.ProviderCli.failover/2`). An OpenCode that may have died of being
  asked for a server is started again itself, without one, before its copy is given up
  (`HalC2.Acp.OpenCode.refused?/1`).

  An OpenCode that found its database locked (`HalC2.Acp.OpenCode.locked?/1`) is to be
  started again as it was: `:again`, answered a quarter of a second later, up to three
  times. `again` is how many times the caller has done so.
  """
  @spec failover(String.t(), HalC2.ProviderCli.start() | nil, term, non_neg_integer) ::
          :next | :again | :none
  def failover(id, started, reason, again \\ 0) do
    driver = driver(id)

    cond do
      driver == "antigravity" -> HalC2.Acp.Antigravity.failover(started, reason)
      driver == "opencode" and HalC2.Acp.OpenCode.locked?(reason) -> unlocked(again)
      driver == "opencode" and HalC2.Acp.OpenCode.refused?(reason) -> :next
      true -> HalC2.ProviderCli.failover(started, reason)
    end
  end

  defp unlocked(again) when again >= 3, do: :none

  defp unlocked(_again) do
    Process.sleep(250)
    :again
  end

  @doc "Provider entries for the ACP instances on this MC whose agent is available."
  def entries, do: for(id <- instances(), entry = entry(id), do: entry)

  @doc """
  Provider entries for one driver's instances, as that driver's own plugin
  offers them (`HalC2.Plugins.Bundled.AcpAgent`): the built-in instance named for
  the driver and the instances settings add for it.
  """
  def entries_for(driver) do
    for id <- instances(),
        driver(id) == driver,
        entry = entry(id),
        do: entry
  end

  @registry_checking "Checking ACP authentication, models, and commands in the background..."

  def entry(id) do
    with {driver, instance} <- instance(id),
         {:ok, base} <- base_entry(id, driver, instance) do
      {unready, base} = Map.pop(base, "unready", false)
      enabled = enabled?(id)
      # Off on this MC but on for some project, it is read as an enabled one is, so
      # that project's turns can run on it.
      checked? = enabled or HalC2.Settings.provider_on_in_a_project?(id)
      models = :persistent_term.get({__MODULE__, id, :models}, nil)
      # An agent that cannot run yet says why, not how its last start failed.
      failure = if not unready, do: :persistent_term.get({__MODULE__, id, :error}, nil)
      if checked? and models == nil and failure == nil and not unready, do: load_once(id)

      Map.merge(
        %{
          "instanceId" => id,
          "driver" => driver,
          "enabled" => enabled,
          "installed" => true,
          # Known once the agent has been launched, which a disabled one never is.
          "version" => :persistent_term.get({__MODULE__, id, :version}, nil),
          "status" =>
            cond do
              not checked? -> "disabled"
              unready -> "error"
              # An installed registry agent whose check failed may still run a thread.
              failure && driver == @registry && not unauthenticated?(id) -> "warning"
              failure -> "error"
              empty_catalog?(driver, models) -> "warning"
              true -> "ready"
            end,
          "availability" => "available",
          # `HalC2.TextGeneration` runs these; registry agents write no commits or titles.
          "supportsTextGeneration" =>
            driver in ~w(grok opencode cursor) or (driver == "pi" and pi_writes?(id, nil)),
          # ACP agents run without HAL-C2's plan mode.
          "showInteractionModeToggle" => false,
          "auth" => %{"status" => "authenticated"},
          "checkedAt" => HalC2.Orchestration.Entities.now(),
          "models" => custom_models(named_models(driver, models), instance, driver),
          "slashCommands" => [],
          "skills" => []
        },
        base
      )
      |> then(
        &if(driver == @registry and checked? and models == nil and not unready,
          do: Map.put(&1, "message", @registry_checking),
          else: &1
        )
      )
      |> then(&if(failure, do: Map.put(&1, "message", failure), else: &1))
      |> then(
        &if(empty_catalog?(driver, models) and !failure,
          do: Map.put(&1, "message", "Cursor SDK model discovery returned no built-in models."),
          else: &1
        )
      )
      |> Map.merge(capability_fields(capabilities(id)))
      |> Map.merge(access(id, driver, base["setup"]))
      |> then(
        &if(notice = :persistent_term.get({__MODULE__, id, :notice}, nil),
          do: Map.put(&1, "message", notice),
          else: &1
        )
      )
      |> then(
        &if(enabled,
          do: &1,
          else:
            Map.put(
              &1,
              "message",
              "#{&1["displayName"] || label(id)} is disabled in HAL-C2 settings."
            )
        )
      )
      |> driver_fields(driver, id, instance)
    else
      _ -> nil
    end
  end

  # Cursor always offers "default" (Auto); a catalog with nothing else found no models.
  defp empty_catalog?("cursor", [_ | _] = models),
    do: Enum.all?(models, &(&1["slug"] == "default"))

  defp empty_catalog?(_driver, _models), do: false

  # Cursor tells a refused sign-in from a missing one.
  defp signed_out_message(id) do
    case instance(id) do
      {"cursor", _entry} ->
        cond do
          api_key?(id) ->
            "Cursor SDK authentication failed. Check CURSOR_API_KEY."

          File.exists?(cursor_credentials(id)) ->
            "Cursor sign-in expired or was rejected. Sign in again in provider settings."

          true ->
            "Sign in with Cursor or add CURSOR_API_KEY in provider settings."
        end

      {"grok", _} ->
        "Grok CLI is installed but not logged in. Run `grok login`."

      _ ->
        "Sign in to use this agent."
    end
  end

  @doc """
  Whether this MC has the agent of registry instance `id` (`HalC2.Acp.Catalog.prepared/1`);
  that of any other driver is the user's to install.
  """
  def prepared(id) do
    case instance(id) do
      {@registry, entry} ->
        if Application.get_env(:hal_c2, :acp_commands, %{})[id],
          do: {:ok, true},
          else: HalC2.Acp.Catalog.prepared(entry["config"] || %{})

      _ ->
        {:ok, true}
    end
  end

  @doc "Why an instance cannot start a sign-in, or nil."
  def sign_in_refusal(id) do
    case instance(id) do
      {"cursor", _entry} ->
        if api_key?(id),
          do:
            "Remove CURSOR_API_KEY from this provider's environment before using browser sign-in."

      {@registry, entry} ->
        unless enabled?(id, @registry, entry), do: "Enable this provider before signing in."

      _ ->
        nil
    end
  end

  defp api_key?(id),
    do:
      Enum.any?(instance_env(id), fn {k, v} ->
        k == "CURSOR_API_KEY" and String.trim(v) != ""
      end)

  # The platform the Cursor sidecar runs for, in Node's words: the MC's own
  # (`:os_type` stands in for it in tests, as elsewhere). Cursor's sandbox
  # does not exist on Windows, which the sidecar decides from this.
  defp cursor_platform do
    case Application.get_env(:hal_c2, :os_type, :os.type()) do
      {:win32, _} -> "win32"
      {:unix, :darwin} -> "darwin"
      _ -> "linux"
    end
  end

  @doc "How long a stopped Cursor turn waits for Cursor to confirm before it ends anyway."
  def cursor_cancel_timeout,
    do: Application.get_env(:hal_c2, :cursor_cancel_timeout_ms, 10_000)

  @doc """
  How long a stopped turn of any other ACP agent waits for the agent to answer
  its prompt after `session/cancel` before the turn ends as interrupted anyway
  and its process is stopped (#382). Antigravity has its own, longer bound
  (`HalC2.Acp.Antigravity.cancel_timeout/0`); OpenCode has none, and is offered
  Force stop instead (upstream #34840).
  """
  def cancel_timeout,
    do: Application.get_env(:hal_c2, :acp_cancel_timeout_ms, 10_000)

  # An older Cursor login lives in the SDK's own file (`~/.cursor/sdk/auth.json`):
  # it is copied into this instance's sign-in once, when this instance has none
  # it can read. The SDK's file stays where it was — other SDK clients (and a
  # T3 Code install on the default store) may still sign in from it, and a
  # second Cursor instance copies it too. A marker beside the sign-in remembers
  # the copy, so signing out does not bring the old login back.
  # Both paths are fixed: the SDK's file under the user's home and this
  # instance's sign-in under the MC's data directory.
  # sobelow_skip ["Traversal.FileModule"]
  defp migrate_cursor_credentials(instance) do
    target = cursor_credentials(instance)
    marker = Path.join(Path.dirname(target), "legacy-migrated")
    legacy = Path.join([HalC2.Paths.user_home(), ".cursor", "sdk", "auth.json"])

    if legacy != target && !File.exists?(marker) && File.regular?(legacy) do
      try do
        copied? =
          if not cursor_credentials_valid?(target) && cursor_credentials_valid?(legacy) do
            File.mkdir_p!(Path.dirname(target))
            File.cp!(legacy, target)
            File.chmod!(target, 0o600)
            true
          else
            false
          end

        # Remembered only once this instance holds a sign-in it can read: a
        # legacy file that could not be copied is tried again next start.
        if copied? || cursor_credentials_valid?(target) do
          File.mkdir_p!(Path.dirname(target))
          File.write!(marker, "")
        end
      rescue
        error ->
          require Logger

          Logger.warning(
            "Could not migrate legacy Cursor credentials: #{Exception.message(error)}"
          )
      end
    end

    :ok
  end

  # Reads only the two credential paths `migrate_cursor_credentials/1` named.
  # sobelow_skip ["Traversal.FileModule"]
  defp cursor_credentials_valid?(path) do
    with {:ok, text} <- File.read(path),
         {:ok, %{"apiKey" => key}} <- JSON.decode(text),
         true <- is_binary(key) && key != "" do
      true
    else
      _ -> false
    end
  end

  @doc false
  # Each instance keeps its own Cursor sign-in, owner-only, in the MC's data.
  def cursor_credentials(id),
    do: Path.join([HalC2.Paths.data_dir(), "provider-auth", id, "cursor.json"])

  defp registry_readiness(id, instance),
    do: HalC2.Acp.Catalog.readiness(instance["config"] || %{}, instance_env(id))

  # A registry agent that cannot run yet is listed with why, and never started.
  defp base_entry(id, @registry, instance) do
    case registry_readiness(id, instance) do
      :ok ->
        registry_entry(id, instance)

      {:error, message} ->
        {:ok,
         %{
           "displayName" => instance["displayName"] || label(id),
           "installed" => false,
           "availability" => "unavailable",
           "message" => message,
           "unready" => true
         }}
    end
  end

  # Pi is offered where Pi is installed; its adapter installs when first used.
  # One the user enabled stays listed, and its load says it is missing, so the
  # client never waits on an entry that will not come.
  defp base_entry(id, "pi", instance) do
    cond do
      HalC2.Executable.find(binary(id, "pi", instance, "pi")) ->
        {:ok, %{}}

      enabled?(id, "pi", instance) ->
        {:ok,
         %{
           "installed" => false,
           "status" => "error",
           "availability" => "unavailable",
           "auth" => %{"status" => "unknown"}
         }}

      true ->
        :error
    end
  end

  # Muse is offered where Muse is installed. One the user enabled stays listed, and its
  # load says it is missing, so the client never waits on an entry that will not come.
  defp base_entry(id, "muse", instance) do
    cond do
      executable?(binary(id, "muse", instance, "muse")) ->
        {:ok, %{}}

      enabled?(id, "muse", instance) ->
        {:ok,
         %{
           "installed" => false,
           "status" => "error",
           "availability" => "unavailable",
           "auth" => %{"status" => "unknown"}
         }}

      true ->
        :error
    end
  end

  # Grok is offered where the grok command is installed. An enabled one whose
  # binary can no longer be resolved stays listed with the version it last
  # reported, so it is shown behind with no update command (updated by hand)
  # instead of vanishing.
  defp base_entry(id, "grok", instance) do
    cond do
      found?(id) ->
        {:ok, %{}}

      enabled?(id, "grok", instance) and
          :persistent_term.get({__MODULE__, id, :version}, nil) not in [nil, "unknown"] ->
        {:ok, %{"installed" => false, "availability" => "unavailable"}}

      true ->
        :error
    end
  end

  # Antigravity is always listed: its entry says how to install or sign in.
  defp base_entry(_id, "antigravity", instance) do
    {:ok, if(instance["displayName"], do: %{"displayName" => instance["displayName"]}, else: %{})}
  end

  # An enabled OpenCode whose command is missing stays listed, saying so: the
  # user turned it on, so its absence is the thing to fix, not a reason to
  # hide it (as with Muse above).
  defp base_entry(id, "opencode", instance) do
    cond do
      found?(id) ->
        {:ok, opencode_name(instance)}

      enabled?(id, "opencode", instance) ->
        {:ok,
         %{
           "installed" => false,
           "status" => "error",
           "availability" => "unavailable",
           "auth" => %{"status" => "unknown"}
         }}

      true ->
        :error
    end
  end

  defp base_entry(id, _driver, instance) do
    if found?(id) do
      {:ok,
       if(instance["displayName"], do: %{"displayName" => instance["displayName"]}, else: %{})}
    else
      :error
    end
  end

  defp opencode_name(instance),
    do: if(instance["displayName"], do: %{"displayName" => instance["displayName"]}, else: %{})

  defp overridden?(id), do: Map.has_key?(Application.get_env(:hal_c2, :acp_commands, %{}), id)

  # Whether the command that would start the instance's agent resolves, so a
  # test's `:acp_commands` override counts the same as the configured binary.
  defp found?(id) do
    case command(id) do
      {:ok, [executable | _], _env} -> HalC2.Executable.find(executable) != nil
      _ -> false
    end
  end

  # A registry agent is installed when first used, so it counts as available. One run
  # from an executable override is a local copy of no known version.
  defp registry_entry(id, instance) do
    agent_id = get_in(instance, ["config", "agentId"])
    override? = get_in(instance, ["config", "commandPath"]) not in [nil, ""]

    case HalC2.Acp.Catalog.describe(agent_id) do
      nil ->
        :error

      agent ->
        {:ok,
         %{
           "displayName" => instance["displayName"] || agent.name,
           "iconUrl" => "https://cdn.agentclientprotocol.com/registry/v1/latest/#{agent_id}.svg",
           "version" =>
             if(override?,
               do: nil,
               else: :persistent_term.get({__MODULE__, id, :version}, agent.version)
             )
         }
         |> then(
           &if(agent.website,
             do: Map.put(&1, "setup", %{"documentationUrl" => agent.website}),
             else: &1
           )
         )}
    end
  end

  # What the agent can do with its own sessions and model providers.
  defp capability_fields(nil), do: %{}

  defp capability_fields(caps) do
    sessions = caps["sessionCapabilities"] || %{}

    %{
      "nativeSessions" => %{
        "canList" => is_map(sessions["list"]),
        "canLoad" => caps["loadSession"] == true,
        "canResume" => is_map(sessions["resume"]),
        "canDelete" => is_map(sessions["delete"])
      },
      "configurableProviders" => is_map(caps["providers"])
    }
  end

  # Whether the agent can be signed in here (`HalC2.ProviderAuth`), and whether it must be.
  # A registry agent that answers may still be signed out, so only a sign-in the user
  # finished here says it is signed in, which holds before the agent is started again.
  defp access(id, driver, setup) do
    methods = :persistent_term.get({__MODULE__, id, :auth_methods}, 0)
    signed_out = :persistent_term.get({__MODULE__, id, :unauthenticated}, false)

    %{
      "setup" =>
        Map.merge(%{"canAuthenticate" => methods > 0, "canInstall" => false}, setup || %{}),
      "auth" =>
        %{
          "status" =>
            cond do
              signed_out -> "unauthenticated"
              driver == @registry and not HalC2.Acp.SignIn.confirmed?(id) -> "unknown"
              driver != @registry and capabilities(id) == nil -> "unknown"
              true -> "authenticated"
            end,
          "canLogout" => is_map(get_in(capabilities(id) || %{}, ["auth", "logout"]))
        }
        |> then(fn auth ->
          case HalC2.Acp.UrlAuth.action(id) do
            nil -> auth
            action -> Map.put(auth, "action", action)
          end
        end)
    }
  end

  @doc """
  Reads each enabled agent's version and models from a throwaway session (all of
  them by default), without forgetting what an earlier read found meanwhile.
  """
  def load(ids \\ instances()) do
    # Apart, so one agent waiting on a sign-in does not hold up the others.
    ids
    |> Enum.filter(&(enabled?(&1) and ready?(&1)))
    |> Task.async_stream(
      fn id -> read(id, locked(id, fn -> start_read(id) end), :disk) end,
      timeout: :infinity,
      max_concurrency: 4
    )
    |> Stream.run()
  end

  @doc """
  The periodic check of `ids` (`HalC2.ModelRefresh`): `load/1`, but one failure does not
  make a ready agent unavailable. It is held back, the agent keeps everything it showed,
  and its id is returned, to be checked again soon: a second failure is shown, unless a
  read of any kind published something in between. An agent that says it is signed out
  always shows it. With `reuse: true` a registry agent that answered in the last 15
  minutes (`check_limits/0`) is not started again, unless the registry has another
  version of it since.
  """
  @spec periodic_check([String.t()], reuse: boolean) :: [String.t()]
  def periodic_check(ids, opts \\ []) do
    ids
    |> Enum.filter(&(enabled?(&1) and ready?(&1)))
    |> Enum.reject(&(opts[:reuse] == true and reusable?(&1)))
    |> Task.async_stream(
      fn id ->
        Process.put(:acp_hold_failure, true)
        {id, read(id, locked(id, fn -> start_read(id) end), :disk)}
      end,
      timeout: :infinity,
      max_concurrency: 4
    )
    |> Enum.flat_map(fn {:ok, {id, result}} -> if result == :held, do: [id], else: [] end)
  end

  @doc """
  How long a check of a registry agent may take, in milliseconds: `session_ms` to
  install it, start it and open the test session, `commands_ms` for its commands after
  that; and for how long (`reuse_ms`) an automatic check takes what it answered.
  """
  def check_limits do
    Map.merge(
      %{session_ms: 60_000, commands_ms: 500, reuse_ms: :timer.minutes(15)},
      Application.get_env(:hal_c2, :acp_check_limits, %{})
    )
  end

  # `:read` is when the read that stands began and the version the registry had then.
  # Whatever makes it stale forgets it: a sign-in, a sign-out, a settings change.
  defp reusable?(id) do
    with {@registry, instance} <- instance(id),
         {began, version} <- :persistent_term.get({__MODULE__, id, :read}, nil) do
      not failed?(id) and not unauthenticated?(id) and
        not :persistent_term.get({__MODULE__, id, :held}, false) and
        check_clock() - began < check_limits().reuse_ms and
        version == registry_version(instance)
    else
      _ -> false
    end
  end

  defp registry_version(instance) do
    with %{version: version} <- HalC2.Acp.Catalog.describe(instance["config"]["agentId"]),
         do: version
  end

  defp check_clock do
    clock =
      Application.get_env(:hal_c2, :acp_check_clock) ||
        fn -> System.monotonic_time(:millisecond) end

    clock.()
  end

  # An agent enabled after boot is read in the background, once: not while another
  # read (this one's, a reload's or boot's) is under way.
  defp load_once(id) do
    # Checked again under the lock, which a listing takes only when no read is under way.
    if not loading?(id) do
      generation = locked(id, fn -> if not loading?(id), do: start_read(id) end)
      if generation, do: Task.start(fn -> read(id, generation, :disk) end)
    end
  end

  defp loading?(id), do: :persistent_term.get({__MODULE__, id, :loading}, false)

  @doc """
  Whether the last read of instance `id` failed, for a reason a read again may cure:
  not a missing sign-in, which waits on the user. (`:loading` stays set once a read
  is asked for, so it says nothing here; a read again takes a new generation.)
  """
  def failed?(id) do
    :persistent_term.get({__MODULE__, id, :error}, nil) != nil and
      not :persistent_term.get({__MODULE__, id, :unauthenticated}, false)
  end

  # Starts a read: a new generation, taken under the lock when the read is asked for
  # (not when its task gets to run, so a read asked for earlier cannot overtake a
  # later one), and `:loading`, so `entry/1` starts no second read meanwhile.
  defp start_read(id) do
    ref = make_ref()
    HalC2.PersistentTerm.put({__MODULE__, id, :generation}, ref)
    HalC2.PersistentTerm.put({__MODULE__, id, :loading}, true)
    ref
  end

  @doc "Whether the MC's settings enable an instance (built-in agents are off by default)."
  def enabled?(id) do
    case instance(id) do
      nil -> false
      {driver, instance} -> enabled?(id, driver, instance)
    end
  end

  defp enabled?(id, driver, instance) do
    cond do
      HalC2.ManagedPolicy.Providers.refusal(driver) ->
        false

      instance["enabled"] == false or get_in(instance, ["config", "enabled"]) == false ->
        false

      is_boolean(instance["enabled"]) ->
        instance["enabled"]

      is_boolean(get_in(instance, ["config", "enabled"])) ->
        get_in(instance, ["config", "enabled"])

      driver == @registry ->
        true

      true ->
        id == driver and
          get_in(HalC2.Settings.settings(), ["providers", driver, "enabled"]) == true
    end
  end

  # A read that `forget/1` overtook says nothing: its agent may have been stopped under
  # it (`{:error, :closed}`), and what it read would otherwise stand as the instance's
  # state beside the read that replaced it. So the read keeps what it learns aside
  # (`stage/3`) and publishes it under the lock `forget/1` takes, and only while the
  # generation it was asked for in is still current. Each read takes a new generation
  # (`start_read/1`), so of two concurrent reads (boot `load/0` and `reload/1` start
  # theirs whether or not one is under way) only the most recently asked for may
  # publish; the slower, possibly older-config one cannot win by finishing last. Lock-free
  # `:persistent_term` readers can still see a brief torn state during those puts;
  # the lock serializes the publish against `forget/1`, it does not make it atomic
  # for readers. The session writers (`put_models/2`, `put_commands/2`,
  # `put_unauthenticated/1`) take the same lock, so they cannot interleave with
  # `forget/1`'s erases, but they are deliberately not generation-gated: they
  # report what a live session currently offers (or that its account is gone),
  # which stays authoritative for that session until the probe `forget/1`
  # triggers publishes over it.
  # A `:disk` read is a status check (at boot, or a listing's first look):
  # Antigravity answers it from the installed runtime on disk, launching
  # nothing, where other agents are still read from a throwaway session. A
  # manual `reload/1` reads with `:spawn`.
  defp read(id, generation, mode, kept \\ nil) do
    dir = HalC2.Scratch.dir("hal-c2-acp")

    Process.put(staged_key(id), [])
    Process.put(read_stage_key(id), :probe)
    Process.put(:acp_probe, true)
    Process.put(:antigravity_disk_check, mode == :disk)

    try do
      result = read_agent(id, dir, mode)
      # Worked out before the lock, which only `:persistent_term` work may run under.
      error = error_message(id, result)
      if error, do: log_read_failure(id, error)
      published = locked(id, fn -> publish(id, generation, result, error, kept) end)

      if result == {:error, :unauthenticated} and published != :superseded,
        do: HalC2.Acp.SignIn.forget(id)

      published
    catch
      # The agent never answered at all: say so, instead of leaving the
      # instance unchecked until something forgets it. Only a timeout before
      # the session work began is the probe's own; a held session is not.
      :exit, {:timeout, _} ->
        reason =
          cond do
            driver(id) == @registry -> :check_timeout
            Process.get(read_stage_key(id)) == :session -> :read_timeout
            true -> :probe_timeout
          end

        error = error_message(id, {:error, reason})
        log_read_failure(id, error)
        locked(id, fn -> publish(id, generation, {:error, reason}, error, kept) end)

      _, _ ->
        # This read published nothing. While its generation is still current,
        # clear `:loading` so the next `entry/1` starts another read instead
        # of leaving the instance with neither models nor an error until a
        # forget. (A superseded read leaves `:loading` to its successor.)
        locked(id, fn ->
          if :persistent_term.get({__MODULE__, id, :generation}, nil) == generation do
            :persistent_term.erase({__MODULE__, id, :loading})
            keep_models(id, kept)
          end
        end)

        :ok
    after
      Process.delete(staged_key(id))
      Process.delete(read_stage_key(id))
      Process.delete(:acp_probe)
      Process.delete({:grok_previous_models, id})
      Process.delete({:grok_previous_version, id})
      File.rm_rf(dir)
      HalC2.Settings.notify_providers()
    end
  end

  # The words can be the agent's own, which can hold a key the instance gave it.
  defp log_read_failure(id, error) do
    # What a Pi that died printed follows its exit, for the user and not the log.
    error =
      if match?({"pi", _}, instance(id)), do: HalC2.ProviderEnding.own_words(error), else: error

    said = HalC2.ProviderSecrets.hide(error, id)
    Logger.warning("reading #{label(id)} (#{id}) failed: #{said}")
  end

  defp error_message(id, {:error, :antigravity_health_timeout}) do
    waited = HalC2.ProbeTimeout.ms("antigravity", id, 90_000)
    "Antigravity did not respond to its local health check within #{div(waited, 1000)} seconds."
  end

  defp error_message(_id, {:error, :antigravity_health_failed}),
    do: "Antigravity could not complete its local health check."

  defp error_message(_id, {:error, {:antigravity_health_failed, %{"message" => ended} = reason}}),
    do:
      HalC2.Acp.Antigravity.StartFailure.explain(reason) ||
        HalC2.Acp.Stderr.last_words(
          "Antigravity could not complete its local health check. #{ended}.",
          reason
        )

  defp error_message(_id, {:error, :cursor_catalog_failed}),
    do: "Cursor SDK catalog request failed. Check server logs for details."

  defp error_message(_id, {:error, :cursor_catalog_timeout}),
    do: "Cursor SDK catalog request timed out. Check your connection and try again."

  defp error_message(id, {:error, :probe_timeout}),
    do: "#{label(id)} CLI version probe timed out."

  defp error_message(id, {:error, :check_timeout}) do
    waited = HalC2.ProbeTimeout.ms(@registry, id, 60_000)

    "The ACP agent did not resolve and create a test session within #{div(waited, 1000)} seconds. " <>
      "Package installation or agent startup may be slow; this check retries on the " <>
      "next provider refresh."
  end

  defp error_message(id, {:error, :read_timeout}),
    do: "#{label(id)} did not answer in time."

  defp error_message(id, {:error, :unauthenticated}), do: signed_out_message(id)
  defp error_message(_id, {:error, reason}), do: describe(reason)
  defp error_message(_id, _result), do: nil

  defp publish(id, generation, result, error, kept) do
    cond do
      :persistent_term.get({__MODULE__, id, :generation}, nil) != generation -> :superseded
      hold_failure?(id, result) -> hold_failure(id)
      true -> publish_current(id, result, error, kept)
    end
  end

  defp hold_failure(id) do
    HalC2.PersistentTerm.put({__MODULE__, id, :held}, true)
    :held
  end

  # A periodic check's first failure over a ready agent (`periodic_check/1`): one that
  # answered its last read and has not been signed out since. A failure that says signed
  # out (OpenCode's server refusing its password stages the flag) is not held.
  defp hold_failure?(id, {:error, reason}) when reason != :unauthenticated do
    Process.get(:acp_hold_failure, false) and
      not :persistent_term.get({__MODULE__, id, :held}, false) and
      staged_value(id, :unauthenticated) != true and
      :persistent_term.get({__MODULE__, id, :models}, nil) != nil and
      :persistent_term.get({__MODULE__, id, :error}, nil) == nil and
      not :persistent_term.get({__MODULE__, id, :unauthenticated}, false)
  end

  defp hold_failure?(_id, _result), do: false

  defp publish_current(id, result, error, kept) do
    :persistent_term.erase({__MODULE__, id, :held})

    keep_models(id, kept)

    for {key, value} <- Enum.reverse(Process.get(staged_key(id), [])),
        do: publish_staged(id, key, value)

    case result do
      :ok ->
        :persistent_term.erase({__MODULE__, id, :error})
        # A started agent ends the failure streak: the next failed read
        # diagnoses its binary afresh instead of reusing the last answer.
        :persistent_term.erase({__MODULE__, :start_diagnosis, id})

      {:error, :unauthenticated} ->
        HalC2.PersistentTerm.put({__MODULE__, id, :error}, error)
        HalC2.PersistentTerm.put({__MODULE__, id, :unauthenticated}, true)

      {:error, _reason} ->
        HalC2.PersistentTerm.put({__MODULE__, id, :error}, error)

      _ ->
        :ok
    end
  end

  # A staged `false` flag (`:unauthenticated` after a successful generic `session/new`,
  # `:models_saved` once OpenCode lists its own models) clears the flag instead of
  # storing `false`; other staged values are stored as read.
  defp publish_staged(id, key, false) when key in [:unauthenticated, :models_saved],
    do: :persistent_term.erase({__MODULE__, id, key})

  # A probe's fresh session reports each option at the agent's default, but a running
  # session may have set one since (`put_option/4`), before a `forget/1` or after. The probe decides which options and choices there are, and
  # the defaults of those no session set; a value a session set stays while its
  # option still offers it.
  defp publish_staged(id, :config, config) do
    set = :persistent_term.get({__MODULE__, id, :session_set}, %{})
    held = ModelOptions.learn(model_options(id), config, model_options(id).current)

    config =
      Enum.map(config, fn option ->
        value = Map.get(set, {held.current, option["id"]}, set[option["id"]])
        if offers?(option, value), do: Map.put(option, "currentValue", value), else: option
      end)

    put_model_options(id, ModelOptions.learn(held, config, held.current))
    HalC2.PersistentTerm.put({__MODULE__, id, :config}, config)
  end

  defp publish_staged(id, :model_options, models) do
    held = ModelOptions.advertise(model_options(id), models)
    current = if is_map(models), do: text(models["currentModelId"])
    put_model_options(id, %{held | current: current})
  end

  # What to offer when no list was ever read; a failed read drops none it knew.
  defp publish_staged(id, :models_if_none, models), do: keep_models(id, models)

  defp publish_staged(id, key, value),
    do: HalC2.PersistentTerm.put({__MODULE__, id, key}, value)

  defp staged_key(id), do: {__MODULE__, :staged, id}

  # How far a read got, for naming a timeout: `:probe` until the agent has
  # answered and session work begins (`read_stage/2`), then `:session`.
  defp read_stage_key(id), do: {__MODULE__, :read_stage, id}

  defp read_stage(id, stage) do
    Process.put(read_stage_key(id), stage)
    :ok
  end

  defp staged_value(id, key) do
    case List.keyfind(Process.get(staged_key(id), []), key, 0) do
      {^key, value} -> value
      nil -> nil
    end
  end

  # What a read learned, kept until `load/1` publishes it. Returns `:ok` like the
  # `:persistent_term.put/2` it replaces, so a read ending in `stage/3` still
  # counts as a success in `publish/4`. Keyed per instance so a nested read of
  # another instance cannot discard this read's staged values.
  defp stage(id, key, value) do
    Process.put(staged_key(id), [{key, value} | Process.get(staged_key(id), [])])
    :ok
  end

  # Serializes a read's publication with `forget/1` for one instance, on this MC.
  # Held by HalC2.Settings via forget/1: nothing under it may call Settings or wait on
  # IO, only read and write `:persistent_term`.
  defp locked(id, fun), do: :global.trans({{__MODULE__, id}, self()}, fun, [node()])

  # A probe's call, answering the agent meanwhile: a sign-in page it asks for waits
  # for a user (`HalC2.Acp.UrlAuth`), so the call may take as long as that allows.
  # `until` (on `check_clock/0`) ends the wait sooner, for an agent that asks for none.
  defp call_serving(conn, id, method, params, until \\ :infinity) do
    task = Task.async(fn -> call_open(conn, method, params, :timer.minutes(11)) end)
    serve(conn, id, task, until)
  end

  defp initialize_ms, do: Application.get_env(:hal_c2, :acp_initialize_timeout, 30_000)

  defp left(:infinity), do: :infinity
  defp left(until), do: max(until - check_clock(), 0)

  # An agent that dies at once (an OpenCode macOS refuses) can stop its connection
  # before a call reaches it; that call has met a closed connection, not a crash.
  # Caught here because `Connection.call/4` stays a tail call (see there).
  defp call_open(conn, method, params, timeout) do
    Connection.call(conn, method, params, timeout)
  catch
    :exit, {reason, _} when reason in [:noproc, :normal] -> {:error, :closed}
    # One that died saying why (`with_agent/5`'s `last_words`) failed the call so.
    :exit, {{:shutdown, {:ended, error}}, _} -> {:error, error}
  end

  defp serve(conn, id, task, until) do
    receive do
      {ref, result} when ref == task.ref ->
        Process.demonitor(ref, [:flush])
        result

      {:json_rpc, ^conn, {:request, rpc_id, method, params}} when is_request(method) ->
        cond do
          not HalC2.Acp.Elicitation.valid?(params) ->
            Connection.respond(conn, rpc_id, HalC2.Acp.Elicitation.invalid(method))
            serve(conn, id, task, until)

          params["mode"] == "url" ->
            Task.start(fn ->
              Connection.respond(conn, rpc_id, {:ok, HalC2.Acp.UrlAuth.request(id, params)})
            end)

            serve(conn, id, task, :infinity)

          true ->
            Connection.respond(conn, rpc_id, HalC2.Acp.UrlAuth.unadvertised(params))
            serve(conn, id, task, until)
        end

      {:json_rpc, ^conn, {:notification, method, params}} when is_end(method) ->
        HalC2.Acp.UrlAuth.complete(id, params)
        serve(conn, id, task, until)

      {:json_rpc, ^conn, {:request, rpc_id, method, _params}} ->
        Connection.respond(conn, rpc_id, {:error, %{"code" => -32601, "message" => method}})
        serve(conn, id, task, until)

      {:json_rpc, ^conn, {:notification, "session/update", params}} ->
        # A server still starting settles its model list with a config update
        # before the session answers; the read that asked takes the settled
        # options over the first, partial ones.
        case params do
          %{"update" => %{"sessionUpdate" => "config_option_update"} = update} ->
            Process.put({__MODULE__, :settled, id}, update["configOptions"])

          %{"update" => %{"sessionUpdate" => "available_commands_update"} = update} ->
            Process.put({__MODULE__, :announced, id}, update["availableCommands"])

          _ ->
            :ok
        end

        serve(conn, id, task, until)

      {:json_rpc, ^conn, _notification} ->
        serve(conn, id, task, until)
    after
      left(until) ->
        Task.shutdown(task, :brutal_kill)
        {:error, :check_timeout}
    end
  end

  defp describe(reason), do: HalC2.ProviderEnding.words(reason)

  defp read_agent(id, dir, mode) do
    settings = HalC2.Settings.settings()
    {driver, entry} = instance(id, settings)

    {server, password} =
      if driver == "opencode", do: server(id, entry, settings), else: {nil, nil}

    result =
      if is_binary(server),
        do: read_server(id, server, password),
        else: read_agent(id, dir, driver, entry)

    if is_binary(server) and HalC2.Acp.OpenCode.Server.local?(server),
      do: local_version(id, entry, mode)

    if driver == "opencode" and result == :ok, do: saved_models(id, server)
    result
  end

  # The version of an instance whose server is on this machine is the installed CLI's,
  # which its threads run on and an update moves; the server keeps the one it was started
  # with (`server_behind?/1`).
  defp local_version(id, entry, mode) do
    program = HalC2.ProviderCli.target(id, binary(id, "opencode", entry, "opencode"))

    with path when is_binary(path) <- HalC2.Executable.find(program),
         version when is_binary(version) <- cli_version(path, instance_env(id), mode),
         do: stage(id, :version, version)
  end

  # Read once per executable, as Codex's and Claude's are, and again by a `reload/1`
  # (`:spawn`): a refresh by hand, or an update. Of the reads of one executable the one that
  # began last stands, so one from before an update cannot put the old version back. A CLI
  # that did not answer is asked again by the next read.
  defp cli_version(path, env, mode) do
    case :persistent_term.get({__MODULE__, :version}, %{}) do
      %{^path => {_began, version}} when mode == :disk and is_binary(version) ->
        version

      _ ->
        began = System.unique_integer([:monotonic])
        keep_cli_version(path, began, read_cli_version(path, env))
    end
  end

  defp read_cli_version(path, env) do
    with {:ok, out} <- ask_version(path, env, 10_000),
         [version] <- Regex.run(@cli_version, out),
         do: version,
         else: (_ -> nil)
  end

  # The version that stands for `path` once the read that `began` then found `version`, nil
  # when the CLI did not say.
  defp keep_cli_version(path, began, version) do
    locked(:version, fn ->
      versions = :persistent_term.get({__MODULE__, :version}, %{})

      case versions do
        %{^path => {later, kept}} when later > began ->
          kept

        _ ->
          kept = Map.put(versions, path, {began, version})
          HalC2.PersistentTerm.put({__MODULE__, :version}, kept)
          version
      end
    end)
  end

  # The address of an OpenCode instance's server and the password to send it, of one read of
  # the settings. Its driver's password is not sent to a server of the instance's own when
  # the driver names another one: it is that one's.
  defp server(id, entry, settings) do
    [own_url, own_password] = for key <- @server, do: own_setting(id, entry, key)
    [url, password] = for key <- @server, do: driver_setting("opencode", settings, key)
    same? = own_url == nil or url == nil or same_server?(own_url, url)

    {own_url || url, own_password || if(same?, do: password)}
  end

  defp same_server?(one, other) when is_binary(one) and is_binary(other),
    do: String.trim_trailing(one, "/") == String.trim_trailing(other, "/")

  defp same_server?(one, other), do: one == other

  # A cold OpenCode lists no models yet: the read offers those it last listed on the
  # same server, saved across restarts (`HalC2.Acp.SavedModels`), and says so.
  defp saved_models(id, server) do
    case staged_value(id, :models) do
      models when is_list(models) ->
        models =
          with_variants(models, staged_value(id, :config) || [], last_listed(id, server))

        stage(id, :models, models)

        case HalC2.Acp.SavedModels.keep(id, server, models) do
          {:saved, saved} ->
            stage(id, :models, saved)
            stage(id, :models_saved, true)

          :listed ->
            stage(id, :models_saved, false)
        end

      nil ->
        :ok
    end
  end

  # The models last listed on `server`, with the variants known of them.
  defp last_listed(id, server) do
    case HalC2.Acp.SavedModels.keep(id, server, []) do
      {:saved, models} -> models
      :listed -> []
    end
  end

  # Each OpenCode model's own reasoning variants, as `"variants"` on its list entry: a
  # session names only those of the model it is on (none, when it offers no `effort`), so
  # what an earlier session said of another model is kept. A model no session has been on
  # yet has no `"variants"`.
  defp with_variants(models, config, known) do
    option = fn id -> Enum.find(config, &(&1["id"] == id)) || %{} end
    current = option.("model")["currentValue"]
    known = for %{"slug" => slug, "variants" => of} <- known, into: %{}, do: {slug, of}

    known =
      if is_binary(current),
        do:
          Map.put(
            known,
            current,
            for(%{"value" => v} <- choices(option.("effort")), v != "default", do: v)
          ),
        else: known

    Enum.map(models, fn %{"slug" => slug} = model ->
      case known do
        %{^slug => of} -> Map.put_new(model, "variants", of)
        _ -> model
      end
    end)
  end

  # Antigravity's agent unpacks about a gigabyte per launch, so a status
  # check (a `:disk` read) never starts it: the runtime resolved on disk is
  # installed and versioned enough, and account access stays unchecked until
  # a session or a manual read. Its models come from its sign-in and
  # sessions (`HalC2.Acp.Antigravity.account/1`).
  defp read_agent(id, dir, "antigravity", _entry) do
    if Process.get(:antigravity_disk_check) do
      case HalC2.Acp.Antigravity.resolve(HalC2.Acp.Antigravity.config(id)["binaryPath"]) do
        {:ok, found} ->
          stage(id, :version, found.version || "unknown")

          stage(id, :capabilities, %{
            "loadSession" => true,
            "promptCapabilities" => %{
              "image" => true,
              "audio" => true,
              "embeddedContext" => true
            },
            "sessionCapabilities" => %{"list" => %{}, "resume" => %{}}
          })

          stage(id, :auth_methods, 1)
          stage(id, :meta, %{})
          stage(id, :config, [])
          stage(id, :models, [])

        {:error, _} ->
          stage(id, :models, [])
          :ok
      end
    else
      antigravity_probe(id, dir)
    end
  end

  # Pi's models, commands and skills come from Pi's own RPC mode (`HalC2.Pi`). Pi may
  # stop at a startup prompt only a live session can answer, so a failed read still
  # offers "Pi default"; refused launch arguments are the provider's error.
  defp read_agent(id, dir, "pi", entry) do
    with :ok <- check_version(id, "pi", entry),
         {:ok, args} <- HalC2.Pi.resolve_instance_launch_args(id),
         :ok <- read_stage(id, :session) do
      stage(id, :capabilities, %{})

      case HalC2.Pi.discover(id, dir) do
        {:ok, %{models: models, commands: commands, skills: skills, writes_text: writes?}} ->
          stage(id, :models, [@pi_default | models])
          stage(id, :pi_writes, writes?)
          stage(id, :pi_last_models, {binary_path(id), [@pi_default | models]})
          stage(id, :commands, commands)
          stage(id, :skills, skills)
          stage(id, :pi_signed_out, models == [])
          pi_pinned_model_notice(id, args, models)

        {:error, _} ->
          # A discovery that fails or does not finish keeps the models the last
          # successful one offered for this same Pi binary.
          stage(id, :models, pi_last_models(id))

          stage(
            id,
            :notice,
            "Pi is available, but HAL-C2 could not refresh its models and commands. The live session will retry startup."
          )
      end

      :ok
    end
  end

  # Muse's models come from its catalog (`model/list`) on a read-only host. Its
  # protocol says nothing of sign-in: an empty catalog is the only sign.
  defp read_agent(id, dir, "muse", entry) do
    with :ok <- check_version(id, "muse", entry),
         :ok <- read_stage(id, :session),
         {:ok, models} <- HalC2.Muse.discover(id, dir) do
      stage(id, :models, models)
      stage(id, :muse_signed_out, models == [])
      :ok
    end
  end

  # Grok's probe is the generic one, with two Grok rules: a signed-out answer is
  # checked once more (Grok refreshes an expired sign-in inside the probe that
  # first reports it), and a probe that cannot report models keeps the last
  # known ones with a warning instead of emptying the picker. A completed
  # probe replaces the models outright, gateway models included.
  @grok_probe_warning "Grok CLI is installed but ACP initialize failed. Model options may be incomplete."
  defp read_agent(id, dir, "grok", entry) do
    # A test's `:acp_commands` override is not a Grok CLI: it has no version
    # to ask for, and the check must not reach a real `grok` on PATH instead.
    case if(overridden?(id), do: :ok, else: check_version(id, "grok", entry)) do
      # A binary that can no longer run keeps the version it last reported,
      # so the entry stays listed (behind, updated by hand).
      {:error, _} = error ->
        if version = Process.get({:grok_previous_version, id}),
          do: stage(id, :version, version)

        error

      :ok ->
        read_grok(id, dir)
    end
  end

  # Waits no longer than a check may take (`check_limits/0`). An install still under way
  # then goes on, and the next check finds what it installed.
  defp read_agent(id, dir, @registry, entry) do
    stage(id, :read, {check_clock(), registry_version(entry)})
    until = check_clock() + HalC2.ProbeTimeout.ms(@registry, id, check_limits().session_ms)

    install =
      Task.async(fn ->
        try do
          check_installed(id)
        catch
          # The task is linked: `read/4` is to see this, not to end with it.
          kind, reason -> {:raised, kind, reason, __STACKTRACE__}
        end
      end)

    case Task.yield(install, left(until)) || Task.ignore(install) do
      {:ok, :ok} -> probe_session(id, dir, @registry, until)
      {:ok, {:error, _} = error} -> error
      {:ok, {:raised, kind, reason, trace}} -> :erlang.raise(kind, reason, trace)
      nil -> {:error, :check_timeout}
    end
  end

  defp read_agent(id, dir, driver, entry) do
    with :ok <- check_version(id, driver, entry),
         :ok <- check_installed(id) do
      probe_session(id, dir, driver)
    end
  end

  defp probe_session(id, dir, driver, until \\ :infinity) do
    limit =
      if until == :infinity,
        do: HalC2.ProbeTimeout.ms(driver, id, initialize_ms()),
        else: left(until)

    with_agent(
      id,
      dir,
      fn conn, init ->
        stage(
          id,
          :version,
          get_in(init, ["agentInfo", "version"]) || "unknown"
        )

        stage(id, :capabilities, init["agentCapabilities"] || %{})
        stage(id, :auth_methods, length(init["authMethods"] || []))
        stage(id, :meta, init["_meta"] || %{})

        read_stage(id, :session)

        # Antigravity's models come from its sign-in and sessions
        # (`HalC2.Acp.Antigravity.account/1`); a probe session would need a Google login.
        case if(driver == "antigravity",
               do: {:ok, %{}},
               else: new_probe_session(conn, id, dir, driver, until)
             ) do
          {:ok, session} ->
            session =
              case Process.delete({__MODULE__, :settled, id}) do
                [_ | _] = settled -> Map.put(session, "configOptions", settled)
                _ -> session
              end

            if driver == @registry, do: end_probe_session(conn, id, init, session)
            # Ahead of the options, which are kept for the model named here.
            if driver == @registry, do: stage(id, :model_options, session["models"])
            stage(id, :config, session_config(session))
            # Whether Cursor's model list failed: its session then offers Auto alone.
            catalog_error = driver == "cursor" && get_in(session, ["_meta", "catalogError"])
            stage(id, if(catalog_error, do: :models_if_none, else: :models), models(session))
            # Antigravity skips `session/new`, so its success proves no sign-in;
            # its signed-out flag is owned by `HalC2.Acp.Antigravity` instead.
            if driver != "antigravity", do: stage(id, :unauthenticated, false)

            # Cursor's agent says who its key belongs to on the session it opened.
            if driver == "cursor" && is_map(get_in(session, ["_meta", "account"])),
              do: stage(id, :account, get_in(session, ["_meta", "account"]))

            case catalog_error do
              "timeout" -> {:error, :cursor_catalog_timeout}
              "failed" -> {:error, :cursor_catalog_failed}
              _ -> :ok
            end

          # ACP's "authentication required".
          {:error, %{"code" => -32000}} ->
            {:error, :unauthenticated}

          {:error, _} = error ->
            error
        end
      end,
      nil,
      last_words: true,
      initialize_timeout: limit
    )
    |> case do
      {:error, reason} -> {:error, start_failure(id, reason)}
      other -> other
    end
  end

  # What is left to do in a registry agent's test session: its commands come after it
  # opened, if at all, and the agent keeps no session of a check in its history (upstream
  # #25397), where it can delete one.
  defp end_probe_session(conn, id, init, session) do
    until = check_clock() + check_limits().commands_ms
    announced = Process.delete({__MODULE__, :announced, id})

    with commands when is_list(commands) <- announced || announced_commands(conn, until) do
      {slash, skills} = commands_and_skills(commands)
      stage(id, :commands, slash)
      stage(id, :skills, skills)
    end

    if is_map(get_in(init, ["agentCapabilities", "sessionCapabilities", "delete"])),
      do: delete_probe_session(conn, session["sessionId"])
  end

  defp announced_commands(conn, until) do
    receive do
      {:json_rpc, ^conn,
       {:notification, "session/update",
        %{"update" => %{"sessionUpdate" => "available_commands_update"} = update}}} ->
        update["availableCommands"]
    after
      left(until) -> nil
    end
  end

  # Best effort: a check that read what it came for does not fail over this.
  defp delete_probe_session(conn, session) do
    call_open(conn, "session/delete", %{"sessionId" => session}, 2_000)
  catch
    :exit, _ -> :ok
  end

  @catalog_asks 3
  @catalog_wait_ms 15_000

  # Grok may refresh an expired sign-in inside the probe that first reports it
  # signed out, so that answer is checked once more before it stands.
  defp new_probe_session(conn, id, dir, driver, until) do
    # A Cursor probe says so in `_meta`: its sidecar then also reads who the key
    # belongs to (and may fail saying it cannot), which a real thread's session
    # must never wait on or fail for. The sidecar times its own model list.
    params =
      if driver == "cursor",
        do: %{"cwd" => dir, "mcpServers" => [], "_meta" => cursor_probe(id)},
        else: %{"cwd" => dir, "mcpServers" => []}

    asked = System.monotonic_time(:millisecond)

    case call_serving(conn, id, "session/new", params, until) do
      {:error, %{"code" => -32000}} = first when driver == "grok" ->
        case call_serving(conn, id, "session/new", params) do
          {:ok, _} = ok -> ok
          _ -> first
        end

      result when driver == "opencode" ->
        if HalC2.Acp.OpenCode.major(staged_value(id, :version)) == 2,
          do: await_catalog(conn, id, params, result, asked + @catalog_wait_ms),
          else: result

      result ->
        result
    end
  end

  # The sidecar's own 10 seconds stand unless the provider's checks are given longer.
  defp cursor_probe(id) do
    case HalC2.ProbeTimeout.ms("cursor", id, 10_000) do
      10_000 -> %{"probe" => true}
      longer -> %{"probe" => true, "catalogTimeoutMs" => longer}
    end
  end

  # OpenCode 2 opens a session before its plugins have brought their models: it answers
  # with an empty model list, or since 2.4 with the error `CatalogNotReady`. It is asked
  # up to `@catalog_asks` times more, none begun after `until`, as an ask may itself take
  # ten seconds. A list still empty then is what OpenCode has, and no failure of its own.
  # OpenCode 1 lists its models at once.
  defp await_catalog(conn, id, params, result, until) do
    pause = Application.get_env(:hal_c2, :opencode_catalog_pause_ms, 1_000)

    1..@catalog_asks
    |> Enum.reduce_while(result, fn _, result ->
      if catalog_empty?(id, result) and System.monotonic_time(:millisecond) + pause < until do
        Process.sleep(pause)
        Process.delete({__MODULE__, :settled, id})
        {:cont, call_serving(conn, id, "session/new", params)}
      else
        {:halt, result}
      end
    end)
    |> case do
      {:error, %{"data" => %{"errorName" => "CatalogNotReady"}}} -> {:ok, %{}}
      result -> result
    end
  end

  defp catalog_empty?(_id, {:error, error}),
    do: match?(%{"data" => %{"errorName" => "CatalogNotReady"}}, error)

  defp catalog_empty?(id, {:ok, session}) do
    case Process.get({__MODULE__, :settled, id}) do
      [_ | _] = settled -> models(%{"configOptions" => settled}) == []
      _ -> models(session) == []
    end
  end

  defp read_grok(id, dir) do
    previous =
      Process.get({:grok_previous_models, id}) ||
        :persistent_term.get({__MODULE__, id, :models}, nil)

    result = probe_session(id, dir, "grok")
    staged = staged_value(id, :models)

    cond do
      result == {:error, :unauthenticated} ->
        result

      result == :ok and staged not in [nil, []] ->
        stage(id, :notice, nil)
        :ok

      true ->
        if previous not in [nil, []], do: stage(id, :models, previous)
        stage(id, :notice, @grok_probe_warning)
        :ok
    end
  end

  @doc """
  Whether Pi instance `id` can write text with `model`, or with any when it is nil: false
  once its discovery found that only its extensions, which such a Pi runs without, bring
  the model (`HalC2.Pi.discover/2`). Starts no discovery.
  """
  def pi_writes?(id, model) do
    models = :persistent_term.get({__MODULE__, id, :models}, nil) || []

    :persistent_term.get({__MODULE__, id, :pi_writes}, true) and
      not Enum.any?(models, &(&1["slug"] == model and &1["supportsTextGeneration"] == false))
  end

  defp pi_last_models(id) do
    case :persistent_term.get({__MODULE__, id, :pi_last_models}, nil) do
      {bin, models} when is_list(models) ->
        if bin == binary_path(id), do: models, else: [@pi_default]

      _ ->
        [@pi_default]
    end
  end

  # A launch-argument model Pi does not offer has no credentials behind it:
  # discovery lists only models Pi can actually run, so "Pi default" would
  # fail every turn without saying why.
  defp pi_pinned_model_notice(id, args, models) do
    pinned =
      Enum.find_value(args, fn
        "--model=" <> value -> value
        _ -> nil
      end) ||
        args
        |> Enum.chunk_every(2, 1, :discard)
        |> Enum.find_value(fn
          ["--model", value] -> value
          _ -> nil
        end)

    # Pi resolves a bare id against its own models, so the id part of a
    # discovered `provider/id` slug counts as offered too.
    offered? = fn slug ->
      slug == pinned or slug |> to_string() |> String.split("/") |> List.last() == pinned
    end

    if is_binary(pinned) and models != [] and
         not Enum.any?(models, &offered?.(&1["slug"])) do
      stage(
        id,
        :notice,
        "Pi's launch arguments pin the model #{pinned}, but its provider has no credentials in Pi, so Pi does not offer it. Pi's other models remain available."
      )
    end

    :ok
  end

  # The command a read would run, present on this machine. A registry agent
  # installs on first use, so it is never missing in this sense.
  defp check_installed(id) do
    case command(id) do
      {:ok, [executable | _], _env} ->
        if driver(id) == @registry or HalC2.Executable.find(executable) do
          :ok
        else
          {:error,
           "#{label(id)} CLI (`#{Path.basename(executable)}`) is not installed or not on PATH."}
        end

      {:error, _} = error ->
        error
    end
  end

  # Why an OpenCode that would not start would not start, when its own version
  # run says: macOS refusing the binary (a bad code signature, quarantine)
  # leaves nothing over ACP but a closed connection. Only a process that died
  # before answering is diagnosed, and only OpenCode's: an auth refusal or an
  # error the agent itself sent means it started. (Diagnosing every driver's
  # failed read would run `--version` on binaries that serve ACP on stdin,
  # which then wait out the whole diagnosis deadline — a signed-out Grok read
  # took five seconds that way and starved the providers frame.)
  defp start_failure(id, reason) do
    if driver(id) == "opencode" and not started?(reason),
      do: diagnose_start(id, reason),
      else: reason
  end

  defp started?(:closed), do: false

  defp started?(%{"message" => message}) when is_binary(message),
    do: not String.contains?(message, "exited with code")

  defp started?(_reason), do: true

  # The answer is kept for that binary as last modified, so one failure
  # streak runs it once, on its first failed read, not on every interval;
  # a successful read ends the streak (`publish/4`).
  defp diagnose_start(id, reason) do
    with {:ok, [executable | _], _env} <- command(id),
         path when is_binary(path) <- HalC2.Executable.find(executable) do
      diagnosis(id, path) || reason
    else
      _ -> reason
    end
  end

  defp diagnosis(id, path) do
    key = {__MODULE__, :start_diagnosis, id}
    mtime = with {:ok, %{mtime: mtime}} <- File.stat(path), do: mtime

    case :persistent_term.get(key, nil) do
      {^path, ^mtime, diagnosis} ->
        diagnosis

      _ ->
        diagnosis = run_version(id, path)
        HalC2.PersistentTerm.put(key, {path, mtime, diagnosis})
        diagnosis
    end
  end

  # Runs only the agent's own configured binary, found on PATH, with a fixed argument.
  # sobelow_skip ["CI.System"]
  defp run_version(id, path) do
    output =
      with task =
             Task.async(fn ->
               System.cmd(HalC2.ProviderCli.target(id, path), ["--version"],
                 stderr_to_stdout: true,
                 env: HalC2.Subprocess.Env.overlay(HalC2.Subprocess.Env.probe_vars())
               )
             end),
           {:ok, {out, _status}} <- Task.yield(task, 5_000) || Task.shutdown(task) do
        String.downcase(out)
      else
        _ -> ""
      end

    name = label(id)
    binary = id |> binary_path() |> to_string() |> Path.basename()

    cond do
      output =~ "signature" ->
        "macOS killed the #{name} process due to an invalid code signature. The binary may be corrupted — try reinstalling #{name}."

      output =~ "quarantine" ->
        "macOS is blocking the #{name} binary (quarantine). Run `xattr -d com.apple.quarantine $(which #{binary})` to fix this."

      true ->
        nil
    end
  end

  # A manual read does start the runtime: only `initialize`, as a session
  # would need a Google login. Ninety seconds without an answer, or any
  # other failure to start, is the health check failing; a runtime that died
  # says how, with what it printed.
  defp antigravity_probe(id, dir) do
    with_agent(
      id,
      dir,
      fn _conn, init ->
        stage(id, :version, HalC2.Acp.Antigravity.started(id, init) || "unknown")
        stage(id, :capabilities, init["agentCapabilities"] || %{})
        stage(id, :auth_methods, length(init["authMethods"] || []))
        stage(id, :meta, init["_meta"] || %{})
        stage(id, :config, [])
        stage(id, :models, [])
        :ok
      end,
      nil,
      last_words: true,
      initialize_timeout: HalC2.Acp.Antigravity.health_timeout(id)
    )
    |> case do
      :ok -> :ok
      {:error, detail} when is_binary(detail) -> {:error, detail}
      {:error, %{"ended" => true} = ended} -> {:error, {:antigravity_health_failed, ended}}
      {:error, _} -> {:error, :antigravity_health_failed}
    end
  catch
    :exit, {:timeout, _} -> {:error, :antigravity_health_timeout}
    :exit, _ -> {:error, :antigravity_health_failed}
  end

  # Whether an OpenCode `model` is deprecated or `siblings`, the models of its provider,
  # have a newer release of its family that is not: a server lists every release.
  defp superseded?(%{"status" => "deprecated"}, _siblings), do: true

  defp superseded?(%{"family" => family, "release_date" => released}, siblings)
       when is_binary(family) and family != "" and is_binary(released) and released != "" do
    Enum.any?(
      siblings,
      &(&1["family"] == family and &1["status"] != "deprecated" and
          is_binary(&1["release_date"]) and &1["release_date"] > released)
    )
  end

  defp superseded?(_model, _siblings), do: false

  # An OpenCode server run elsewhere (`serverUrl`, with `serverPassword` as the
  # `opencode` user's basic auth): its connected providers' models and its
  # failures explained.
  defp read_server(id, url, password) do
    auth = if password, do: {:basic, "opencode", password}
    base = String.trim_trailing(url, "/")

    case HalC2.ProviderUsageLimits.get_json(base <> "/provider", auth, 10_000) do
      {:ok, 200, %{"all" => all} = list} ->
        connected = MapSet.new(list["connected"] || [])

        models =
          for %{"id" => provider} = entry <- all,
              MapSet.member?(connected, provider),
              {model_id, model} <- entry["models"] || %{},
              is_binary(model["name"]) and String.trim(model["name"]) != "" do
            %{
              "slug" => "#{provider}/#{model["id"] || model_id}",
              "name" => String.trim(model["name"]),
              "isCustom" => false,
              "isLegacy" => superseded?(model, Map.values(entry["models"])),
              "capabilities" => nil,
              "variants" => server_variants(model["variants"]),
              # A provider the list cannot name (or names with nothing) bills
              # under its own id, until it is named.
              "subProvider" =>
                case entry["name"] do
                  name when is_binary(name) ->
                    if String.trim(name) == "", do: provider, else: name

                  _ ->
                    provider
                end
            }
          end

        stage(id, :models, Enum.sort_by(models, & &1["name"]))
        stage(id, :unauthenticated, false)
        :ok

      {:ok, status, _} when status in [401, 403] ->
        # Signed out as far as that server is concerned; the failure standing in
        # for the read keeps later listings from probing it again unasked.
        stage(id, :unauthenticated, true)
        {:error, "OpenCode server rejected authentication. Check the server URL and password."}

      {:ok, status, _} ->
        {:error, "Failed to connect to the configured OpenCode server (HTTP #{status})."}

      {:error, _} ->
        {:error,
         "Couldn't reach the configured OpenCode server at #{url}. Check that the server is running and the URL is correct."}
    end
  end

  # A server names a model's variants as an object, whose order is lost: least effort
  # first, then any others by name.
  @efforts ~w(none minimal low medium high xhigh max)
  defp server_variants(%{} = variants) do
    variants
    |> Map.keys()
    |> List.delete("default")
    |> Enum.sort_by(&{Enum.find_index(@efforts, fn effort -> effort == &1 end) || 99, &1})
  end

  defp server_variants(_none), do: []

  # HAL-C2 drives Pi #{@pi_minimum} or newer (`pi --version`): its health states,
  # missing, unusable, slow or broken, each say so. The check is given ten
  # seconds: a healthy CLI that starts slowly is not unavailable.
  defp check_version(id, "pi", entry) do
    settings = HalC2.Settings.settings()
    bin = binary(id, "pi", entry, "pi", settings)

    case HalC2.ProviderCli.find(id, bin, settings) do
      nil ->
        if File.exists?(bin),
          do: {:error, "Failed to execute Pi CLI health check."},
          else:
            {:error,
             "Pi CLI (`pi`) is not installed or not on PATH. Install with `npm install -g @earendil-works/pi-coding-agent`."}

      path ->
        # Taken before it runs: one replaced meanwhile is another program.
        checked = HalC2.ProviderCli.identity(path)

        task =
          Task.async(fn ->
            try do
              {:ok,
               System.cmd(path, ["--version"],
                 stderr_to_stdout: true,
                 env: HalC2.Subprocess.Env.overlay(HalC2.Subprocess.Env.probe_vars())
               )}
            rescue
              _ -> :cannot_run
            end
          end)

        case Task.yield(task, HalC2.ProbeTimeout.ms("pi", id, 10_000)) || Task.shutdown(task) do
          {:ok, {:ok, {output, 0}}} ->
            pi_version(id, output, checked)

          {:ok, {:ok, {_output, _status}}} ->
            {:error, "Pi CLI is installed but failed to run."}

          {:ok, :cannot_run} ->
            {:error, "Failed to execute Pi CLI health check."}

          _ ->
            {:error, "Pi CLI is installed but timed out while running `pi --version`."}
        end
    end
  end

  @muse_unfinished "Muse Code has not finished installing. Run `muse --version` on this " <>
                     "machine, then refresh its status."
  @muse_broken "Muse Code CLI could not be run. Check the binary path in provider settings."

  # Any Muse that answers `muse --version` ("Muse Code 1.4.7 (...)") is tried.
  defp check_version(id, "muse", entry) do
    result =
      with path when is_binary(path) <-
             find_executable(HalC2.ProviderCli.target(id, binary(id, "muse", entry, "muse"))) ||
               :missing,
           task =
             Task.async(fn ->
               System.cmd(path, ["--version"],
                 stderr_to_stdout: true,
                 env:
                   HalC2.Subprocess.Env.overlay([
                     {"MUSE_NO_AUTO_UPDATE", "1"} | HalC2.Subprocess.Env.probe_vars()
                   ])
               )
             end),
           {:ok, {out, 0}} <-
             Task.yield(task, HalC2.ProbeTimeout.ms("muse", id, 10_000)) || Task.shutdown(task) do
        {:ok, out}
      end

    case result do
      {:ok, out} when is_binary(out) ->
        version =
          case Regex.run(@cli_version, out) do
            [version] -> version
            nil -> "unknown"
          end

        stage(id, :version, version)
        :ok

      :missing ->
        {:error, "Muse Code was not found on this machine. Install it, or set its binary path."}

      # Its installer leaves a launcher that fetches the rest when first run, which one
      # run with MUSE_NO_AUTO_UPDATE refuses to do.
      {:ok, {out, _status}} when is_binary(out) ->
        if String.contains?(String.downcase(out), "installed binary is missing"),
          do: {:error, @muse_unfinished},
          else: {:error, @muse_broken}

      _ ->
        {:error, @muse_broken}
    end
  end

  # Grok's health starts with `grok --version`, its own updater off. Ten
  # seconds: a healthy CLI behind a shim or a virus scan can take eight.
  defp check_version(id, "grok", entry) do
    default = Application.get_env(:hal_c2, :grok_version_timeout_ms, 10_000)
    timeout = HalC2.ProbeTimeout.ms("grok", id, default)
    {program, env} = grok_program(id, entry)

    result =
      with path when is_binary(path) <- HalC2.Executable.find(program) do
        ask_version(path, env, timeout)
      else
        _ -> :failed
      end

    case result do
      {:ok, out} ->
        version =
          case Regex.run(@cli_version, out) do
            [version] -> version
            nil -> "unknown"
          end

        stage(id, :version, version)
        :ok

      :timeout ->
        {:error, "Grok CLI is installed but timed out while running `grok --version`."}

      :failed ->
        {:error, "Grok CLI is installed but failed to run."}
    end
  end

  defp check_version(_id, _driver, _entry), do: :ok

  @doc """
  `:ok`, or `{:error, message}` when `program`, which `id` is about to start by `settings`,
  is a Pi whose version HAL-C2 read and is below the floor. `HalC2.Pi.launch/2` asks before
  passing `--no-approve` (Pi 0.79.0 added it; the floor is newer), so an older Pi fails
  closed naming the floor instead of with Pi's own flag error. A program whose version was
  not read, such as one put in place since the last check, is `:ok`: the health check owns
  that case.
  """
  @spec pi_floor(String.t(), String.t(), map) :: :ok | {:error, String.t()}
  def pi_floor(id, program, settings) do
    case pi_read_version(id, program, settings) do
      nil -> :ok
      version -> pi_floor_error(version)
    end
  end

  @doc """
  `:ok`, or `{:error, message}` when the Pi of instance `id` is one whose thinking level
  cannot be set for one session: before Pi 0.84.3 that changed the user's own setting for
  every session (upstream #26069). A Pi whose version HAL-C2 has not read, one put in place
  since the last check say, is asked for it now, and is `:unknown` when it does not answer:
  nothing says then that its level may be set.
  """
  @spec pi_thinking_floor(String.t()) :: :ok | :unknown | {:error, String.t()}
  def pi_thinking_floor(id) do
    settings = HalC2.Settings.settings()
    program = binary_path(id, settings)

    case pi_read_version(id, program, settings) || pi_ask_version(id, program, settings) do
      nil ->
        :unknown

      version ->
        if Version.compare(version, @pi_thinking_minimum) == :lt,
          do:
            {:error,
             "Pi #{version} would change your global thinking level to generate text. " <>
               "Update to Pi #{@pi_thinking_minimum} or newer, or choose no thinking level " <>
               "for text generation."},
          else: :ok
    end
  end

  # The version read of `program`, unless another has taken its place since.
  defp pi_read_version(id, program, settings) do
    with {checked, version} <- :persistent_term.get({__MODULE__, id, :pi_checked}, nil),
         path when path != nil <- HalC2.ProviderCli.find(id, program, settings),
         ^checked <- HalC2.ProviderCli.identity(path) do
      version
    else
      _ -> nil
    end
  end

  defp pi_ask_version(id, program, settings) do
    with path when path != nil <- HalC2.ProviderCli.find(id, program, settings),
         do: read_cli_version(path, instance_env(id))
  end

  defp pi_floor_error(version) do
    if Version.compare(version, @pi_minimum) == :lt,
      do: {:error, "Pi #{version} is unsupported. Update to Pi #{@pi_minimum} or newer."},
      else: :ok
  end

  defp pi_version(id, output, checked) do
    case Regex.run(~r/\d+\.\d+\.\d+/, output) do
      [version] ->
        stage(id, :version, version)
        stage(id, :pi_checked, {checked, version})
        pi_floor_error(version)

      nil ->
        {:error,
         "HAL-C2 could not determine the Pi version. Pi #{@pi_minimum} or newer is required."}
    end
  end

  @doc """
  The `grok` program of instance `id` and the variables it is asked things with, its own
  updater off, or nil when a test's `:acp_commands` stands in for the agent.
  """
  @spec grok_program(String.t()) :: {String.t(), [{String.t(), String.t()}]} | nil
  def grok_program(id) do
    with false <- overridden?(id), {"grok", entry} <- instance(id) do
      grok_program(id, entry)
    else
      _ -> nil
    end
  end

  defp grok_program(id, entry) do
    env =
      instance_env(id)
      |> put_env("GROK_OAUTH2_REFERRER", "hal-c2")
      |> put_env("GROK_DISABLE_AUTOUPDATER", "1")

    {HalC2.ProviderCli.target(id, binary(id, "grok", entry, "grok")), env}
  end

  # Runs `<path> --version` under erlexec so a hang past the timeout kills the
  # OS process too, not only the Elixir task waiting on it. erlexec sets a blank
  # variable instead of unsetting it, so the program gets a whole environment.
  defp ask_version(path, env, timeout) do
    env = Map.new(Enum.to_list(env) ++ HalC2.Subprocess.Env.probe_vars())
    env = [:clear | Map.to_list(Map.merge(HalC2.Subprocess.Env.clean(), env))]
    options = [:stdout, {:stderr, :stdout}, :monitor, {:env, env}, {:kill_timeout, 1}]

    case :exec.run([path, "--version"], options) do
      {:ok, _pid, os_pid} ->
        deadline = System.monotonic_time(:millisecond) + timeout
        grok_version_output(os_pid, deadline, "")

      _ ->
        :failed
    end
  end

  defp grok_version_output(os_pid, deadline, out) do
    left = deadline - System.monotonic_time(:millisecond)

    if left <= 0 do
      kill_version(os_pid)
    else
      receive do
        {:stdout, ^os_pid, data} ->
          grok_version_output(os_pid, deadline, out <> IO.iodata_to_binary(data))

        {:DOWN, ^os_pid, :process, _pid, :normal} ->
          {:ok, out}

        {:DOWN, ^os_pid, :process, _pid, _reason} ->
          :failed
      after
        left -> kill_version(os_pid)
      end
    end
  end

  # Hard-kills the hung process and takes its DOWN, so no stray message is
  # left for the caller.
  defp kill_version(os_pid) do
    :exec.kill(os_pid, 9)

    receive do
      {:stdout, ^os_pid, _data} -> kill_version(os_pid)
      {:DOWN, ^os_pid, :process, _pid, _reason} -> :timeout
    after
      500 -> :timeout
    end
  end

  # --- per-driver fields --------------------------------------------------------

  defp driver_fields(entry, "grok", id, _instance) do
    meta = :persistent_term.get({__MODULE__, id, :meta}, nil) || %{}
    path = HalC2.ProviderUpdates.executable("grok", id)
    notice = :persistent_term.get({__MODULE__, id, :notice}, nil)

    entry
    |> Map.merge(%{
      # Grok cannot rewind its own conversation.
      "supportsConversationRollback" => false,
      "slashCommands" => grok_commands(meta["availableCommands"]),
      "workspaceSnapshots" => workspaces(id),
      "versionAdvisory" => HalC2.ProviderUpdates.advisory("grok", path, entry["version"], id)
    })
    |> Map.update!("models", &grok_reasoning(&1, get_in(meta, ["modelState", "availableModels"])))
    |> Map.update!("auth", &grok_auth(&1, id))
    |> then(fn entry ->
      cond do
        # A probe that kept the last known models warns; chats still run.
        notice && entry["status"] == "ready" ->
          Map.put(entry, "status", "warning")

        # The first look, before any probe has answered.
        entry["enabled"] && entry["version"] == nil && loading?(id) &&
            entry["status"] != "error" ->
          Map.put(entry, "message", "Checking Grok CLI availability...")

        true ->
          entry
      end
    end)
  end

  defp driver_fields(entry, "opencode", id, instance) do
    config = :persistent_term.get({__MODULE__, id, :config}, [])

    path = HalC2.ProviderUpdates.executable("opencode", id)

    entry
    |> Map.merge(%{
      "slashCommands" => :persistent_term.get({__MODULE__, id, :commands}, []),
      "skills" => :persistent_term.get({__MODULE__, id, :skills}, []),
      "workspaceSnapshots" => HalC2.Acp.OpenCodeWorkspace.all(id)
    })
    |> opencode_unchecked(id)
    |> Map.update!("models", &opencode_options(&1, config))
    |> then(
      &if(path,
        do:
          Map.put(
            &1,
            "versionAdvisory",
            HalC2.ProviderUpdates.advisory("opencode", path, &1["version"], id)
          ),
        else: &1
      )
    )
    |> opencode_version(id, instance)
  end

  defp driver_fields(entry, "pi", id, _instance) do
    # Pi's permission gate has no classifier to run auto on.
    entry =
      Map.merge(entry, %{
        "supportedRuntimeModes" => @pi_modes,
        "slashCommands" => :persistent_term.get({__MODULE__, id, :commands}, []),
        "skills" => :persistent_term.get({__MODULE__, id, :skills}, [])
      })

    entry =
      case workspaces(id) do
        [] -> entry
        snapshots -> Map.put(entry, "workspaceSnapshots", snapshots)
      end

    entry =
      case HalC2.ProviderUpdates.executable("pi", id) do
        nil ->
          entry

        path ->
          advisory = HalC2.ProviderUpdates.advisory("pi", path, entry["version"], id)
          Map.put(entry, "versionAdvisory", advisory)
      end

    cond do
      entry["status"] == "ready" and
          :persistent_term.get({__MODULE__, id, :pi_signed_out}, false) ->
        Map.merge(entry, %{
          "status" => "warning",
          "auth" => Map.put(entry["auth"], "status", "unauthenticated"),
          "message" =>
            "Pi has no usable models. Run `pi` in a terminal and use /login, or configure an API key in ~/.pi/agent."
        })

      # A read is under way and nothing is known yet.
      entry["enabled"] and :persistent_term.get({__MODULE__, id, :loading}, false) and
        :persistent_term.get({__MODULE__, id, :models}, nil) == nil and
          not Map.has_key?(entry, "message") ->
        Map.put(entry, "message", "Checking Pi CLI availability...")

      true ->
        entry
    end
  end

  # Muse maps two access modes (`promptUnmatched`, `allowAll`), cannot rewind or fork
  # its sessions, and reports no sign-in; custom models get the usual efforts.
  defp driver_fields(entry, "muse", id, _instance) do
    entry =
      entry
      |> Map.merge(%{
        "supportedRuntimeModes" => ~w(approval-required full-access),
        "slashCommands" => if(entry["enabled"], do: [@compact], else: []),
        "supportsConversationRollback" => false,
        "auth" => Map.put(entry["auth"], "status", "unknown")
      })
      |> Map.update!("models", fn models ->
        Enum.map(
          models,
          &((&1["capabilities"] && &1) || Map.put(&1, "capabilities", HalC2.Muse.capabilities()))
        )
      end)

    if entry["status"] == "ready" and
         :persistent_term.get({__MODULE__, id, :muse_signed_out}, false),
       do:
         Map.merge(entry, %{
           "status" => "warning",
           "message" => "Muse Code returned no models. Run `muse login` on this machine."
         }),
       else: entry
  end

  defp driver_fields(entry, "antigravity", id, _instance),
    do: HalC2.Acp.Antigravity.entry_fields(entry, id)

  # Cursor has a plan mode of its own, which the thread's plan toggle chooses.
  # Its account (who the key belongs to) comes from the probe's session, and
  # before any probe has answered the entry says it is still checking.
  defp driver_fields(entry, "cursor", id, _instance) do
    entry =
      entry
      |> Map.put("showInteractionModeToggle", true)
      |> Map.put("slashCommands", if(entry["enabled"], do: [@compact], else: []))
      |> Map.put("workspaceSnapshots", workspaces(id))

    account = :persistent_term.get({__MODULE__, id, :account}, nil)

    entry =
      if is_map(account) && entry["auth"]["status"] == "authenticated" do
        auth =
          entry["auth"]
          |> then(
            &if(is_binary(account["email"]),
              do: Map.put(&1, "email", account["email"]),
              else: &1
            )
          )
          |> then(
            &if(is_binary(account["label"]),
              do: Map.put(&1, "label", account["label"]),
              else: &1
            )
          )

        Map.put(entry, "auth", auth)
      else
        entry
      end

    if entry["enabled"] &&
         :persistent_term.get({__MODULE__, id, :models}, nil) == nil &&
         :persistent_term.get({__MODULE__, id, :error}, nil) == nil &&
         not Map.has_key?(entry, "message") do
      Map.put(entry, "message", "Checking Cursor SDK availability...")
    else
      entry
    end
  end

  # What a registry agent's running session advertises (`put_commands/2`), and its
  # session options with every model (`session_options/1`).
  defp driver_fields(entry, "acpRegistry", id, _instance) do
    entry
    |> Map.merge(%{
      "slashCommands" => :persistent_term.get({__MODULE__, id, :commands}, []),
      "skills" => :persistent_term.get({__MODULE__, id, :skills}, [])
    })
    |> Map.update!("models", &with_options(&1, id))
  end

  defp driver_fields(entry, _driver, _id, _instance), do: entry

  # Enabled but never read in this session (its first read is still under way):
  # the listing says so, as Codex's and Claude's do, instead of looking ready.
  # Off, it says the server URL it keeps for when it is turned back on.
  defp opencode_unchecked(entry, id) do
    cond do
      entry["enabled"] == false ->
        if setting(id, "serverUrl"),
          do:
            Map.put(
              entry,
              "message",
              "OpenCode is disabled in HAL-C2 settings. A server URL is configured."
            ),
          else: entry

      :persistent_term.get({__MODULE__, id, :models}, nil) == nil and
          :persistent_term.get({__MODULE__, id, :error}, nil) == nil ->
        Map.merge(entry, %{
          "status" => "warning",
          "message" => "OpenCode provider status has not been checked in this session yet."
        })

      true ->
        entry
    end
  end

  # An OpenCode that said no version when it started (staged as "unknown") cannot be
  # told apart from one too old to run.
  defp opencode_version(%{"version" => "unknown", "status" => status} = entry, _id, _instance)
       when status in ["ready", "warning"] do
    Map.merge(entry, %{
      "status" => "error",
      "models" => [],
      "message" =>
        "HAL-C2 could not determine the OpenCode version. OpenCode v#{@opencode_minimum} or newer is required."
    })
  end

  defp opencode_version(entry, id, _instance) do
    case stable_version(entry["version"]) do
      nil ->
        entry

      version ->
        entry = HalC2.ProviderCompatibility.put(entry)

        cond do
          Version.compare(version, @opencode_minimum) == :lt ->
            Map.merge(entry, %{
              "status" => "error",
              "models" => [],
              "message" =>
                "OpenCode v#{version} is too old. Upgrade to v#{@opencode_minimum} or newer."
            })

          entry["status"] == "ready" and
              :persistent_term.get({__MODULE__, id, :models_saved}, false) ->
            Map.merge(entry, %{
              "status" => "warning",
              "message" =>
                "OpenCode has not listed its models yet. The models it listed before are offered meanwhile."
            })

          entry["status"] == "ready" and
              :persistent_term.get({__MODULE__, id, :models}, nil) == [] ->
            Map.merge(entry, %{
              "status" => "warning",
              "message" =>
                "OpenCode is available, but it did not report any connected upstream providers."
            })

          true ->
            entry
        end
    end
  end

  # OpenCode's reasoning variants and agents per model (`openCodeCapabilitiesForModel`):
  # the variants OpenCode named for the model (`with_variants/3`), and no reasoning choice
  # for one it named none for; a model it has not been asked about yet gets the standard
  # levels. The session's `mode` choices are the primary agents.
  defp opencode_options(models, config) do
    option = fn id -> Enum.find(config, &(&1["id"] == id)) || %{} end
    agents = for %{"value" => v} <- option.("mode")["options"] || [], do: v

    Enum.map(models, fn model ->
      provider = model["slug"] |> String.split("/") |> hd()
      {variants, model} = Map.pop(model, "variants", ~w(low medium high xhigh))

      # A model whose variants name no default HAL-C2 knows keeps OpenCode's
      # own default as its choice, so its reasoning label is never blank.
      {variants, default} =
        case default_variant(provider, variants) do
          nil -> {["default" | variants], "default"}
          default -> {variants, default}
        end

      descriptors =
        [
          variants != ["default"] && select("variant", "Reasoning", variants, default),
          agents != [] &&
            select("agent", "Agent", agents, if("build" in agents, do: "build", else: hd(agents)))
        ]
        |> Enum.filter(& &1)

      Map.put(model, "capabilities", %{"optionDescriptors" => descriptors})
    end)
  end

  defp select(id, label, values, default) do
    %{
      "id" => id,
      "label" => label,
      "type" => "select",
      "options" =>
        for value <- values do
          %{"id" => value, "label" => title_case(value)}
          |> then(&if(value == default, do: Map.put(&1, "isDefault", true), else: &1))
        end
    }
    |> then(&if(default, do: Map.put(&1, "currentValue", default), else: &1))
  end

  defp default_variant(_provider, [only]), do: only

  defp default_variant(provider, variants) do
    cond do
      provider == "anthropic" or String.starts_with?(provider, "google") ->
        if "high" in variants, do: "high"

      provider in ["openai", "opencode", "opencode-go"] ->
        Enum.find(["medium", "high"], &(&1 in variants))

      true ->
        nil
    end
  end

  defp title_case(value) do
    value
    |> String.split(~r/[-_\/]+/, trim: true)
    |> Enum.map_join(" ", fn <<first::utf8, rest::binary>> ->
      String.upcase(<<first::utf8>>) <> rest
    end)
  end

  # An API key set on the instance signs Grok in; otherwise its own login does.
  defp grok_auth(auth, id) do
    key =
      Enum.find_value(instance_env(id), fn {name, value} ->
        name == "XAI_API_KEY" and String.trim(value) != ""
      end)

    cond do
      key ->
        Map.merge(auth, %{
          "status" => "authenticated",
          "type" => "api_key",
          "label" => "xAI API key"
        })

      auth["status"] == "authenticated" ->
        Map.merge(auth, %{"type" => "cached_token", "label" => "Grok account"})

      true ->
        auth
    end
  end

  # Grok's commands from `initialize`; permissions change through HAL-C2 only, and
  # /context completes without output.
  defp grok_commands(commands) do
    offered =
      for %{"name" => name} = command when is_binary(name) <- List.wrap(commands),
          name = String.trim(name),
          name != "",
          String.downcase(name) not in ["always-approve", "context"] do
        %{"name" => name}
        |> put_text("description", command["description"])
        |> then(fn c ->
          case get_in(command, ["input", "hint"]) do
            hint when is_binary(hint) and hint != "" ->
              Map.put(c, "input", %{"hint" => String.trim(hint)})

            _ ->
              c
          end
        end)
      end

    compact = Enum.find(offered, @compact, &(&1["name"] == "compact"))
    [compact | Enum.reject(offered, &(&1["name"] == "compact"))]
  end

  @max_name 128
  @max_description 1024

  # A description an agent advertises, trimmed and cut to `@max_description` characters.
  defp put_text(map, key, value) when is_binary(value) do
    case String.trim(value) do
      "" -> map
      text -> Map.put(map, key, String.slice(text, 0, @max_description))
    end
  end

  defp put_text(map, _key, _value), do: map

  # Reasoning levels a Grok model advertises in `initialize`'s model state.
  defp grok_reasoning(models, [_ | _] = available) do
    by_id = Map.new(available, &{&1["modelId"], &1["_meta"] || %{}})

    Enum.map(models, fn model ->
      case reasoning_descriptor(by_id[model["slug"]] || %{}) do
        nil -> model
        descriptor -> Map.put(model, "capabilities", %{"optionDescriptors" => [descriptor]})
      end
    end)
  end

  defp grok_reasoning(models, _available), do: models

  defp reasoning_descriptor(%{"supportsReasoningEffort" => false}), do: nil

  defp reasoning_descriptor(meta) do
    options =
      (meta["reasoningEfforts"] || [])
      |> Enum.flat_map(fn
        %{} = effort ->
          case Enum.find(
                 [effort["value"], effort["id"]],
                 &(is_binary(&1) and &1 =~ ~r/^[a-z0-9_-]+$/i)
               ) do
            nil -> []
            value -> [{value, effort}]
          end

        _ ->
          []
      end)
      |> Enum.uniq_by(&elem(&1, 0))
      |> sort_efforts()

    current =
      if Enum.any?(options, &(elem(&1, 0) == meta["reasoningEffort"])),
        do: meta["reasoningEffort"]

    advertised =
      for {value, effort} <- options,
          effort["default"] == true or effort["isDefault"] == true,
          do: value

    default = if current in advertised, do: current, else: List.first(advertised)

    if options != [] do
      %{
        "id" => "reasoningEffort",
        "label" => "Reasoning",
        "type" => "select",
        "options" =>
          for {value, effort} <- options do
            %{
              "id" => value,
              "label" =>
                (is_binary(effort["label"]) && String.trim(effort["label"]) != "" &&
                   String.trim(effort["label"])) || value
            }
            |> put_text("description", effort["description"])
            |> then(&if(value == default, do: Map.put(&1, "isDefault", true), else: &1))
          end
      }
      |> then(
        &if(current || default, do: Map.put(&1, "currentValue", current || default), else: &1)
      )
    end
  end

  @effort_rank ~w(none minimal low medium high xhigh max)

  # Grok advertises its strongest level first; the pickers and effort bars read lowest
  # to highest. Levels outside the known rank keep the order Grok gave.
  defp sort_efforts(options) do
    if Enum.all?(options, &(elem(&1, 0) in @effort_rank)),
      do: Enum.sort_by(options, &Enum.find_index(@effort_rank, fn r -> r == elem(&1, 0) end)),
      else: options
  end

  defp stable_version(version) when is_binary(version) do
    case Regex.run(~r/^v?(\d+\.\d+\.\d+)$/, String.trim(version)) do
      [_, stable] -> stable
      _ -> nil
    end
  end

  defp stable_version(_version), do: nil

  @doc """
  Starts an instance's agent in `cwd` (for `runtime_mode`, see `command/2`),
  initializes it, and calls `fun.(conn, initialize_result)`; the agent stops when
  `fun` returns. With `last_words: true` an agent that dies fails its calls with how
  it ended and the last lines it printed (`"stderr"`, redacted; show them with
  `HalC2.Acp.Stderr.last_words/2`), as a thread's runtime does, for a failure the
  user is shown; the caller traps exits meanwhile, as the connection then stops with
  that failure. `initialize_timeout:` bounds `initialize` (30 seconds by default),
  `launch:` takes the command and environment and answers those to start instead, and
  `contain:` is the agent sandbox to start it in (`HalC2.AgentSandbox.outside_turn/3`).
  `trusted: false` leaves the project's own configuration out where the agent can: Cursor,
  Muse and OpenCode; the others have no switch for it. An agent that dies before it
  answers `initialize` gives way to another installed copy (`failover/3`), but not in a
  sandbox. An error, the agent's or what `fun` returned, comes without the instance's
  secrets (`HalC2.ProviderSecrets.hide/3`).
  """
  def with_agent(id, cwd, fun, runtime_mode \\ nil, opts \\ []) do
    last_words = Keyword.get(opts, :last_words, false)

    with {:ok, command, env} <- command(id, runtime_mode, trusted: opts[:trusted]) do
      started = if(opts[:contain] == nil, do: starting(id, command))

      env =
        if opts[:trusted] == false and driver(id) == "opencode",
          do: HalC2.Acp.OpenCode.without_project_config(env),
          else: env

      launch = Keyword.get(opts, :launch, &{&1, &2})
      {command, env} = launch.(command, env)

      case run_agent(id, {command, started}, env, cwd, fun, last_words, opts) do
        {:opened, {:error, reason}} ->
          {:error, HalC2.ProviderSecrets.hide(reason, id)}

        {:opened, result} ->
          result

        {:error, reason} ->
          again = Keyword.get(opts, :again, 0)

          case failover(id, started, reason, again) do
            :next ->
              with_agent(id, cwd, fun, runtime_mode, opts)

            :again ->
              with_agent(id, cwd, fun, runtime_mode, Keyword.put(opts, :again, again + 1))

            :none ->
              {:error, HalC2.ProviderSecrets.hide(reason, id)}
          end
      end
    end
  end

  defp run_agent(id, {command, started}, env, cwd, fun, last_words, opts) do
    trapping(last_words, fn ->
      conn_opts = [
        cmd: command,
        handler: self(),
        cd: cwd,
        env: env,
        cli: started,
        contain: opts[:contain],
        # Antigravity asks for a sign-in there, which it would wait for forever.
        stderr_prefix: HalC2.Acp.Antigravity.Session.stderr_prefix(id),
        dialect: :v2,
        # A built-in agent speaks the first generation, whatever it could.
        generations: driver(id) == @registry
      ]

      conn_opts =
        if last_words,
          do: conn_opts ++ [program: program(id), stderr_tail: true, strict: strict?(id)],
          else: conn_opts

      with {:ok, conn} <- Connection.start_link(conn_opts) do
        try do
          timeout =
            Keyword.get_lazy(opts, :initialize_timeout, &initialize_ms/0)

          with {:ok, init} <- initialize(conn, id, last_words, timeout) do
            HalC2.ProviderCli.worked(started)

            if driver(id) == "opencode",
              do: HalC2.Acp.OpenCode.learn(command, get_in(init, ["agentInfo", "version"]))

            {:opened, fun.(conn, init)}
          end
        after
          if last_words, do: Connection.close(conn), else: Connection.stop(conn)

          if driver(id) == "antigravity",
            do: HalC2.Acp.Antigravity.SessionFiles.release(HalC2.Acp.Antigravity.runtime_tmp(env))
        end
      end
    end)
  end

  @doc """
  What a connection to instance `id`'s agent names it in its failures, as a thread's
  runtime does (`HalC2.JsonRpc.Connection`'s `:program`): a registry agent is "ACP".
  """
  def program(id), do: if(driver(id) == @registry, do: "ACP", else: label(id))

  @doc """
  Whether a line that is not JSON ends a connection to instance `id`'s agent
  (`HalC2.JsonRpc.Connection`'s `:strict`): a registry agent's.
  """
  def strict?(id), do: driver(id) == @registry

  # An agent that dies as it starts stops its connection before the call reaches it.
  defp initialize(conn, id, false, timeout),
    do: call_open(conn, "initialize", initialize_params(id), timeout)

  defp initialize(conn, id, true, timeout) do
    Connection.call(conn, "initialize", initialize_params(id), timeout)
  catch
    :exit, reason -> Connection.gone(conn, reason)
  end

  defp trapping(false, fun), do: fun.()
  defp trapping(true, fun), do: Connection.trapping(fun)

  @doc """
  `initialize` for management and sign-in connections to instance `id`'s agent: the client
  can show a URL (`elicitation/create`) and run a login command in a terminal, on an MC
  that can open one.
  """
  def initialize_params(id) do
    %{
      "protocolVersion" => 1,
      "clientCapabilities" => %{
        "fs" => %{"readTextFile" => false, "writeTextFile" => false},
        "terminal" => false,
        "auth" => %{"terminal" => HalC2.Terminal.available?()},
        "elicitation" => %{"url" => %{}}
      },
      "clientInfo" => client_info(id)
    }
  end

  @doc "The `clientInfo` HAL-C2 names itself with to instance `id`'s agent."
  def client_info(id) do
    if driver(id) == "antigravity",
      do: HalC2.Acp.Antigravity.client_info(id),
      else: %{"name" => "hal-c2", "version" => "0.1.0"}
  end

  @doc "The agent capabilities an instance reported when it was last probed, or `nil`."
  def capabilities(id), do: :persistent_term.get({__MODULE__, id, :capabilities}, nil)

  # A `$name` mention: a currency sign and a name, not an amount such as `$20` or `$5k`.
  @skill_mention ~r/(^|\s)\p{Sc}(?![0-9][0-9_]*(?:[kKmMbBtT]|[eE][0-9]+)?(?:\s|$))(?=[a-zA-Z0-9:_-]*[a-zA-Z])([a-zA-Z0-9][a-zA-Z0-9:_-]*)(?=\s|$)/u

  @doc """
  `text` with each `$name` that mentions one of instance `instance`'s Cursor
  skills in `cwd` written as Cursor takes it, `/name`. Other mentions, and
  amounts of money, are left as they are. The entry's workspace snapshot for
  `cwd` names the skills when one was read; only a send with no snapshot yet
  pays for a discovery scan.

  Cursor keeps a skill only the user may invoke from its model, so the instructions of
  each one the user's own words invoke follow the text (upstream #34999). `:said` is
  those words when `text` holds more (a handoff, what a window showed); a `/name`
  invokes a skill only where they start, since later on it may be a path, or a webhook's.
  A project's skill needs a project that is `:trusted`. `:home` is where the user's
  skills are, when not the instance's home.
  """
  def cursor_skill_mentions(text, instance, cwd, opts \\ []) do
    skills =
      case Enum.find(workspaces(instance), &(&1["cwd"] == cwd)) do
        %{"skills" => skills} ->
          skills

        _ ->
          home = opts[:home] || HalC2.Acp.CursorSkills.home(instance)
          HalC2.Acp.CursorSkills.discover(cwd, home)
      end

    skills = Map.new(skills, &{&1["name"], &1})
    said = opts[:said] || text

    mentioned =
      for [_, _, name] <- Regex.scan(@skill_mention, said), do: name

    commanded =
      for [_, name] <- [Regex.run(~r/\A\s*\/([a-zA-Z0-9][a-zA-Z0-9:_-]*)(?=\s|\z)/, said)],
          do: name

    instructions =
      for name <- Enum.uniq(commanded ++ mentioned),
          %{"userInvocationOnly" => true} = skill <- [skills[name]],
          skill["userInvocable"] != false,
          skill["scope"] != "project" or opts[:trusted] == true,
          body = HalC2.Acp.CursorSkills.instructions(skill),
          do: ~s(\n\n<skill name="#{name}">\n#{body}\n</skill>)

    Regex.replace(@skill_mention, text, fn match, prefix, name ->
      if is_map_key(skills, name), do: prefix <> "/" <> name, else: match
    end) <> Enum.join(instructions)
  end

  @doc """
  Whether a registry agent is signed out: one that refused its last check for want of
  a sign-in is checked again now, since the user may have signed in outside HAL-C2.
  """
  def signed_out?(id) do
    if driver(id) == @registry and :persistent_term.get({__MODULE__, id, :unauthenticated}, false) do
      reload(id)
      :persistent_term.get({__MODULE__, id, :unauthenticated}, false)
    else
      false
    end
  end

  @doc """
  Reads one instance's agent again for a client's refresh, as `reload/1`, except that a
  Pi being read for the first time is left to finish: this returns at once, its entry
  says it is still being checked, and the read's end tells the clients. One switched off
  since is not: its read is forgotten, as `reload/1` does.
  """
  def refresh(id) do
    first_read? =
      driver(id) == "pi" and checked?(id) and loading?(id) and
        :persistent_term.get({__MODULE__, id, :models}, nil) == nil and
        :persistent_term.get({__MODULE__, id, :error}, nil) == nil

    if first_read?, do: :ok, else: reload(id)
  end

  @doc """
  Reads one instance's agent again, now: what it reads is the instance's state when
  this returns, unless a `forget/1` (a settings change) overtook it.
  """
  def reload(id) do
    # Forgotten and started in one step, so no listing in between starts a read of
    # its own that would supersede this one (#459). A settings change that disables
    # the instance meanwhile forgets it after, which drops this read's generation.
    # A registry agent that cannot run yet is not started (`entry/1` says why).
    enabled = checked?(id)

    # A Grok refresh that finds no models keeps these (see the Grok read).
    if driver(id) == "grok" do
      Process.put(
        {:grok_previous_models, id},
        :persistent_term.get({__MODULE__, id, :models}, nil)
      )

      Process.put(
        {:grok_previous_version, id},
        :persistent_term.get({__MODULE__, id, :version}, nil)
      )
    end

    case locked(id, fn ->
           kept = kept_models(id)
           forget_now(id)
           if enabled, do: {start_read(id), kept}
         end) do
      nil -> :ok
      {generation, kept} -> read(id, generation, :spawn, kept)
    end

    :ok
  end

  # Whether the instance is read at all: on, here or for some project, and able to run.
  defp checked?(id),
    do: (enabled?(id) or HalC2.Settings.provider_on_in_a_project?(id)) and ready?(id)

  defp ready?(id) do
    case instance(id) do
      {@registry, instance} -> registry_readiness(id, instance) == :ok
      _ -> true
    end
  end

  # The models a registry or Cursor instance offered before a check: a check that
  # fails leaves them offered, where one that completes replaces them.
  defp kept_models(id) do
    if driver(id) in [@registry, "cursor"],
      do: :persistent_term.get({__MODULE__, id, :models}, nil)
  end

  # Under the lock, for an instance with no models: those kept from before its read.
  defp keep_models(_id, nil), do: :ok

  defp keep_models(id, kept) do
    if :persistent_term.get({__MODULE__, id, :models}, nil) == nil,
      do: HalC2.PersistentTerm.put({__MODULE__, id, :models}, kept)

    :ok
  end

  @doc """
  Forgets what was read from an instance's agent, so it is probed again. Workspace
  snapshots (`:workspaces`, kept by Pi, Cursor, Grok and OpenCode per folder) stay: they are what
  the user already saw for a folder, and only the next workspace refresh replaces
  them. So do the values a running session set on its options (`put_option/5`), and the
  options of each model (`HalC2.Acp.ModelOptions`): the next probe's options keep those
  they still offer. `drop/1` is for an instance that
  is gone, or that names another agent now.
  """
  def forget(id) do
    locked(id, fn -> forget_now(id) end)
  end

  @doc """
  Forgets an instance that was removed: `forget/1`, and its workspace snapshots,
  session option values, saved models and remembered sign-in too.
  """
  def drop(id) do
    locked(id, fn ->
      forget_now(id)
      :persistent_term.erase({__MODULE__, id, :session_set})
      :persistent_term.erase({__MODULE__, id, :model_options})
      :persistent_term.erase({__MODULE__, id, :workspaces})
      :persistent_term.erase({__MODULE__, id, :workspace_reads})
      HalC2.PersistentTerm.put({__MODULE__, id, :workspaces_epoch}, epoch(id) + 1)
      :ok
    end)

    HalC2.Acp.SavedModels.delete(id)
    HalC2.Acp.SignIn.forget(id)
    HalC2.Acp.SignIn.forget_methods(id)
  end

  @doc "The instance's workspace snapshots read so far, each with its `cwd`."
  @spec workspaces(String.t()) :: [map]
  def workspaces(id) do
    for {cwd, snapshot} <- :persistent_term.get({__MODULE__, id, :workspaces}, %{}),
        do: Map.put(snapshot, "cwd", cwd)
  end

  @typedoc "A refresh of a workspace snapshot, as `workspace_read/1` started it."
  @opaque workspace_read :: {epoch :: non_neg_integer, started :: integer}

  @doc """
  Starts a refresh of one of the instance's workspace snapshots. A refresh takes this
  before scanning and hands it to `put_workspace/4`, so a scan that outlived its instance
  (`drop/1`) cannot write a snapshot back, nor one replace what a later scan found.
  """
  @spec workspace_read(String.t()) :: workspace_read
  def workspace_read(id), do: {epoch(id), System.unique_integer([:monotonic])}

  # How many times `drop/1` has erased the instance's workspace snapshots.
  defp epoch(id), do: :persistent_term.get({__MODULE__, id, :workspaces_epoch}, 0)

  @doc """
  Keeps `snapshot` as the instance's snapshot for `cwd`, under the instance's lock so
  two refreshes of different folders both stay. `:dropped` (nothing kept) when the
  instance was dropped since `read` started, `:superseded` when a refresh that started
  after it is the one kept. Callers scan and notify outside it.
  """
  @spec put_workspace(String.t(), String.t(), map, workspace_read) ::
          :ok | :dropped | :superseded
  def put_workspace(id, cwd, snapshot, {epoch, started}) do
    locked(id, fn ->
      reads = :persistent_term.get({__MODULE__, id, :workspace_reads}, %{})

      cond do
        epoch(id) != epoch ->
          :dropped

        is_map_key(reads, cwd) and reads[cwd] > started ->
          :superseded

        true ->
          key = {__MODULE__, id, :workspaces}
          HalC2.PersistentTerm.put(key, Map.put(:persistent_term.get(key, %{}), cwd, snapshot))

          HalC2.PersistentTerm.put(
            {__MODULE__, id, :workspace_reads},
            Map.put(reads, cwd, started)
          )

          :ok
      end
    end)
  end

  defp forget_now(id) do
    for key <- [
          :models,
          :version,
          :capabilities,
          :auth_methods,
          :unauthenticated,
          :error,
          :held,
          :loading,
          :meta,
          :notice,
          :account,
          :config,
          :commands,
          :skills,
          :pi_checked,
          :pi_signed_out,
          :pi_writes,
          :muse_signed_out,
          :models_saved,
          :read
        ],
        do: :persistent_term.erase({__MODULE__, id, key})

    # Erased, not bumped: `publish/4` compares against the `nil` default, which
    # never equals a read's ref, and a forgotten (or deleted) instance leaves
    # no generation entry behind.
    :persistent_term.erase({__MODULE__, id, :generation})
    :persistent_term.erase({__MODULE__, :start_diagnosis, id})
    :ok
  end

  @doc """
  Marks an instance signed out, under the lock `forget/1` takes, and tells
  subscribed clients. Used by `HalC2.Acp.Antigravity.drop_account/1`.
  """
  def put_unauthenticated(id) do
    locked(id, fn -> HalC2.PersistentTerm.put({__MODULE__, id, :unauthenticated}, true) end)
    HalC2.Settings.notify_providers()
  end

  @doc "Whether instance `id` is recorded signed out, as its entry's auth says."
  def unauthenticated?(id),
    do: :persistent_term.get({__MODULE__, id, :unauthenticated}, false) == true

  @doc """
  Replaces an instance's models with those of a session's `configOptions`, as an
  agent reports them mid-session, and tells subscribed clients. A local OpenCode
  session still starting may list none, as may a session a registry agent reopened
  (upstream #25786); both keep the models already offered. A list OpenCode does report
  is saved (`HalC2.Acp.SavedModels`), with the reasoning
  variants of the model the session is on.
  """
  def put_models(id, config_options) do
    models = models(%{"configOptions" => config_options})
    opencode? = driver(id) == "opencode"

    held = fn -> :persistent_term.get({__MODULE__, id, :models}, nil) end
    saved = if opencode? and held.() == nil, do: last_listed(id, nil), else: []

    # Worked out again under the lock: another session may have just named the variants
    # of the model it is on.
    offered = fn ->
      if opencode?, do: with_variants(models, config_options, held.() || saved), else: models
    end

    if Enum.any?(config_options, &(&1["id"] == "model")) and
         not (models == [] and held.() not in [nil, []] and
                (opencode? or driver(id) == @registry)) do
      # As in `put_commands/2`: an unchanged list neither rewrites the
      # catalog (a `:persistent_term` put is a global GC pass) nor
      # rebroadcasts the provider list to every client. Saved models the
      # session lists again are listed now, and no longer only saved.
      stale? = fn models ->
        held.() != models or :persistent_term.get({__MODULE__, id, :models_saved}, false)
      end

      changed =
        stale?.(offered.()) and
          locked(id, fn ->
            models = offered.()
            changed = stale?.(models)

            if changed do
              # Stale only because the list was saved: clearing the flag is enough.
              if held.() != models,
                do: HalC2.PersistentTerm.put({__MODULE__, id, :models}, models)

              :persistent_term.erase({__MODULE__, id, :models_saved})
            end

            changed
          end)

      if changed do
        if opencode?, do: HalC2.Acp.SavedModels.keep(id, nil, held.() || [])
        HalC2.Settings.notify_providers()
      end
    end

    :ok
  end

  @doc """
  A session's `configOptions` with its older ACP session modes (`modes`, set through
  `session/set_mode`) as one "Mode" option. That needs two or more modes, and no
  option that is already `mode` or offers the same choices (upstream's
  `AcpSessionConfig.ts`). The option it adds has `"setBy" => "session/set_mode"`.
  """
  def session_config(session) do
    options = session["configOptions"] |> List.wrap() |> Enum.filter(&is_map/1)

    case legacy_modes(session["modes"]) do
      nil ->
        options

      mode ->
        values = &MapSet.new(choices(&1), fn c -> c["value"] end)

        if Enum.any?(options, &(&1["id"] == "mode" or values.(&1) == values.(mode))),
          do: options,
          else: options ++ [mode]
    end
  end

  defp legacy_modes(%{"availableModes" => available} = modes) when is_list(available) do
    listed =
      for(
        %{"id" => id} = mode when is_binary(id) and id != "" <- available,
        do: %{"value" => id, "name" => text(mode["name"]) || id}
      )
      |> Enum.uniq_by(& &1["value"])

    if length(listed) >= 2 do
      %{
        "id" => "mode",
        "name" => "Mode",
        "category" => "mode",
        "type" => "select",
        "currentValue" => modes["currentModeId"],
        "options" => listed,
        "setBy" => "session/set_mode"
      }
    end
  end

  defp legacy_modes(_modes), do: nil

  @doc """
  Keeps the `configOptions` a registry agent's session reports, as `put_models/2`
  keeps its models, so its session options follow what it last offered. `agent` is
  the agent the session's runtime was launched on (`config.agentId`); a runtime left
  on an agent the instance no longer names writes nothing. `:any` skips that check.
  `model` is the model the session is on, for options that do not name it.
  """
  def put_config(id, config_options, agent \\ :any, model \\ nil)

  def put_config(id, config_options, agent, model) when is_list(config_options) do
    learned = fn -> ModelOptions.learn(model_options(id), config_options, model) end

    if driver(id) == "acpRegistry" and
         (:persistent_term.get({__MODULE__, id, :config}, nil) != config_options or
            learned.() != model_options(id)) and
         locked(id, fn ->
           if runs?(id, agent) do
             put_model_options(id, learned.())
             HalC2.PersistentTerm.put({__MODULE__, id, :config}, config_options)
           end
         end) == :ok,
       do: HalC2.Settings.notify_providers()

    :ok
  end

  def put_config(_id, _config_options, _agent, _model), do: :ok

  # What each of a registry instance's models has for its own options.
  defp model_options(id),
    do: :persistent_term.get({__MODULE__, id, :model_options}, %ModelOptions{})

  defp put_model_options(id, held) do
    if held != model_options(id),
      do: HalC2.PersistentTerm.put({__MODULE__, id, :model_options}, held)

    :ok
  end

  @doc """
  Records `value` as what the registry session option `option` now holds because a
  session on `model` set it, as `put_config/4` does for `agent`'s runtime. A probe keeps
  it over the agent's default (`publish_staged/3`); defaults a session merely reports do
  not.
  """
  def put_option(id, option, value, agent \\ :any, model \\ nil) do
    # Recorded apart too, for a probe that publishes after a `forget/1` emptied the
    # config; and in one lock with the config, so a probe's publish is not undone.
    if driver(id) == "acpRegistry" and
         locked(id, fn ->
           if runs?(id, agent) do
             key = {__MODULE__, id, :config}
             old = :persistent_term.get(key, [])
             held = model_options(id)

             own? =
               model != nil and
                 Enum.any?(
                   old ++ Map.get(held.learned, model, []),
                   &(&1["id"] == option and ModelOptions.own?(&1))
                 )

             models =
               if own?, do: ModelOptions.set(held, old, model, option, value), else: held

             session_set(id, %{if(own?, do: {model, option}, else: option) => value})
             put_model_options(id, models)

             # The config may describe another model, that of the last session to report.
             others? = own? and model != held.current

             new =
               for o <- old,
                   do:
                     if(o["id"] == option and not others?,
                       do: Map.put(o, "currentValue", value),
                       else: o
                     )

             if new != old, do: HalC2.PersistentTerm.put(key, new)
             if new != old or models != held, do: :ok
           end
         end) == :ok,
       do: HalC2.Settings.notify_providers()

    :ok
  end

  @doc """
  The registry agent an instance names (`config.agentId`), the one its launch runs;
  Settings drops the instance when it changes.
  """
  def agent_id(id) do
    with {_driver, entry} <- instance(id), do: get_in(entry, ["config", "agentId"])
  end

  # Whether a runtime launched on `agent` still runs the instance's agent; Settings
  # drops the instance when its agent changes (`drop/1`), and an old runtime's later
  # writes must not come back.
  defp runs?(_id, :any), do: true
  defp runs?(id, agent), do: agent_id(id) == agent

  # The option values a session set, which a probe's options keep (`publish_staged/3`).
  # `forget/1` keeps them, as the session keeps running; `drop/1` erases them.
  defp session_set(id, values) do
    key = {__MODULE__, id, :session_set}
    set = :persistent_term.get(key, %{})
    merged = Map.merge(set, values)
    if merged != set, do: HalC2.PersistentTerm.put(key, merged)
    :ok
  end

  @max_options 16
  @max_choices 64

  @doc """
  The session options (ACP `configOptions`) a registry instance offers with each of
  its models, as option descriptors: at most #{@max_options}, each with at most
  #{@max_choices} choices, grouped choices in one list, duplicate choices and empty
  ones that are not the default dropped. The model option is the model picker's; a
  `collaboration_mode` option, and a mode option offering `plan` or `architect`, are
  the plan toggle's (`HalC2.Acp.ThreadRuntime`), so none is offered here. The
  `thought_level` option is marked as the model's reasoning control.
  """
  def session_options(id) when is_binary(id),
    do: id |> then(&:persistent_term.get({__MODULE__, &1, :config}, [])) |> session_options()

  # An option the agent names twice is the one it named first, whether or not that one
  # is offered.
  def session_options(config) when is_list(config) do
    config
    |> Enum.filter(&is_map/1)
    |> Enum.uniq_by(& &1["id"])
    |> Enum.reject(&(&1["id"] == "model" or &1["category"] == "model" or plan_option?(&1)))
    |> Enum.flat_map(&option_descriptor/1)
    |> Enum.take(@max_options)
  end

  def session_options(_config), do: []

  @doc "The session options offered with the model `model` of a registry instance."
  def session_options(id, model) do
    options = :persistent_term.get({__MODULE__, id, :config}, [])
    id |> model_options() |> ModelOptions.for_model(options, model) |> session_options()
  end

  @doc """
  The options of a session gone from the model `from`, where it reported `options`, to
  `model` without saying what it offers there.
  """
  def moved_options(id, options, from, model),
    do: ModelOptions.for_model(%{model_options(id) | current: from}, options, model)

  @doc """
  Checks a value a client picked for a registry session option against the option
  `session_options/1` offers: `:ok`, `:skip` for an option the session does not
  offer, or `{:error, message}`.
  """
  def check_option(options, id, value) do
    case Enum.find(options, &(&1["id"] == id)) do
      nil ->
        :skip

      %{"type" => "boolean"} when is_boolean(value) ->
        :ok

      %{"type" => "boolean"} ->
        {:error, invalid_option(id, value, "boolean")}

      %{"options" => choices} when is_binary(value) ->
        values = Enum.map(choices, & &1["id"])

        if value in values,
          do: :ok,
          else: {:error, invalid_option(id, value, "one of " <> Enum.join(values, ", "))}

      _ ->
        {:error, invalid_option(id, value, "string")}
    end
  end

  defp invalid_option(id, value, expected),
    do:
      "Invalid value #{Jason.encode!(value)} for session config option #{Jason.encode!(id)}: expected #{expected}"

  defp plan_option?(%{"category" => "collaboration_mode"}), do: true

  defp plan_option?(%{"category" => "mode"} = option) do
    option
    |> choices()
    |> Enum.any?(&plan_mode?(&1["value"]))
  end

  defp plan_option?(_option), do: false

  @doc """
  Whether a mode is the agent's own for planning, `plan` or `architect`. Copilot names its
  modes by address (".../session-modes#plan"), where the part after the "#" says.
  """
  def plan_mode?(mode) when is_binary(mode),
    do: mode |> String.split("#") |> List.last() |> Kernel.in(["plan", "architect"])

  def plan_mode?(_mode), do: false

  # Whether `value` is one `option` can hold: a choice it lists, or a boolean's.
  defp offers?(_option, nil), do: false
  defp offers?(%{"type" => "boolean"}, value), do: is_boolean(value)
  defp offers?(option, value), do: Enum.any?(choices(option), &(&1["value"] == value))

  # A select's choices, those of its groups included.
  defp choices(option) do
    option["options"]
    |> List.wrap()
    |> Enum.filter(&is_map/1)
    |> Enum.flat_map(&if(is_list(&1["options"]), do: &1["options"], else: [&1]))
    |> Enum.filter(&is_map/1)
  end

  defp option_descriptor(%{"id" => id, "type" => "boolean"} = option)
       when is_binary(id) and id != "" do
    [
      %{"id" => id, "label" => option_label(option), "type" => "boolean"}
      |> then(
        &if(is_boolean(option["currentValue"]),
          do: Map.put(&1, "currentValue", option["currentValue"]),
          else: &1
        )
      )
    ]
  end

  defp option_descriptor(%{"id" => id} = option) when is_binary(id) and id != "" do
    current = option["currentValue"]
    listed = choices(option)
    # An empty value is a choice only as the default: the current one, or the first
    # listed (Copilot's default agent, "", upstream #19330).
    default = if current == "" or match?([%{"value" => ""} | _], listed), do: ""

    choices =
      for %{"value" => value} = choice when is_binary(value) <- listed,
          value != "" or value == default do
        %{"id" => value, "label" => text(choice["name"]) || value}
        |> then(&if(value == current, do: Map.put(&1, "isDefault", true), else: &1))
      end
      |> Enum.uniq_by(& &1["id"])
      |> Enum.take(@max_choices)

    if choices == [] do
      []
    else
      [
        %{"id" => id, "label" => option_label(option), "type" => "select", "options" => choices}
        |> then(
          &if(is_binary(current) and Enum.any?(choices, fn c -> c["id"] == current end),
            do: Map.put(&1, "currentValue", current),
            else: &1
          )
        )
        |> then(
          &if(option["category"] == "thought_level",
            do: Map.put(&1, "role", "reasoning"),
            else: &1
          )
        )
      ]
    end
  end

  defp option_descriptor(_option), do: []

  defp option_label(option), do: text(option["name"]) || option["id"]

  defp with_options(models, id) do
    Enum.map(models, fn model ->
      own = get_in(model, ["capabilities", "optionDescriptors"]) || []

      case id |> session_options(model["slug"]) |> taken(model) do
        [] -> model
        options -> Map.put(model, "capabilities", %{"optionDescriptors" => own ++ options})
      end
    end)
  end

  @doc """
  Of a registry agent's session options (`session_options/1`), those offered with
  `model` (a model map, or nil): a descriptor of the model's own wins on a shared id.
  """
  def taken(options, model) do
    own =
      MapSet.new(get_in(model || %{}, ["capabilities", "optionDescriptors"]) || [], & &1["id"])

    Enum.reject(options, &MapSet.member?(own, &1["id"]))
  end

  @max_commands 128

  @doc """
  An `available_commands_update`'s commands as `{slash_commands, skills}`, the way a
  provider entry lists them.
  """
  @spec commands_and_skills([map]) :: {[map], [map]}
  def commands_and_skills(commands) do
    offered =
      for(%{"name" => name} = command when is_binary(name) <- commands, do: command)
      |> Enum.map(&Map.put(&1, "name", &1["name"] |> String.trim() |> String.slice(0, @max_name)))
      |> Enum.reject(&(&1["name"] in ["", "$"]))
      |> Enum.uniq_by(&String.downcase(&1["name"]))
      |> Enum.take(@max_commands)

    {skills, slash} = Enum.split_with(offered, &String.starts_with?(&1["name"], "$"))

    slash =
      for command <- slash do
        %{"name" => command["name"]}
        |> put_text("description", command["description"])
        |> then(fn c ->
          case get_in(command, ["input", "hint"]) do
            hint when is_binary(hint) and hint != "" ->
              Map.put(c, "input", %{"hint" => String.trim(hint)})

            _ ->
              c
          end
        end)
      end

    skills =
      for %{"name" => "$" <> name} = command <- skills do
        %{
          "name" => name,
          "path" => "acp://skill/" <> URI.encode_www_form(name),
          "scope" => "agent",
          "enabled" => true
        }
        |> put_text("description", command["description"])
      end

    {slash, skills}
  end

  @doc """
  Replaces an instance's commands with those its session advertises (ACP's
  `available_commands_update`), and tells subscribed clients. A name starting with
  `$` is a skill of the agent's; the rest are its slash commands. OpenCode
  advertises the commands and skills it read for the session's project, and a
  registry agent its own; other drivers' commands come from their own reads.
  """
  def put_commands(id, commands) when is_list(commands) do
    if driver(id) in ["acpRegistry", "opencode"] do
      {slash, skills} = commands_and_skills(commands)

      # Lock-free fast path for the common unchanged update; the lock (with a
      # re-check) is only taken when something appears to have changed.
      changed =
        commands_changed?(id, slash, skills) and
          locked(id, fn ->
            changed = commands_changed?(id, slash, skills)

            if changed do
              HalC2.PersistentTerm.put({__MODULE__, id, :commands}, slash)
              HalC2.PersistentTerm.put({__MODULE__, id, :skills}, skills)
            end

            changed
          end)

      if changed, do: HalC2.Settings.notify_providers()
    end

    :ok
  end

  def put_commands(_id, _commands), do: :ok

  defp commands_changed?(id, slash, skills),
    do:
      :persistent_term.get({__MODULE__, id, :commands}, []) != slash or
        :persistent_term.get({__MODULE__, id, :skills}, []) != skills

  # Model ids the user added (`config.customModels`, slugs or `%{"slug", "name",
  # "capabilities"}`) follow the agent's own, skipping any the agent already offers.
  # One without options of its own takes the agent's, which its models share.
  # A custom model without capabilities of its own gets the catalog's first model's,
  # except Muse's, whose catalog describes each model apart: those get Muse's usual efforts.
  # A registry agent that names no models runs on its own default, offered as one
  # model "Default" (`set_model/2` in `HalC2.Acp.ThreadRuntime` leaves it to the agent).
  defp named_models(@registry, []),
    do: [
      %{
        "slug" => "default",
        "name" => "Default",
        "isCustom" => false,
        "isDefault" => true,
        "capabilities" => nil
      }
    ]

  defp named_models(_driver, models), do: models || []

  defp custom_models(models, instance, driver) do
    known = MapSet.new(models, & &1["slug"])

    shared =
      if driver == "muse",
        do: HalC2.Muse.capabilities(),
        else: Enum.find_value(models, &(is_map(&1["capabilities"]) && &1["capabilities"]))

    custom =
      for entry <- List.wrap(get_in(instance, ["config", "customModels"])),
          {slug, name, capabilities} = custom_model(entry),
          is_binary(slug) and slug != "" and not MapSet.member?(known, slug),
          uniq: true,
          do: %{
            "slug" => slug,
            "name" => name,
            "isCustom" => true,
            "isDefault" => false,
            "capabilities" => capabilities || shared
          }

    models ++ custom
  end

  defp custom_model(slug) when is_binary(slug), do: {String.trim(slug), String.trim(slug), nil}

  defp custom_model(%{"slug" => slug} = model) when is_binary(slug) do
    capabilities = if is_map(model["capabilities"]), do: model["capabilities"]
    {String.trim(slug), model["name"] || String.trim(slug), capabilities}
  end

  defp custom_model(_), do: {nil, nil, nil}

  @doc "The models a session's `model` config option lists, as provider models."
  def session_models(session), do: models(session)

  @parameter_options %{"context" => "contextWindow", "fast" => "fastMode"}
  @parameter_order %{
    "effort" => 0,
    "reasoning" => 0,
    "context" => 1,
    "fast" => 2,
    "thinking" => 3
  }

  @doc "The Cursor parameter a model option of HAL-C2's is (`contextWindow` is `context`)."
  def cursor_parameter(option) do
    Enum.find_value(@parameter_options, option, fn {parameter, id} ->
      if id == option, do: parameter
    end)
  end

  @doc """
  The context window, in tokens, a Cursor model runs with under `selection`: the one the
  user chose, else the catalog's default for the model. Nil when neither says (Cursor's
  "auto" lists no window), and for every other driver.
  """
  @spec context_window(map | nil) :: pos_integer | nil
  def context_window(%{"instanceId" => id, "model" => model} = selection) do
    if driver(id) == "cursor" do
      chosen =
        for %{"id" => "contextWindow", "value" => value} <- List.wrap(selection["options"]),
            do: value

      listed =
        for %{"slug" => ^model, "capabilities" => %{"optionDescriptors" => options}} <-
              :persistent_term.get({__MODULE__, id, :models}, nil) || [],
            %{"id" => "contextWindow"} = option <- options,
            do: option["currentValue"]

      Enum.find_value(chosen ++ listed, &window_tokens/1)
    end
  end

  def context_window(_selection), do: nil

  # Cursor names a window as "200k", "1m" or a plain count.
  defp window_tokens(value) when is_binary(value) do
    case Regex.run(~r/^(\d{1,9})([km]?)$/i, String.trim(value)) do
      [_, count, unit] ->
        scale = %{"" => 1, "k" => 1_000, "m" => 1_000_000}[String.downcase(unit)]
        tokens = String.to_integer(count) * scale
        if tokens > 0, do: tokens

      nil ->
        nil
    end
  end

  defp window_tokens(_value), do: nil

  # The options a model offers, from the parameters the Cursor agent lists for it:
  # reasoning first, then
  # context size, fast mode and thinking; a true/false parameter is a switch. The
  # default is the default variant's value.
  defp parameter_capabilities(%{"parameters" => [_ | _] = parameters} = meta) do
    defaults =
      for variant <- meta["variants"] || [],
          variant["isDefault"] == true,
          %{"id" => id, "value" => value} <- variant["params"] || [],
          into: %{},
          do: {id, value}

    descriptors =
      parameters
      |> Enum.with_index()
      |> Enum.sort_by(fn {parameter, index} ->
        {Map.get(@parameter_order, parameter["id"], 4), index}
      end)
      |> Enum.flat_map(fn {parameter, _index} -> parameter_descriptor(parameter, defaults) end)
      |> Enum.uniq_by(& &1["id"])

    if descriptors != [], do: %{"optionDescriptors" => descriptors}
  end

  defp parameter_capabilities(_meta), do: nil

  defp parameter_descriptor(%{"id" => native, "values" => values} = parameter, defaults)
       when is_binary(native) and is_list(values) do
    native = String.trim(native)
    id = Map.get(@parameter_options, native, native)

    values =
      for %{"value" => value} = entry when is_binary(value) <- values,
          value = String.trim(value),
          value != "",
          do: {value, text(entry["displayName"]) || value}

    label =
      text(parameter["displayName"]) ||
        id
        |> String.replace(~r/([a-z])([A-Z])/, "\\1 \\2")
        |> String.split(~r/[\s_-]+/, trim: true)
        |> Enum.map_join(" ", &String.capitalize/1)

    default = defaults[native]

    cond do
      native == "" or values == [] ->
        []

      values |> Enum.map(&String.downcase(elem(&1, 0))) |> Enum.sort() == ["false", "true"] ->
        [
          %{"id" => id, "label" => label, "type" => "boolean"}
          |> then(
            &if(default in ["true", "false"],
              do: Map.put(&1, "currentValue", default == "true"),
              else: &1
            )
          )
        ]

      true ->
        [
          %{
            "id" => id,
            "label" => label,
            "type" => "select",
            "options" =>
              for {value, name} <- values do
                %{"id" => value, "label" => name}
                |> then(&if(value == default, do: Map.put(&1, "isDefault", true), else: &1))
              end
          }
          |> then(&if(default, do: Map.put(&1, "currentValue", default), else: &1))
        ]
    end
  end

  defp parameter_descriptor(_parameter, _defaults), do: []

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      value -> value
    end
  end

  defp text(_value), do: nil

  @max_models 256

  # "Hugging Face/DeepSeek V3" is the model "DeepSeek V3" of the provider "Hugging Face".
  defp models(session) do
    option =
      Enum.find(session["configOptions"] || [], &(&1["id"] == "model")) ||
        model_option(session["models"] || %{})

    current = option["currentValue"]

    for %{"value" => slug} = model <- Enum.take(option["options"] || [], @max_models) do
      {sub, name} =
        case String.split(String.slice(model["name"] || slug, 0, @max_name), "/", parts: 2) do
          [sub, name] ->
            {sub, name}

          [name] ->
            # A name with no provider in it (OpenCode 2's) still groups under
            # the provider its slug names.
            case String.split(slug, "/", parts: 2) do
              [sub, _] -> {sub, name}
              _ -> {nil, name}
            end
        end

      %{
        "slug" => slug,
        "name" => name,
        "isCustom" => false,
        "isDefault" => slug == current,
        "capabilities" => parameter_capabilities(model["_meta"])
      }
      |> then(&if(sub, do: Map.put(&1, "subProvider", sub), else: &1))
      |> then(
        &case model_aliases(model) do
          [] -> &1
          aliases -> Map.put(&1, "aliases", aliases)
        end
      )
    end
  end

  @doc "The other names an agent's catalog gives a model it offers (Cursor's `_meta.aliases`)."
  def model_aliases(%{"_meta" => %{"aliases" => aliases}}) when is_list(aliases),
    do: for(name <- aliases, name = text(name), do: name)

  def model_aliases(_model), do: []

  # Older ACP agents, including Kimi, advertise models outside configOptions.
  defp model_option(%{} = models) do
    %{
      "currentValue" => models["currentModelId"],
      "options" =>
        for %{"modelId" => id} = model <- models["availableModels"] || [] do
          %{"value" => id, "name" => model["name"] || id, "_meta" => model["_meta"]}
        end
    }
  end

  # What an agent sends there is its own: anything but an object offers no models.
  defp model_option(_models), do: %{}
end
