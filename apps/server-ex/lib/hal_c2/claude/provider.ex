defmodule HalC2.Claude.Provider do
  @moduledoc """
  The Claude entry in this MC's `ServerConfig.providers`, present when the `claude`
  CLI is on the MC's PATH.

  Its models are the ones the installed Claude Code lists in its `initialize` reply,
  read in the background at boot and on a model refresh (`load/1`). Until that answers,
  or when the CLI answers without them (one too old to list them), they are the Claude
  catalog of the model manifest in use (`HalC2.ModelManifest`), less those the
  installed CLI is too old to run. A read that fails (a crash, a timeout) changes
  nothing: the list read before stands, or the manifest when there was none.
  """

  alias HalC2.Claude.{EffortCaps, Session}

  @models {__MODULE__, :models}
  @capabilities {__MODULE__, :capabilities}
  @health {__MODULE__, :health}
  @workspaces {__MODULE__, :workspaces}
  @probe_timeout 20_000
  # Claude gets up to 20 seconds to report its version before it is called broken.
  @health_timeout 20_000
  # `claude auth status` arrived with Claude Code 2.0; an older CLI cannot
  # report its sign-in, so its word is not held against it.
  @auth_status_floor "2.0.0"
  # Tests name a `claude` that is not there (config/test.exs), so none runs this machine's.
  @default_command Application.compile_env(:hal_c2, :claude_default_command, ["claude"])
  @auth_env_keys ~w(
    ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL
    CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CONFIG_DIR
  )
  # What else, beside its config directory, decides which account Claude Code uses, by
  # its environment variables reference (code.claude.com/docs/en/env-vars) and, for the
  # injected token's account, `HalC2.Claude.Skills`.
  @setup_env_keys @auth_env_keys ++
                    ~w(
                      ANTHROPIC_CUSTOM_HEADERS ANTHROPIC_FEDERATION_RULE_ID
                      ANTHROPIC_ORGANIZATION_ID ANTHROPIC_PROFILE ANTHROPIC_WORKSPACE_ID
                      CLAUDE_CODE_ACCOUNT_UUID CLAUDE_CODE_OAUTH_TOKEN
                      CLAUDE_CODE_ORGANIZATION_UUID CLAUDE_CODE_USE_ANTHROPIC_AWS
                      CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD CLAUDE_CODE_USE_FOUNDRY
                      CLAUDE_CODE_USE_MANTLE
                    )
  # Gateway model discovery, by Claude Code's gateway protocol reference
  # (code.claude.com/docs/en/llm-gateway-protocol#model-discovery): off unless enabled,
  # and not run with another provider selected.
  @other_provider_keys ~w(
    CLAUDE_CODE_USE_ANTHROPIC_AWS CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD
    CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_FOUNDRY CLAUDE_CODE_USE_MANTLE
    CLAUDE_CODE_USE_VERTEX
  )
  @discovery_keys @other_provider_keys ++
                    ~w(
                      ANTHROPIC_BASE_URL CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY
                      CLAUDE_CODE_GATEWAY_MODEL_DISCOVERY_TIMEOUT_MS
                    )
  @discovery_ms 3_000
  # However long the user lets a gateway take, a check's process does not outlive this.
  @max_discovery_ms 30_000
  @last_known "Claude's last status check failed. Its account and commands are the last ones known."
  # How long an `initialize` read (account, commands, models) stands before the
  # next check reads it again; a refresh by hand always reads afresh.
  @capabilities_ttl_ms 300_000

  @effort_order ~w(low medium high xhigh max)

  @effort_labels %{
    "low" => "Low",
    "medium" => "Medium",
    "high" => "High",
    "xhigh" => "Extra High",
    "max" => "Max"
  }

  # Sent to Claude Code as no effort at all, so it picks (upstream #30511).
  @no_effort %{"id" => "default", "label" => "Default", "isDefault" => true}

  # The names Claude Code expands to models of its own, and the variable that says what
  # each one runs (upstream #34938).
  @alias_env %{
    "opus" => "ANTHROPIC_DEFAULT_OPUS_MODEL",
    "sonnet" => "ANTHROPIC_DEFAULT_SONNET_MODEL",
    "haiku" => "ANTHROPIC_DEFAULT_HAIKU_MODEL",
    "fable" => "ANTHROPIC_DEFAULT_FABLE_MODEL"
  }

  # A fetched manifest may leave Claude out; the release's own catalog then stands.
  defp catalog do
    HalC2.ModelManifest.catalog("claudeAgent") ||
      HalC2.ModelManifest.badged(
        get_in(HalC2.ModelManifest.bundled(), ["providers", "claudeAgent"])
      ) ||
      %{"defaults" => %{}, "profiles" => %{}, "models" => []}
  end

  @doc """
  The entries of every Claude instance: the built-in `claudeAgent` and each instance
  the settings add for the `claudeAgent` driver, which runs its own `binaryPath`.
  """
  @spec entries() :: [map]
  def entries do
    for id <- instances(), entry = entry(id), do: entry
  end

  @doc "The ids of every Claude instance: the built-in `claudeAgent` and those settings add."
  @spec instances() :: [String.t()]
  def instances, do: ["claudeAgent" | HalC2.Settings.instances_of("claudeAgent")]

  @doc """
  The entry of Claude instance `id`, or nil when Claude is not installed on this MC.
  An instance whose `binaryPath` names nothing is listed as not installed.
  """
  @spec entry(String.t()) :: map | nil
  def entry(id \\ "claudeAgent") do
    case executable(id) do
      nil ->
        case HalC2.Settings.not_installed_entry(id, "claudeAgent", "Claude") do
          nil ->
            nil

          entry ->
            # A bare command name was looked up on the PATH, and says so.
            if String.contains?(HalC2.Settings.instance_setting(id, "binaryPath") || "", "/") do
              entry
            else
              Map.put(entry, "message", "Claude Agent CLI (`claude`) was not found on PATH.")
            end
        end

      path ->
        enabled = HalC2.Settings.instance_enabled?(id, "claudeAgent")
        # Off on this MC but on for some project, it is checked as an enabled one is.
        checked? = enabled or HalC2.Settings.provider_on_in_a_project?(id)

        base = %{
          "instanceId" => id,
          "driver" => "claudeAgent",
          # Turned off in settings (`providers.claudeAgent.enabled`), it stays listed so it can be
          # turned back on; clients leave it out of the model picker.
          "enabled" => enabled,
          "installed" => true,
          "version" => version(path),
          "versionAdvisory" =>
            HalC2.ProviderUpdates.advisory("claudeAgent", path, version(path), id),
          "status" => "ready",
          "availability" => "available",
          "auth" => %{"status" => "authenticated"},
          "checkedAt" => HalC2.Orchestration.Entities.now(),
          "models" => models(id, path),
          "slashCommands" => slash_commands(id, path),
          "skills" => skills(id, path)
        }

        base
        |> then(fn entry ->
          case upgrade_message(version(path)) do
            nil -> entry
            message -> Map.put(entry, "message", message)
          end
        end)
        |> then(fn entry ->
          case workspace_snapshots(id, path) do
            [] -> entry
            snapshots -> Map.put(entry, "workspaceSnapshots", snapshots)
          end
        end)
        |> with_update_required()
        |> with_health(id, path, checked?)
    end
  end

  # The models a newer Claude Code brings, but for those this one lists itself.
  defp with_update_required(entry) do
    listed = Enum.map(entry["models"], & &1["slug"])

    case HalC2.ModelManifest.update_required("claudeAgent", "claudeCode", entry["version"])
         |> Enum.reject(&(&1["slug"] in listed)) do
      [] -> entry
      models -> Map.put(entry, "updateRequiredModels", models)
    end
  end

  # The entry itself carries no skills: a project's are read when a client asks
  # for its folder's (`refresh_workspace/2`, the workspace snapshots below).
  defp skills(_id, _path), do: []

  @doc """
  Reads instance `id`'s skills for a thread in `cwd` and keeps them as that
  folder's workspace snapshot on the entry, as Antigravity's refresh does. A
  turned-off instance reads no folder and offers none.
  """
  @spec refresh_workspace(String.t(), String.t()) :: :ok
  def refresh_workspace(id, cwd) do
    skills =
      if HalC2.Settings.instance_enabled?(id, "claudeAgent"),
        do: HalC2.Claude.Skills.discover(id, cwd),
        else: []

    # Claude reports its commands for the MC's own folder; the thread's project adds
    # those under its `.claude/commands`. Only the project's are kept here: Claude's
    # are joined from its cached capabilities each time the entry is built, so this
    # term never holds strings taken out of that other persistent term (a snapshot
    # that did was later found holding freed memory in place of descriptions).
    snapshot = %{
      "cwd" => cwd,
      "checkedAt" => HalC2.Orchestration.Entities.now(),
      "projectCommands" => HalC2.Claude.Skills.commands(cwd),
      "skills" => skills
    }

    workspaces = :persistent_term.get(@workspaces, %{})
    HalC2.PersistentTerm.put(@workspaces, Map.put(workspaces, {id, cwd}, snapshot))
    HalC2.Settings.notify_providers()
    :ok
  end

  defp workspace_snapshots(id, path) do
    for {{^id, _cwd}, snapshot} <- :persistent_term.get(@workspaces, %{}) do
      {project, snapshot} = Map.pop(snapshot, "projectCommands", [])
      commands = Enum.uniq_by(slash_commands(id, path) ++ project, & &1["name"])
      Map.put(snapshot, "slashCommands", commands)
    end
  end

  defp slash_commands(id, path) do
    commands =
      case cached_capabilities(id, path) do
        %{"commands" => commands} -> HalC2.ProviderUsageLimits.Claude.commands(commands)
        _ -> []
      end

    Enum.uniq_by(
      [
        %{
          "name" => "compact",
          "description" => "Summarize the conversation and reduce context usage"
        }
      ] ++ commands,
      & &1["name"]
    )
  end

  # What the health check last found, in the entry's words. The version run is the
  # check (as it always was, now with a deadline); the sign-in comes from the
  # `initialize` read the models load or the usage probe already made.
  defp with_health(entry, _id, _path, false) do
    entry
    |> Map.put("status", "warning")
    |> Map.put("message", "Claude is disabled in HAL-C2 settings.")
  end

  defp with_health(entry, id, path, true) do
    case version_health(id, path) do
      :pending ->
        entry
        |> Map.merge(%{
          "status" => "warning",
          "installed" => false,
          "version" => nil,
          "auth" => %{"status" => "unknown"},
          "message" => "Claude provider status has not been checked in this session yet."
        })

      {:error, message, version} ->
        entry
        |> Map.merge(%{
          "status" => "error",
          "version" => version,
          "auth" => %{"status" => "unknown"},
          "message" => message
        })

      {:ok, version} ->
        case auth_report(id, path, version) do
          {:unauthenticated, hint} ->
            # The sign-in hint joins whatever the entry already says (a model the
            # CLI is too old for), so neither hides the other.
            entry
            |> Map.put("status", "error")
            |> Map.put("auth", %{"status" => "unauthenticated"})
            |> Map.put("message", join_message(entry["message"], hint))

          {:authenticated, fields} ->
            Map.put(entry, "auth", Map.merge(%{"status" => "authenticated"}, fields))

          :unknown ->
            if auth_unverified?(id, path),
              do:
                unverified(
                  entry,
                  "Could not verify Claude authentication status from initialization result."
                ),
              else: entry

          :timed_out ->
            # An account that `initialize` reported is signed in whatever this check says.
            cond do
              cached_capabilities(id, path)["account"] not in [nil, ""] ->
                entry

              checked_at = HalC2.ProviderUsageLimits.account_checked_at(id) ->
                check_failed(entry, checked_at)

              true ->
                unverified(
                  entry,
                  "Could not verify Claude authentication status. Timed out while running command."
                )
            end
        end
    end
  end

  defp unverified(entry, message) do
    Map.merge(entry, %{
      "status" => "warning",
      "auth" => %{"status" => "unknown"},
      "message" => message
    })
  end

  defp join_message(nil, hint), do: hint
  defp join_message(message, hint), do: message <> " " <> hint

  @doc """
  The environment instance `instance`'s sign-in is decided by, widest first:
  the MC's own environment, the `env` of Claude's settings file in the
  instance's config directory, and the instance's variables in HAL-C2 settings.
  Only the keys that decide how Claude authenticates are read.
  """
  @spec effective_env(String.t()) :: %{optional(String.t()) => String.t()}
  def effective_env(instance \\ "claudeAgent"), do: effective_env(instance, @auth_env_keys)

  defp effective_env(instance, keys) do
    System.get_env()
    |> Map.take(keys)
    |> Map.merge(settings_env(instance, keys))
    |> Map.merge(Map.take(HalC2.Settings.instance_env(instance), keys))
  end

  @doc """
  What decides the account instance `instance`'s Claude shows, as a digest to compare
  with an earlier one: its config directory, its sign-in variables, and the account and
  organization its files name (`oauthAccount` in the account file, `apiKeyHelper` and
  `forceLoginOrgUUID` in its settings). It covers keys and tokens, so it stays in
  memory: never written down, logged or sent.
  """
  @spec setup(String.t()) :: binary
  def setup(instance) do
    variables =
      System.get_env()
      |> Map.merge(HalC2.Settings.instance_env(instance))
      |> Map.take(@setup_env_keys)

    settings = HalC2.Claude.Skills.read_settings(Path.join(config_dir(instance), "settings.json"))

    account =
      with %{} = account <- HalC2.Claude.Skills.account(instance),
           do: Map.take(account, ["accountUuid", "organizationUuid"])

    # A variable set in both places counts in each: a change of either is a new setup,
    # whichever of them Claude goes by.
    decides =
      {config_dir(instance), Enum.sort(variables),
       Enum.sort(settings_env(instance, @setup_env_keys)), account,
       Map.take(settings, ["apiKeyHelper", "forceLoginOrgUUID"])}

    binary_part(:crypto.hash(:sha256, :erlang.term_to_binary(decides, [:deterministic])), 0, 8)
  end

  @doc """
  Drops what instance `id`'s Claude listed under another `setup/1` than `setup`: the
  account and commands it reported and its models. What was read before readings named
  their setup stays until it is read again.
  """
  @spec forget_other_setups(String.t(), binary) :: :ok
  def forget_other_setups(id, setup) do
    records = :persistent_term.get(@capabilities, %{})

    case for {{^id, _path} = key, {_reply, _at, other}} <- records, other != setup, do: key do
      [] ->
        :ok

      gone ->
        update_cache(@capabilities, &Map.drop(&1, gone))
        update_cache(@models, &Map.drop(&1, gone))
        :ok
    end
  end

  # Reads of several instances end at once, and each keeps the others'.
  defp update_cache(key, fun) do
    :global.trans(
      {key, self()},
      fn ->
        cached = :persistent_term.get(key, %{})
        updated = fun.(cached)
        if updated != cached, do: HalC2.PersistentTerm.put(key, updated)
        updated != cached
      end,
      [node()]
    )
  end

  @doc """
  `entry` when the last check of its account failed: with the account and commands of the
  check at `kept`, as last known, or with the failure when there is nothing to keep (nil).
  An entry that already says something is wrong keeps saying that.
  """
  @spec check_failed(map, String.t() | nil) :: map
  def check_failed(%{"status" => "ready"} = entry, kept) when is_binary(kept) do
    # Both the `initialize` read and `claude auth status` can have failed.
    message =
      if String.contains?(entry["message"] || "", @last_known),
        do: entry["message"],
        else: join_message(entry["message"], @last_known)

    Map.merge(entry, %{"checkedAt" => kept, "message" => message})
  end

  def check_failed(%{"status" => "ready"} = entry, nil),
    do:
      unverified(
        entry,
        join_message(entry["message"], "Claude Agent CLI failed while checking account status.")
      )

  def check_failed(entry, _kept), do: entry

  @compact_buffer 33_000
  @compact_env "CLAUDE_CODE_AUTO_COMPACT_WINDOW"

  @doc """
  `launch` with the window after which Claude compacts the conversation by itself:
  the instance's Auto-compact after (`setting`) goes to the CLI with its other
  settings, and as `CLAUDE_CODE_AUTO_COMPACT_WINDOW` there too, which Claude ranks
  above the setting, so it wins over the variable in Claude's environment (Upstream
  #35737). Blank, that variable (`env`, `env_value/2`) decides, and the launch keeps it
  for the meter (`:compact_env`, Upstream #33806); neither, and Claude's default does.
  A window outside 100,000 to 1,000,000 tokens is none.
  """
  @spec auto_compact(map, term, term) :: map
  def auto_compact(launch, setting, env) do
    case {compact_window(setting), compact_window(env)} do
      {nil, nil} ->
        launch

      {nil, tokens} ->
        Map.put(launch, :compact_env, tokens)

      {tokens, _} ->
        variables = Map.put(launch.settings["env"] || %{}, @compact_env, "#{tokens}")

        settings =
          launch.settings |> Map.put("autoCompactWindow", tokens) |> Map.put("env", variables)

        %{launch | settings: settings}
    end
  end

  @doc """
  What Claude's own settings say of compacting by itself, for instance `instance` at
  `cwd` (nil for a project whose settings are not read) launched as `launch`: `:off`
  when a variable or the setting `autoCompactEnabled` turns it off (Upstream #36417),
  else the window of the highest layer that sets one Claude takes (Upstream #29220).
  """
  @spec own_compaction(map, String.t(), String.t() | nil) :: :off | pos_integer | nil
  def own_compaction(launch, instance, cwd) do
    layers = HalC2.Claude.Skills.layers(config_dir(instance, cwd), cwd, launch.settings)

    enabled =
      Enum.find_value(layers, fn settings ->
        case settings["autoCompactEnabled"] do
          enabled when is_boolean(enabled) -> {:ok, enabled}
          _ -> nil
        end
      end)

    if enabled == {:ok, false} or
         Enum.any?(["DISABLE_COMPACT", "DISABLE_AUTO_COMPACT"], &set?(layers, instance, &1)),
       do: :off,
       else: Enum.find_value(layers, &compact_window(&1["autoCompactWindow"]))
  end

  # Whether the variable `key` is on, as Claude Code reads one: from the highest layer
  # whose `env` holds it, else its environment.
  defp set?(layers, instance, key) do
    held =
      Enum.find_value(layers, fn settings ->
        case settings["env"] do
          %{^key => value} when is_binary(value) or is_number(value) or is_boolean(value) ->
            to_string(value)

          _ ->
            nil
        end
      end)

    value = held || env_value(instance, key) || ""
    String.downcase(String.trim(value)) in ["1", "true", "yes", "on"]
  end

  @doc """
  Where Claude launched as `launch` compacts on its own, for the meter: 33,000 tokens
  before its window (`auto_compact/3`, else `own_compaction/3`'s `own`) when that is
  smaller than the model's `max` (Upstream #22654), else nil: Claude compacts where it
  would for the model, or never.
  """
  @spec compacts_at(map, term, :off | pos_integer | nil) :: pos_integer | nil
  def compacts_at(launch, max, own \\ nil)
  def compacts_at(_launch, _max, :off), do: nil

  def compacts_at(launch, max, own) do
    variables = launch.settings["env"]

    window =
      (is_map(variables) && compact_window(variables[@compact_env])) || launch[:compact_env] ||
        own || compact_window(launch.settings["autoCompactWindow"])

    if is_integer(window) and is_integer(max) and window < max,
      do: window - @compact_buffer
  end

  defp compact_window(window) when is_integer(window) and window in 100_000..1_000_000,
    do: window

  defp compact_window(window) when is_binary(window) do
    case Integer.parse(String.trim(window)) do
      {tokens, ""} when tokens >= 100_000 and tokens <= 1_000_000 -> tokens
      _ -> nil
    end
  end

  defp compact_window(_window), do: nil

  @doc """
  The variable `key` as the Claude of instance `instance` reads it: the `env` of its
  settings file, which Claude applies over its own environment, else the instance's
  variables in HAL-C2 settings, else the MC's environment.
  """
  @spec env_value(String.t(), String.t()) :: String.t() | nil
  def env_value(instance, key) do
    settings_env(instance, [key])[key] || HalC2.Settings.instance_env(instance)[key] ||
      System.get_env(key)
  end

  @doc """
  The host of the custom API endpoint instance `instance`'s Claude sends its requests to,
  nil when that is Anthropic's own or not a web address.
  """
  @spec custom_endpoint_host(String.t()) :: String.t() | nil
  def custom_endpoint_host(instance) do
    with url when is_binary(url) <- trim(env_value(instance, "ANTHROPIC_BASE_URL")),
         {:ok, %URI{scheme: scheme, host: host}} <- URI.new(url),
         true <- scheme in ["http", "https"] and host not in [nil, "", "api.anthropic.com"] do
      host
    else
      _ -> nil
    end
  end

  @cache_ttl "CLAUDE_CODE_PROMPT_CACHE_TTL"
  @subagent_cache_ttl "CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL"

  @doc """
  The prompt cache lifetime the user chose for subagents of instance `instance` at
  `cwd` (nil for a project whose settings are not read), "5m" or "1h": Claude Code's
  variable for it, else the setting `subagentPromptCacheTtl`. Nil when neither says, and
  when the instance sets its conversations' lifetime itself, which Claude then follows.
  """
  @spec subagent_cache_ttl(String.t(), String.t() | nil) :: String.t() | nil
  def subagent_cache_ttl(instance, cwd) do
    if trim(env_value(instance, @cache_ttl)) == nil do
      case trim(env_value(instance, @subagent_cache_ttl)) do
        ttl when ttl in ["5m", "1h"] -> ttl
        _ -> HalC2.Claude.Skills.subagent_cache_ttl(config_dir(instance, cwd), cwd)
      end
    end
  end

  # What the machine's policy sets goes over the file (`with_policy/1`).
  defp settings_env(instance, keys) do
    Map.merge(
      own_settings_env(instance, keys),
      Map.take(HalC2.ManagedPolicy.Providers.held_variables("claudeAgent"), keys)
    )
  end

  # The `env` object of the instance's Claude settings file, keyed as written.
  # Only that fixed file under the instance's config directory is read.
  # sobelow_skip ["Traversal.FileModule"]
  defp own_settings_env(instance, keys) do
    path = Path.join(config_dir(instance), "settings.json")

    with {:ok, text} <- File.read(path),
         {:ok, %{"env" => env}} when is_map(env) <- HalC2.Claude.Skills.decode_lenient(text) do
      # Only the keys asked for, and only values an environment can carry: a
      # nested value in the file is Claude's business, not a reason to raise.
      env
      |> Map.take(keys)
      |> Enum.flat_map(fn
        {key, value} when is_binary(value) -> [{key, value}]
        {key, value} when is_number(value) or is_boolean(value) -> [{key, to_string(value)}]
        _ -> []
      end)
      |> Map.new()
    else
      _ -> %{}
    end
  end

  # The variables that say a process runs inside someone else's Claude Code
  # session. An MC started from inside one inherits them; a Claude the MC
  # starts must not act as part of that session.
  @session_env_keys ~w(CLAUDECODE CLAUDE_CODE_SESSION_ID CLAUDE_CODE_TOOL_USE_ID CLAUDE_CODE_CHILD_SESSION)

  @doc """
  The program a Claude the MC starts names as the one that started it
  (`CLAUDE_CODE_ENTRYPOINT`): Claude's settings file wins, then the instance's
  variables, else HAL-C2 itself — never the entrypoint of a Claude session
  the MC happened to be started from.
  """
  @spec entrypoint(String.t()) :: String.t()
  def entrypoint(instance \\ "claudeAgent") do
    trim(settings_env(instance, ["CLAUDE_CODE_ENTRYPOINT"])["CLAUDE_CODE_ENTRYPOINT"]) ||
      trim(HalC2.Settings.instance_env(instance)["CLAUDE_CODE_ENTRYPOINT"]) ||
      "hal-c2"
  end

  @doc """
  `pairs` with the session's entrypoint naming (`entrypoint/1`) applied, for
  every `claude` the MC spawns. Session-identity variables the MC inherited
  are a command problem, not an env one: see `scrubbed_command/2`.
  """
  @spec spawn_env(String.t(), [{String.t(), String.t()}]) :: [{String.t(), String.t()}]
  def spawn_env(instance, pairs) do
    pairs
    |> Enum.reject(fn {key, _} -> key == "CLAUDE_CODE_ENTRYPOINT" end)
    |> Kernel.++([{"CLAUDE_CODE_ENTRYPOINT", entrypoint(instance)}])
  end

  @doc """
  `command` wrapped so the Claude Code session variables the MC inherited do
  not reach the Claude it starts (`env -u`, as other adapters remove an
  inherited key). A variable the instance itself sets is kept. Unchanged on
  Windows, whose launchers `resolve_command/1` already unwrapped.
  """
  @spec scrubbed_command([String.t()], String.t()) :: [String.t()]
  def scrubbed_command(command, instance \\ "claudeAgent") do
    own = HalC2.Settings.instance_env(instance)

    unset =
      for key <- @session_env_keys,
          System.get_env(key) != nil,
          not Map.has_key?(own, key),
          do: key

    # A missing command is still reported as one: the start check looks past `env`
    # (`HalC2.Subprocess.Priority`).
    if unset == [] or elem(Application.get_env(:hal_c2, :os_type, :os.type()), 0) == :win32 do
      command
    else
      ["env"] ++ Enum.flat_map(unset, &["-u", &1]) ++ command
    end
  end

  @doc """
  The folders launch `args` add with `--add-dir`, in every spelling Claude
  takes: `--add-dir a b` (variadic, until the next flag), repeated
  `--add-dir`, and `--add-dir=a`.
  """
  @spec add_dirs([String.t()]) :: [String.t()]
  def add_dirs(args), do: args |> split_words() |> elem(0) |> add_dirs([])

  defp add_dirs([], dirs), do: Enum.reverse(dirs)
  defp add_dirs(["--add-dir=" <> dir | rest], dirs), do: add_dirs(rest, [dir | dirs])

  defp add_dirs(["--add-dir" | rest], dirs) do
    {taken, rest} = Enum.split_while(rest, &(not String.starts_with?(&1, "--")))
    add_dirs(rest, Enum.reverse(taken, dirs))
  end

  defp add_dirs([_arg | rest], dirs), do: add_dirs(rest, dirs)

  # How instance `id` is signed in, before any turn runs: a key, token or cloud
  # backend in its environment signs it in without the CLI's word; else
  # `claude auth status` decides. A CLI too old for that command, or one whose
  # answer cannot be read, is `:unknown` and falls back to what `initialize`
  # reported — except a CLI older than the command itself, which cannot report
  # its account at all and keeps the benefit of the doubt.
  defp auth_report(id, path, version) do
    env = effective_env(id)

    cond do
      cloud = cloud_backend(env) ->
        {:authenticated, cloud}

      present?(env["ANTHROPIC_API_KEY"]) or present?(env["ANTHROPIC_AUTH_TOKEN"]) ->
        label =
          if present?(env["ANTHROPIC_BASE_URL"]),
            do: "Custom API endpoint",
            else: "Claude API Key"

        {:authenticated, %{"type" => "apiKey", "label" => label}}

      true ->
        case auth_status(id, path, env) do
          :signed_in ->
            {:authenticated, %{}}

          :signed_out ->
            {:unauthenticated, sign_in_hint(id)}

          :unreadable ->
            if older?(version, @auth_status_floor), do: {:authenticated, %{}}, else: :unknown

          :timed_out ->
            :timed_out
        end
    end
  end

  # An instance with a config directory of its own signs in there: a bare
  # `claude auth login` would sign in `~/.claude` instead (upstream #32951).
  defp sign_in_hint(id) do
    own = home_path(id) || trim(HalC2.Settings.instance_env(id)["CLAUDE_CONFIG_DIR"])
    inherited = if trim(System.get_env("CLAUDE_CONFIG_DIR")), do: config_dir(id)

    where =
      case own || inherited do
        nil -> ""
        # A shell expands it to the same place.
        "~/" <> _ = dir -> ", with CLAUDE_CONFIG_DIR set to #{dir},"
        # A relative one is under the MC's folder, not the one the user signs in from.
        dir -> ", with CLAUDE_CONFIG_DIR set to #{expand_home(dir)},"
      end

    "Claude is not signed in. Run `claude auth login` on this machine#{where} to sign in."
  end

  @doc "The `auth` fields of the cloud `env` (`effective_env/1`) runs Claude on, nil for none."
  @spec cloud_backend(map) :: map | nil
  def cloud_backend(env) do
    cond do
      truthy?(env["CLAUDE_CODE_USE_BEDROCK"]) ->
        %{"type" => "bedrock", "label" => "Amazon Bedrock"}

      truthy?(env["CLAUDE_CODE_USE_VERTEX"]) ->
        %{"type" => "vertex", "label" => "Google Vertex AI"}

      true ->
        nil
    end
  end

  defp truthy?(value),
    do: is_binary(value) and String.downcase(String.trim(value)) in ["1", "true", "yes"]

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp older?(version, floor) do
    case Version.parse(version || "") do
      {:ok, parsed} -> Version.compare(parsed, floor) == :lt
      :error -> false
    end
  end

  # `claude auth status` for `id`, as last read (at most once in five minutes
  # per executable and environment): `:signed_in`, `:signed_out`, `:timed_out`, or
  # `:unreadable` when the CLI has no such command or its answer is not the
  # JSON it prints. The read runs in the background — a provider check never
  # waits on spawning Claude — so until the first read lands the sign-in is
  # `:unreadable` (unknown), and providers are re-announced when it does.
  defp auth_status(id, path, env) do
    key = {id, path, :erlang.phash2(Enum.sort(Map.take(env, @auth_env_keys)))}

    case auth_lookup(key) do
      {result, at} ->
        if System.monotonic_time(:millisecond) - at >= @capabilities_ttl_ms,
          do: refresh_auth(key, id, path)

        result

      nil ->
        refresh_auth(key, id, path)
        :unreadable
    end
  end

  # The sign-in reads, one ETS row per key: `{key, result, read_at, token}`,
  # where `result`/`read_at` are the last landed read (or nil/0) and `token`
  # is the read in flight allowed to land (or nil). Every update is a single
  # atomic ETS operation on that key's row — a claim (`insert_new`, or
  # `select_replace` on a tokenless row), a landing (`select_replace` on the
  # read's own token), a forget (`match_delete` by instance) — so concurrent
  # reads, landings and forgets on other keys can never undo one another, and
  # forgetting a key revokes its in-flight read: its landing matches nothing.
  # The table is a cache only: made on first use, and made again empty if its
  # owner went away. The three operations are exercised directly by the
  # property in `prop/hal_c2/claude_auth_cache_prop_test.exs`.

  @doc false
  def auth_table, do: HalC2.Claude.AuthCache.table()

  @doc false
  # The last landed read for `key`, as `{result, read_at}`, or nil.
  def auth_lookup(key) do
    case :ets.lookup(auth_table(), key) do
      [{^key, result, at, _token}] when result != nil -> {result, at}
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  # The match-spec guard that `$1` is `key` (a tuple literal in a head is not
  # one `select_replace` can prove keeps the key; a variable guarded equal is).
  defp auth_key_guard({id, path, hash}), do: [{:==, :"$1", {{id, path, hash}}}]

  @doc false
  # Claims the in-flight read for `key` under `token`; false when one is
  # already claimed.
  def auth_claim(key, token) do
    table = auth_table()

    :ets.insert_new(table, {key, nil, 0, token}) or
      :ets.select_replace(table, [
        {{:"$1", :"$2", :"$3", nil}, auth_key_guard(key), [{{:"$1", :"$2", :"$3", token}}]}
      ]) == 1
  rescue
    ArgumentError -> false
  end

  @doc false
  # Lands `result` read at `at` for the read claimed under `token`; false when
  # that claim is gone (forgotten or superseded), leaving no token behind.
  def auth_land(key, token, result, at) do
    :ets.select_replace(auth_table(), [
      {{:"$1", :_, :_, token}, auth_key_guard(key), [{{:"$1", result, at, nil}}]}
    ]) == 1
  rescue
    ArgumentError -> false
  end

  @doc false
  # Gives back the claim under `token` without landing a read (the read could
  # not be made), keeping the last landed answer; false when the claim is no
  # longer this read's.
  def auth_release(key, token) do
    :ets.select_replace(auth_table(), [
      {{:"$1", :"$2", :"$3", token}, auth_key_guard(key), [{{:"$1", :"$2", :"$3", nil}}]}
    ]) == 1
  rescue
    ArgumentError -> false
  end

  # One read per key at a time, whoever asked first.
  defp refresh_auth(key, id, path) do
    token = System.unique_integer([:positive, :monotonic])

    if auth_claim(key, token),
      do: Task.start(fn -> land_auth_read(key, id, path, token) end)

    :ok
  end

  @doc false
  # Reads the sign-in for a claimed key and lands it (or gives the claim
  # back). Synchronous, so a test can drive a whole read without waiting on
  # the background task `refresh_auth/3` starts.
  def land_auth_read(key, id, path, token) do
    try do
      result = run_auth_status(id, path)
      previous = auth_lookup(key)
      landed? = auth_land(key, token, result, System.monotonic_time(:millisecond))

      # Announce only a landing that changes what the entry shows: a first
      # signed-in read confirms the authenticated entry already served
      # (unless it was shown unverified), and re-announcing it would make
      # every provider check echo itself.
      if landed? and elem(previous || {:unreadable, 0}, 0) != result and
           not (result == :signed_in and previous == nil and
                  not auth_unverified?(id, path)),
         do: HalC2.Settings.notify_providers()
    after
      # A read that raised before landing gives its claim back, so the key
      # is not stranded showing whatever it last read (or unknown).
      auth_release(key, token)
    end
  end

  @doc """
  Forgets the sign-in read for instances `ids`, so their next entry reads it
  again: a refresh by hand after `claude auth login` must not keep serving
  the signed-out answer for the rest of its five minutes.
  """
  @spec forget_auth([String.t()]) :: :ok
  def forget_auth(ids) do
    table = auth_table()
    for id <- ids, do: :ets.match_delete(table, {{id, :_, :_}, :_, :_, :_})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # `path` is the instance's claude (`executable/1`), started as its sessions start it:
  # through Omarchy's dispatcher where there is one, which picks the account.
  defp run_auth_status(id, path) do
    exe = launcher(id, path)

    env =
      HalC2.ProviderCli.env(
        [exe],
        Enum.to_list(HalC2.Settings.instance_env(id)) ++ check_home(id),
        %{cli: path, id: nil}
      )

    case run_check(id, exe, ["auth", "status"], env) do
      {:ok, %{stdout: output}} ->
        case JSON.decode(String.trim(output)) do
          {:ok, %{"loggedIn" => true}} -> :signed_in
          {:ok, %{"loggedIn" => false}} -> :signed_out
          _ -> :unreadable
        end

      {:error, {:timed_out, _message}} ->
        :timed_out

      {:error, _reason} ->
        :unreadable
    end
  rescue
    _ -> :unreadable
  end

  # A health check's run of the CLI. One still running at the deadline is ended, by
  # force when it ignores SIGTERM (`HalC2.Command.run/3`), so none is left behind.
  defp run_check(id, exe, args, env) do
    env = HalC2.Subprocess.Env.probe_vars() ++ Enum.to_list(env)
    default = Application.get_env(:hal_c2, :claude_health_timeout_ms, @health_timeout)
    timeout = HalC2.ProbeTimeout.ms("claudeAgent", id, default)
    HalC2.Command.run(exe, args, [env: env, timeout: timeout] ++ check_dir())
  end

  @doc """
  Where the MC runs a `claude` that belongs to no project, as a `:cd` option: the MC's
  state folder. The MC may have started in the home folder, where some wrappers refuse
  to run (upstream #19320).
  """
  @spec check_dir() :: [cd: String.t()]
  def check_dir do
    dir = HalC2.Paths.state_dir()
    if File.dir?(dir), do: [cd: dir], else: []
  end

  @doc """
  What a `claude` run in `check_dir/0` needs to find instance `instance`'s config
  directory, as variables that go over the instance's own: its `homePath`, or the relative
  directory its variables name, which Claude would look for in the folder it runs in.
  """
  @spec check_home(String.t()) :: [{String.t(), String.t()}]
  def check_home(instance) do
    named =
      trim(HalC2.Settings.instance_env(instance)["CLAUDE_CONFIG_DIR"]) ||
        trim(System.get_env("CLAUDE_CONFIG_DIR"))

    if home_path(instance) || (named && Path.type(named) != :absolute),
      do: [{"CLAUDE_CONFIG_DIR", config_dir(instance)}],
      else: []
  end

  @doc """
  The arguments that keep every MCP server but the MC's own out of a `claude` contained by
  `contain` (nil for none). Next to an administrator's `managed-mcp.json` Claude Code
  refuses them, and loads only the servers that file names (upstream #18706). A microVM
  shows none of this machine's.
  """
  @spec strict_mcp(HalC2.AgentSandbox.spec() | nil) :: [String.t()]
  def strict_mcp(contain \\ nil) do
    here? = contain == nil or contain.tier == "os"
    if here? and managed_mcp?(), do: [], else: ["--strict-mcp-config"]
  end

  defp managed_mcp? do
    case HalC2.Claude.Skills.managed_settings_path() do
      nil -> false
      path -> path |> Path.dirname() |> Path.join("managed-mcp.json") |> File.regular?()
    end
  end

  # The program instance `id` starts to run the claude at `path`: its dispatcher, though
  # another copy may run through that by now.
  defp launcher(id, path) do
    with [exe | _] <- command(id),
         found when is_binary(found) <- HalC2.Executable.find(exe),
         true <- HalC2.ProviderCli.target(id, found) != found do
      found
    else
      _ -> path
    end
  end

  # Signed-in-ness as the last `initialize` read left it: a read that reported no
  # account could not verify it. No read yet says nothing either way.
  defp auth_unverified?(id, path) do
    case cached_capabilities(id, path) do
      nil -> false
      reply -> reply["account"] in [nil, ""]
    end
  end

  @doc """
  What instance `id`'s last version check found, without starting a new one:
  `:ok`, `:failed`, or `:pending` when none has finished. Text generation
  reads it so a writer that failed its check is not asked to write.
  """
  def health_state(id) do
    case executable(id) do
      nil ->
        :pending

      path ->
        case Map.get(:persistent_term.get(@health, %{}), {id, path}) do
          {:done, {:ok, _version}} -> :ok
          {:done, {:error, _message, _version}} -> :failed
          _ -> :pending
        end
    end
  end

  @doc """
  Records what a version check of instance `id` found, as `version_health/2`
  does when its probe answers.
  """
  def record_health(id, health) do
    case executable(id) do
      nil ->
        :ok

      path ->
        records = :persistent_term.get(@health, %{})
        HalC2.PersistentTerm.put(@health, Map.put(records, {id, path}, {:done, health}))
        :ok
    end
  end

  # The version run's outcome, checked once per executable: the first reader runs
  # it, later ones read the record. Readers while it runs see the check as pending, so its
  # end is announced for them to read again.
  defp version_health(id, path) do
    records = :persistent_term.get(@health, %{})

    case Map.get(records, {id, path}) do
      {:done, health} ->
        health

      :probing ->
        :pending

      nil ->
        HalC2.PersistentTerm.put(@health, Map.put(records, {id, path}, :probing))

        health =
          try do
            probe_version(id, path)
          rescue
            _ -> {:error, "Failed to execute Claude Agent CLI health check.", nil}
          end

        records = :persistent_term.get(@health, %{})
        HalC2.PersistentTerm.put(@health, Map.put(records, {id, path}, {:done, health}))
        HalC2.Settings.notify_providers()
        health
    end
  end

  defp probe_version(id, path) do
    case run_check(id, path, ["--version"], []) do
      {:ok, %{code: 0} = ran} ->
        {:ok, version_token(ran.stdout <> ran.stderr) || "unknown"}

      # A program that cannot be executed at all (a launcher whose interpreter
      # is gone) fails before it can say anything: the words are Exile's spawner's.
      {:ok, %{stdout: "", stderr: ""}} ->
        not_run(path)

      {:ok, %{stdout: "", stderr: "[spawner]" <> _}} ->
        not_run(path)

      {:ok, ran} ->
        {:error, "Claude Agent CLI is installed but failed to run.",
         version_token(ran.stdout <> ran.stderr)}

      {:error, {:timed_out, _message}} ->
        {:error,
         "Claude Agent CLI is installed but failed to run. Timed out while running command.", nil}

      {:error, _reason} ->
        not_run(path)
    end
  end

  defp not_run(path) do
    if HalC2.Executable.find(path),
      do: {:error, "Failed to execute Claude Agent CLI health check.", nil},
      else: {:error, "Claude Agent CLI (`claude`) was not found on PATH.", nil}
  end

  defp version_token(output) do
    case output |> String.split() |> List.first() do
      token ->
        case token && Version.parse(token) do
          {:ok, _} -> token
          _ -> nil
        end
    end
  end

  @doc """
  Reads the models each Claude instance's CLI lists (all of them by default) and keeps
  them by instance and executable, since an instance's variables (its config
  directory, a router) change what Claude Code offers. Run once in the background at
  boot and on a model refresh, never on a provider check. Each read starts the CLI,
  sends `initialize` and stops it, so nothing reaches the model. A reply without
  models goes back to the manifest; a CLI that does not answer keeps what was read
  before. Clients read the provider list again when a list changed.
  """
  @spec load(String.t() | [String.t()]) :: :ok
  def load(ids \\ instances())
  def load(id) when is_binary(id), do: load([id])

  def load(ids) when is_list(ids) do
    reads =
      for id <- ids, path = executable(id), do: {id, path}

    results =
      reads
      |> Task.async_stream(fn {id, path} -> read_models(id, path) end,
        timeout: :infinity,
        max_concurrency: 4
      )
      |> Enum.map(fn {:ok, result} -> result end)

    # Loads run at once (boot, and refreshes from several clients), so each merges what
    # it read into the latest map rather than into the one it started from.
    changed? =
      update_cache(@models, fn cached ->
        Enum.reduce(results, cached, fn
          {key, {:ok, models}}, acc -> Map.put(acc, key, models)
          {key, :none}, acc -> Map.delete(acc, key)
          {_key, :error}, acc -> acc
        end)
      end)

    if changed?, do: HalC2.Settings.notify_providers()
    :ok
  end

  @doc "Re-reads the CLI models for a single Claude instance."
  @spec load_instance(String.t()) :: :ok
  def load_instance(id) when is_binary(id), do: load([id])

  # `{key, models}`, by the executable that answered: one that ended first gave way to
  # another (`read_capabilities/1`).
  defp read_models(id, path) do
    env = HalC2.Settings.instance_env(id)
    read = keep_capabilities(id, path)

    # Variables that changed during the read (a proxy's newer models) make it stale, and
    # the read their change started may have ended first: ask again.
    if HalC2.Settings.instance_env(id) != env do
      read_models(id, path)
    else
      case read do
        {:ok, answered, %{"models" => [_ | _] = models}} -> {{id, answered}, {:ok, models}}
        {:ok, answered, _reply} -> {{id, answered}, :none}
        :error -> {{id, path}, :error}
      end
    end
  end

  # The last `initialize` reply read for an instance, when it is still fresh.
  defp cached_capabilities(id, path) do
    case Map.get(:persistent_term.get(@capabilities, %{}), {id, path}) do
      {reply, at, _setup} -> fresh(reply, at)
      # Read before readings named their setup.
      {reply, at} -> fresh(reply, at)
      nil -> nil
    end
  end

  defp fresh(reply, at),
    do: if(System.monotonic_time(:millisecond) - at < @capabilities_ttl_ms, do: reply)

  @doc """
  What `initialize` reports for instance `id` — its account, commands, agents and
  models — read at most once in five minutes. `force` reads afresh, as a refresh
  by hand does. The read itself is the models load's: a short-lived session with
  no hooks or MCP servers, so nothing reaches the model.
  """
  @spec capabilities(String.t(), String.t() | nil, boolean) :: {:ok, map} | :error
  def capabilities(id, path \\ nil, force \\ false) do
    path = path || executable(id)

    if path == nil do
      :error
    else
      case {force, cached_capabilities(id, path)} do
        {false, %{} = reply} ->
          {:ok, reply}

        _ ->
          with {:ok, _answered, reply} <- keep_capabilities(id, path), do: {:ok, reply}
      end
    end
  end

  # Reads them afresh and keeps them under the executable that answered, `path` unless it
  # gave way to another.
  defp keep_capabilities(id, path) do
    # Taken first: a setup that changes under the read leaves it outdated.
    setup = setup(id)

    with {:ok, answered, reply} <- read_capabilities(id) do
      answered = answered || path
      record = {reply, System.monotonic_time(:millisecond), setup}
      update_cache(@capabilities, &Map.put(&1, {id, answered}, record))

      {:ok, answered, reply}
    end
  end

  defp probe_timeout, do: Application.get_env(:hal_c2, :claude_probe_timeout_ms, @probe_timeout)

  # Without the user's hooks or MCP servers, as the usage probe runs it. One that ends
  # before it answers gives way to another installed `claude`. The reply comes with the one
  # that gave it, nil for a `claude` that is not chosen (`HalC2.ProviderCli.starting/2`).
  defp read_capabilities(id) do
    Process.flag(:trap_exit, true)
    claude = command(id)

    opts = [
      handler: self(),
      command:
        scrubbed_command(
          claude ++ ["--settings", ~s({"disableAllHooks":true})] ++ strict_mcp(),
          id
        ),
      persist_session: false,
      env:
        spawn_env(
          id,
          Enum.to_list(HalC2.Settings.instance_env(id)) ++
            check_home(id) ++
            HalC2.Subprocess.Env.probe_vars() ++
            [
              {"ENABLE_CLAUDEAI_MCP_SERVERS", "false"},
              {"CLAUDE_CODE_AUTO_CONNECT_IDE", "0"},
              {"CLAUDE_CODE_IDE_SKIP_AUTO_INSTALL", "1"}
            ]
        )
    ]

    started = HalC2.ProviderCli.starting(id, claude)

    case Session.start_link([cli: started] ++ check_dir() ++ opts) do
      {:ok, session} ->
        result =
          receive do
            {:claude, ^session, {:initialized, {:ok, reply}}} ->
              HalC2.ProviderCli.worked(started)
              {:ok, started[:cli], reply}

            {:claude, ^session, {:initialized, _error}} ->
              :error

            {:EXIT, ^session, reason} ->
              HalC2.ProviderCli.failover(started, reason)
          after
            HalC2.ProbeTimeout.ms("claudeAgent", id, probe_timeout()) -> :error
          end

        if match?({:ok, _, _}, result),
          do: stop_after(session, discovery_ms(id)),
          else: stop(session)

        case result do
          :next -> read_capabilities(id)
          :none -> :error
          result -> result
        end

      {:error, reason} ->
        if HalC2.ProviderCli.failover(started, reason) == :next,
          do: read_capabilities(id),
          else: :error
    end
  catch
    _, _ -> :error
  end

  defp stop(session) do
    GenServer.stop(session)
  catch
    :exit, _ -> :ok
  end

  # Claude Code asks its gateway for models once it has started and saves the answer for
  # its next start, so a check stopped as it answers never has them (upstream #30511).
  # The reader does not wait: the session outlives it, for as long as the question may take.
  defp stop_after(session, 0), do: stop(session)

  defp stop_after(session, ms) do
    Process.unlink(session)
    {:ok, _timer} = :timer.apply_after(ms, fn -> stop(session) end)
    :ok
  end

  # How long instance `id`'s Claude Code may take to ask its gateway for models: 0 when
  # it asks none. The timeout takes plain digits; any other value is the default.
  defp discovery_ms(id) do
    env = effective_env(id, @discovery_keys)
    url = text(env["ANTHROPIC_BASE_URL"])

    if on?(env["CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY"]) and url != nil and
         URI.parse(String.trim(url)).host != "api.anthropic.com" and
         not Enum.any?(@other_provider_keys, &on?(env[&1])) do
      timeout = env["CLAUDE_CODE_GATEWAY_MODEL_DISCOVERY_TIMEOUT_MS"] || ""
      ms = if timeout =~ ~r/\A\d{1,9}\z/, do: String.to_integer(timeout), else: 0
      if ms > 0, do: min(ms, @max_discovery_ms), else: @discovery_ms
    else
      0
    end
  end

  defp on?(value),
    do: String.downcase(String.trim(value || "")) not in ["", "0", "false"]

  # What Claude Code listed for instance `id`, or nil when it has not said.
  defp reported(id) do
    case executable(id) do
      nil -> nil
      path -> Map.get(:persistent_term.get(@models, %{}), {id, path})
    end
  end

  @doc false
  def installed?(id \\ "claudeAgent"), do: executable(id) != nil

  @doc false
  # Capabilities for a Claude custom model slug: manifest capabilities by exact
  # or longest slug/alias prefix (dropping `contextWindow` when the slug already
  # carries a `[...]` suffix), otherwise only the CLI effort levels and the thinking
  # switch that `launch/3`'s unknown-model branch actually honors, which are also those
  # of one named like an alias of Claude Code's (`custom_alias?/2`).
  def custom_model_capabilities(slug) when is_binary(slug) do
    trimmed = String.trim(slug)

    case if(is_map_key(@alias_env, trimmed), do: nil, else: match_manifest_entry(trimmed)) do
      {_kind, entry} ->
        caps = manifest_profile(entry)["capabilities"]
        if suffixed?(trimmed), do: drop_context_window(caps), else: caps

      nil ->
        fallback_custom_capabilities()
    end
  end

  def custom_model_capabilities(_slug), do: nil

  defp fallback_custom_capabilities do
    %{
      "optionDescriptors" => [
        %{
          "id" => "effort",
          "label" => "Reasoning",
          "type" => "select",
          "options" =>
            Enum.map(@effort_order, &%{"id" => &1, "label" => Map.fetch!(@effort_labels, &1)})
        },
        # No `currentValue`: until the user chooses, Claude's own default holds.
        %{"id" => "thinking", "label" => "Thinking", "type" => "boolean"}
      ]
    }
  end

  # Thinking switched on or off for a model neither Claude Code nor the manifest knows.
  defp chosen_thinking(%{"thinking" => on?}) when is_boolean(on?),
    do: %{"alwaysThinkingEnabled" => on?}

  defp chosen_thinking(_options), do: %{}

  defp drop_context_window(%{"optionDescriptors" => descriptors} = caps)
       when is_list(descriptors) do
    Map.put(caps, "optionDescriptors", Enum.reject(descriptors, &(&1["id"] == "contextWindow")))
  end

  defp drop_context_window(caps), do: caps

  defp match_manifest_entry(slug) when is_binary(slug) do
    base = String.replace(String.downcase(String.trim(slug)), ~r/\[[^\]]*\]$/, "")

    case find(base) do
      %{} = exact ->
        {:exact, exact}

      nil ->
        catalog()["models"]
        |> Enum.flat_map(fn model ->
          for key <- [model["slug"] | model["aliases"] || []],
              is_binary(key),
              down = String.downcase(key),
              String.starts_with?(base, down <> "-") or String.starts_with?(base, down <> ".") do
            {String.length(down), model}
          end
        end)
        |> Enum.max_by(&elem(&1, 0), fn -> nil end)
        |> case do
          {_len, model} -> {:prefix, model}
          nil -> nil
        end
    end
  end

  defp match_manifest_entry(_slug), do: nil

  defp custom_endpoint?(id) do
    HalC2.Plugins.ProviderRoutes.get(id) != nil or
      case effective_env(id)["ANTHROPIC_BASE_URL"] do
        url when is_binary(url) -> String.trim(url) != ""
        _ -> false
      end
  end

  # An instance behind a plugin's proxy lists what the proxy serves beside what the CLI
  # reports; behind another endpoint nobody can say, so the manifest fills in.
  defp models(id, path) do
    # A project's settings are not read here: the entry is every project's.
    layers = HalC2.Claude.Skills.layers(config_dir(id), nil)
    for model <- EffortCaps.mark(all_models(id, path), layers), do: Map.delete(model, "adapter")
  end

  defp all_models(id, path) do
    served = served_models(id)

    case reported(id) do
      nil when served != [] ->
        List.update_at(served, 0, &Map.put(&1, "isDefault", true))

      nil ->
        manifest_models(version(path))

      reported ->
        endpoint = endpoint(id)
        from_cli = cli_models(reported, endpoint)

        others =
          cond do
            served != [] -> served
            endpoint[:custom_endpoint?] -> manifest_models(version(path))
            true -> []
          end

        if endpoint[:gateway?],
          do: name_default(from_cli, others),
          else: merge_models(from_cli, others)
    end
  end

  # What `cli_models/2` is told of where instance `id`'s models come from.
  defp endpoint(id),
    do: [custom_endpoint?: custom_endpoint?(id), gateway?: discovery_ms(id) > 0]

  # The merged list without the CLI's `default` row, which behind a gateway points at a
  # model the list has, or at one only the row names: that model is the default, and a
  # thread saved on `default` finds it. A row that names none leaves the manifest's.
  defp name_default(from_cli, others) do
    {pointer, named} = Enum.split_with(from_cli, &(&1["slug"] == "default"))
    models = merge_models(named, others)

    case pointer do
      [%{"aliases" => [target | _]} = row] ->
        covers? = &(bare(target) in names(&1))
        only = Map.merge(row, %{"slug" => target, "name" => target, "aliases" => []})
        models = if Enum.any?(models, covers?), do: models, else: [only | models]
        default = Enum.find(models, covers?)

        for model <- models do
          if model == default,
            do: %{model | "isDefault" => true, "aliases" => model["aliases"] ++ ["default"]},
            else: %{model | "isDefault" => false}
        end

      _ ->
        models
    end
  end

  # The names a model goes by, to compare: in lower case, without a suffix such as `[1m]`.
  defp names(model),
    do: for(name <- [model["slug"] | model["aliases"] || []], is_binary(name), do: bare(name))

  defp bare(name), do: name |> String.downcase() |> unsuffixed()

  # The catalog's slug for a model id that may carry a release date, else the id: a date
  # on one the catalog does not know may tell it from another.
  defp undated(id) do
    id = bare(id)
    (find(id) || find(String.replace(id, ~r/-\d{8}$/, "")) || %{})["slug"] || id
  end

  defp served_models(id) do
    for %{"slug" => slug} = model <-
          (HalC2.Plugins.ProviderRoutes.models(id) || %{})["models"] || [] do
      %{
        "slug" => slug,
        "name" => model["name"],
        "aliases" => [],
        "isCustom" => false,
        "isDefault" => false,
        "isLegacy" => model["isLegacy"] == true,
        "capabilities" => custom_model_capabilities(slug)
      }
    end
  end

  # A short name (`opus`) covers the model Claude Code runs for it, not the one the
  # manifest gives that name: it may run an older one, or one the user set.
  defp merge_models(from_cli, others) do
    covered =
      from_cli
      |> Enum.flat_map(fn
        %{"resolvedModel" => id} = row -> names(%{row | "slug" => undated(id)})
        row -> names(row)
      end)
      |> MapSet.new()

    has_default? = Enum.any?(from_cli, &(&1["isDefault"] == true))

    taken = MapSet.new(from_cli, &bare(&1["slug"]))

    extra =
      for model <- others, not Enum.any?(names(model), &MapSet.member?(covered, &1)) do
        aliases = Enum.reject(model["aliases"] || [], &(bare(&1) in taken))
        model = Map.put(model, "aliases", aliases)
        if has_default?, do: Map.put(model, "isDefault", false), else: model
      end

    from_cli ++ extra
  end

  @doc false
  # The rows Claude Code listed as entry models, in its order, each with the adapter
  # settings `launch/3` runs it with. A row's `value` is its slug and its
  # `resolvedModel` an alias, so a thread saved under the canonical id finds the row
  # that covers it. The `default` row names the CLI's default: the row it resolves to
  # is marked default and takes `default` as an alias, or it stays as a model of its own.
  # A row picked by an alias (`opus`) also names, as `resolvedModel`, the model the
  # installed CLI runs for it, so the picker can say which version that is.
  def cli_models(reported, opts \\ []) do
    rows =
      for %{"value" => value} = row <- reported, is_binary(value) and value != "", do: row

    default = Enum.find(rows, &(&1["value"] == "default"))

    covering =
      default &&
        (Enum.find(rows, &(&1 != default and resolved(&1) == resolved(default))) ||
           Enum.find(rows, &(&1 != default and same_claude_5?(&1, default))))

    rows = if covering, do: List.delete(rows, default), else: rows
    default_value = (covering || default || %{})["value"]
    values = MapSet.new(rows, &String.downcase(&1["value"]))

    {models, _claimed} =
      Enum.map_reduce(rows, values, fn row, claimed ->
        aliases =
          [row["resolvedModel"] | if(row == covering, do: ["default"], else: [])]
          |> Enum.filter(&(is_binary(&1) and not MapSet.member?(claimed, String.downcase(&1))))

        profile = known_profile(row)

        model = %{
          "slug" => row["value"],
          "name" => text(row["displayName"]) || row["value"],
          "aliases" => aliases,
          "isCustom" => false,
          "isDefault" => row["value"] == default_value,
          "isLegacy" => false,
          "capabilities" => cli_capabilities(row, profile, opts),
          "adapter" => cli_adapter(row, profile)
        }

        model = if alias?(row), do: Map.put(model, "resolvedModel", resolved_id(row)), else: model

        {model, Enum.reduce(aliases, claimed, &MapSet.put(&2, String.downcase(&1)))}
      end)

    models
  end

  defp resolved(row), do: String.downcase(row["resolvedModel"] || row["value"])

  # A Claude 5 model has one window, so Claude Code's `claude-opus-5-6[1m]` for its
  # default and `claude-opus-5-6` for `opus` are one model.
  defp same_claude_5?(row, other) do
    [a, b] = for row <- [row, other], do: String.replace_suffix(resolved(row), "[1m]", "")
    a == b and claude_5?(a)
  end

  # Whether the row's value names its model by an alias rather than by the model's
  # own id: `opus` does, `claude-opus-5-5[1m]` resolving to itself does not.
  defp alias?(row),
    do: is_binary(row["resolvedModel"]) and resolved(row) != String.downcase(row["value"])

  # The manifest profile of the model a row resolves to, without a context suffix
  # such as `[1m]`, or an empty one when the manifest does not know it.
  defp known_profile(row) do
    base = String.replace(row["resolvedModel"] || row["value"], ~r/\[[^\]]*\]$/, "")

    case find(base) do
      nil -> %{}
      entry -> profile(entry)
    end
  end

  # The levels Claude Code reports make the effort select. The manifest profile adds
  # what the CLI does not list: its other options (thinking, context window) and the
  # efforts it knows how to run otherwise (ultrathink in the prompt). Fast mode is
  # offered when the CLI says the model has it; the context window is not when the
  # row's id already names one. A gateway's own model (one the manifest does not know)
  # takes only an effort, and none unless one is picked.
  defp cli_capabilities(row, profile, opts) do
    known = get_in(profile, ["capabilities", "optionDescriptors"]) || []
    effort_map = get_in(profile, ["adapter", "claudeCode", "effortMap"]) || %{}
    custom_endpoint? = Keyword.get(opts, :custom_endpoint?, false)
    levels = for level <- List.wrap(row["supportedEffortLevels"]), is_binary(level), do: level
    gateways_own? = Keyword.get(opts, :gateway?, false) and profile == %{}

    effort_desc =
      cond do
        levels != [] and gateways_own? ->
          Map.update!(effort(levels, nil, %{}), "options", &[@no_effort | &1])

        levels != [] ->
          effort(levels, descriptor(known, "effort"), effort_map)

        row["supportsEffort"] == false ->
          nil

        not custom_endpoint? and Map.has_key?(row, "supportedEffortLevels") and
            row["supportedEffortLevels"] == [] ->
          nil

        true ->
          descriptor(known, "effort")
      end

    fast =
      cond do
        gateways_own? ->
          nil

        row["supportsFastMode"] == true ->
          descriptor(known, "fastMode") ||
            %{"id" => "fastMode", "label" => "Fast Mode", "type" => "boolean"}

        row["supportsFastMode"] == nil and custom_endpoint? ->
          descriptor(known, "fastMode")

        true ->
          nil
      end

    others =
      for %{"id" => id} = descriptor <- known,
          id not in ["effort", "fastMode"],
          # Ultracode needs the effort it was made for.
          id != "ultracode" or option?((effort_desc || %{})["options"] || [], "xhigh"),
          not (id == "contextWindow" and (suffixed?(row["value"]) or claude_5?(resolved_id(row)))),
          do: descriptor

    case Enum.reject([effort_desc, fast | others], &is_nil/1) do
      [] -> nil
      descriptors -> %{"optionDescriptors" => descriptors}
    end
  end

  defp effort(levels, known, effort_map) do
    known_options = (known || %{})["options"] || []

    listed =
      for level <- levels,
          do:
            Enum.find(known_options, &(&1["id"] == level)) ||
              %{"id" => level, "label" => @effort_labels[level] || level}

    extras =
      for %{"id" => id} = option <- known_options,
          id not in levels,
          Map.has_key?(effort_map, id),
          effort_map[id] == nil or effort_map[id] in levels,
          do: option

    options = listed ++ extras

    injected =
      for id <- (known || %{})["promptInjectedValues"] || [], option?(options, id), do: id

    %{"id" => "effort", "label" => "Reasoning", "type" => "select", "options" => options}
    |> then(&if injected == [], do: &1, else: Map.put(&1, "promptInjectedValues", injected))
  end

  defp option?(options, id), do: Enum.any?(options, &(&1["id"] == id))

  # How the CLI runs a listed row: the profile's adapter, less mappings for levels the
  # CLI now runs itself, and without context suffixes on an id that carries one;
  # `modelId` is the model the row resolves to (`launch_name/3`).
  defp cli_adapter(row, profile) do
    adapter = get_in(profile, ["adapter", "claudeCode"]) || %{}
    levels = List.wrap(row["supportedEffortLevels"])

    adapter
    |> Map.put(
      "modelId",
      String.replace(resolved_id(row), ~r/\[[^\]]*\]$/, "")
    )
    |> Map.update("effortMap", %{}, &Map.drop(&1, levels))
    |> then(&if suffixed?(row["value"]), do: Map.delete(&1, "modelSuffixes"), else: &1)
    |> then(&claude_5_window(&1, resolved_id(row)))
  end

  defp resolved_id(row), do: row["resolvedModel"] || row["value"]

  # A Claude 5 model, whether picked by its own id (`claude-opus-5-5`) or by an alias
  # the CLI resolves to one (`opus`), always runs with a 1M context window, so there is
  # nothing to choose. It launches under the name it was picked by with the `[1m]`
  # suffix (`claude-opus-5-5[1m]`, `opus[1m]`): Claude Code treats the spellings as one
  # 1M model, and the suffix keeps a CLI that predates a model's native 1M window from
  # starting it at 200k.
  defp claude_5?(id), do: is_binary(id) and id =~ ~r/^claude-[a-z]+-5(-|\[|$)/

  defp claude_5_window(adapter, id) do
    if claude_5?(id),
      do:
        adapter
        |> Map.drop(["modelSuffixes", "contextWindowTokens"])
        |> Map.merge(%{"fixedContextWindowTokens" => 1_000_000, "fixedModelSuffix" => "[1m]"}),
      else: adapter
  end

  # A manifest entry's profile, with a Claude 5 model's fixed window (`claude_5_window/2`).
  defp manifest_profile(%{"slug" => slug} = entry) do
    profile = profile(entry)

    if claude_5?(slug) do
      descriptors =
        for descriptor <- get_in(profile, ["capabilities", "optionDescriptors"]) || [],
            descriptor["id"] != "contextWindow",
            do: descriptor

      adapter = claude_5_window(get_in(profile, ["adapter", "claudeCode"]) || %{}, slug)

      profile
      |> Map.update("capabilities", %{}, &Map.put(&1 || %{}, "optionDescriptors", descriptors))
      |> Map.put("adapter", %{"claudeCode" => adapter})
    else
      profile
    end
  end

  defp suffixed?(value) when is_binary(value), do: String.ends_with?(value, "]")
  defp suffixed?(_), do: false

  defp text(value) when is_binary(value), do: if(String.trim(value) == "", do: nil, else: value)
  defp text(_value), do: nil

  # The catalog's models the CLI at `version` can run, in manifest order. The short name
  # and the default of one it cannot go to the model `runnable/2` puts in its place.
  defp manifest_models(version) do
    catalog = catalog()
    {models, gated} = Enum.split_with(catalog["models"], &runs?(&1, version))
    default = default_entry(version)["slug"]

    inherited =
      for model <- gated, name = short_name(model), name in (model["aliases"] || []) do
        {runnable(model, version)["slug"], name}
      end

    for model <- models do
      %{
        "slug" => model["slug"],
        "name" => model["name"],
        "aliases" =>
          for({slug, name} <- inherited, slug == model["slug"], do: name) ++
            (model["aliases"] || []),
        "isCustom" => false,
        "isDefault" => model["slug"] == default,
        "isLegacy" => model["status"] == "legacy",
        "capabilities" => manifest_profile(model)["capabilities"],
        "adapter" => get_in(manifest_profile(model), ["adapter", "claudeCode"])
      }
      |> then(&if model["badge"], do: Map.put(&1, "badge", model["badge"]), else: &1)
    end
  end

  @doc """
  The model a thread of `instance` that names none runs on: the catalog's default, or
  what stands in for it on a CLI too old for it, as the instance's list marks it. With
  no catalog it is a short name, which Claude Code itself takes for the model it has.
  """
  @spec default_model(String.t()) :: String.t()
  def default_model(instance), do: default_entry(cli_version(instance))["slug"] || "opus"

  # The catalog's default as the CLI at `version` can run it (`runnable/2`). Where the
  # catalog names none, or the CLI is too old for all of that family, it is the first
  # model in the catalog's order that the CLI can run.
  defp default_entry(version) do
    catalog = catalog()
    named = runnable(find(get_in(catalog, ["defaults", "chat"])), version)

    if named && (runs?(named, version) or Version.parse(version) == :error),
      do: named,
      else: Enum.find(catalog["models"], named, &runs?(&1, version))
  end

  @doc """
  How instance `instance`'s CLI runs `model` with the options picked in the composer
  (option id -> value): the model id (a context window adds its suffix, such as
  `[1m]`), the `--effort` level, `--settings` (fast mode, thinking, ultracode), and an
  effort the CLI has no level for, which goes in the prompt instead (`prompt/2`). A
  model the CLI listed runs under the name it was picked by, with the options its
  entry offers; another the manifest knows runs under its manifest id. A model
  neither knows runs as named, with only an effort the CLI has a level for
  (Upstream #20849) and thinking when the user chose it (Upstream #28024).
  """
  @spec launch(String.t() | nil, map, String.t()) :: %{
          model: String.t() | nil,
          effort: String.t() | nil,
          settings: map,
          prompt_effort: String.t() | nil,
          context_window: pos_integer
        }
  def launch(model, options, instance \\ "claudeAgent") do
    case spec(model, instance) do
      nil ->
        %{
          model: model,
          effort: if(Map.has_key?(@effort_labels, options["effort"]), do: options["effort"]),
          settings: Map.merge(alias_settings(model, instance), chosen_thinking(options)),
          prompt_effort: nil,
          context_window: 200_000
        }

      %{"slug" => slug, "capabilities" => capabilities, "adapter" => adapter} ->
        descriptors = (capabilities || %{})["optionDescriptors"] || []

        options =
          options
          |> Enum.map(fn {id, value} -> %{"id" => id, "value" => value} end)
          |> saved_options(descriptors)
          |> Map.new(&{&1["id"], &1["value"]})

        effort = choice(descriptors, "effort", options)

        suffix =
          adapter["fixedModelSuffix"] ||
            Enum.find_value(adapter["modelSuffixes"] || %{}, "", fn {id, suffixes} ->
              suffixes[choice(descriptors, id, options)]
            end)

        settings = %{
          "fastMode" => toggle(descriptors, "fastMode", options),
          "alwaysThinkingEnabled" => toggle(descriptors, "thinking", options),
          "ultracode" => toggle(descriptors, "ultracode", options)
        }

        injected = (descriptor(descriptors, "effort") || %{})["promptInjectedValues"] || []

        %{
          model: launch_name(slug, adapter, suffix),
          effort:
            if(effort != @no_effort["id"],
              do: Map.get(adapter["effortMap"] || %{}, effort, effort)
            ),
          settings: Map.reject(settings, fn {_, value} -> value == nil end),
          prompt_effort: if(effort in injected, do: effort),
          context_window:
            adapter["fixedContextWindowTokens"] ||
              get_in(adapter, [
                "contextWindowTokens",
                choice(descriptors, "contextWindow", options)
              ]) ||
              200_000
        }
    end
  end

  @doc """
  Whether `model` takes the option `id` (such as `"effort"`). A model neither the CLI
  listed nor the manifest knows is taken to, as its options are the user's to choose.
  """
  @spec offers_option?(String.t() | nil, String.t(), String.t()) :: boolean
  def offers_option?(model, id, instance \\ "claudeAgent") do
    case spec(model, instance) do
      nil ->
        true

      %{"capabilities" => capabilities} ->
        descriptor((capabilities || %{})["optionDescriptors"] || [], id) != nil

      _ ->
        true
    end
  end

  # A chosen context suffix goes on `modelId`, the model a listed row resolves to. A
  # fixed one goes on the name the model was picked by, alias included (`opus[1m]`),
  # except the CLI's `default`, which has no suffixed spelling.
  defp launch_name(slug, _adapter, ""), do: slug

  defp launch_name(slug, %{"fixedModelSuffix" => suffix}, suffix)
       when slug != "default",
       do: String.replace(slug, ~r/\[[^\]]*\]$/, "") <> suffix

  defp launch_name(slug, adapter, suffix), do: (adapter["modelId"] || slug) <> suffix

  @doc """
  The config directory instance `instance`'s Claude uses: its `homePath` setting
  (`~` expanded) when set, else the MC's own `CLAUDE_CONFIG_DIR` (a relative one
  resolved from `cwd`, `~` left as written), else `.claude` in the user's home, or in
  `home` when one is given.
  """
  @spec config_dir(String.t(), String.t() | nil, String.t() | nil) :: String.t()
  def config_dir(instance \\ "claudeAgent", cwd \\ nil, home \\ nil) do
    cond do
      home = home_path(instance) ->
        expand_home(home)

      env = trim(HalC2.Settings.instance_env(instance)["CLAUDE_CONFIG_DIR"]) ->
        expand_home(env)

      env = trim(System.get_env("CLAUDE_CONFIG_DIR")) ->
        if Path.type(env) == :absolute, do: env, else: Path.absname(env, cwd || File.cwd!())

      true ->
        Path.join(home || System.get_env("HOME") || System.user_home!(), ".claude")
    end
  end

  @doc """
  The file Claude Code keeps instance `instance`'s account in: `.claude.json` inside a
  config directory someone chose, or beside the default one, in the user's home.
  """
  @spec account_file(String.t()) :: String.t()
  def account_file(instance \\ "claudeAgent") do
    dir = config_dir(instance)

    chosen? =
      home_path(instance) || trim(HalC2.Settings.instance_env(instance)["CLAUDE_CONFIG_DIR"]) ||
        trim(System.get_env("CLAUDE_CONFIG_DIR"))

    Path.join(if(chosen?, do: dir, else: Path.dirname(dir)), ".claude.json")
  end

  @doc "The instance's own config directory (`homePath`) when it sets one."
  @spec home_path(String.t()) :: String.t() | nil
  def home_path(instance \\ "claudeAgent"),
    do: trim(HalC2.Settings.instance_setting(instance, "homePath"))

  defp trim(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trim(_value), do: nil

  @doc "A `homePath` with a leading `~` filled in from the MC's HOME, as a shell would."
  @spec expand_home(String.t()) :: String.t()
  def expand_home("~" <> rest) do
    home = System.get_env("HOME") || System.user_home!()
    Path.expand(Path.join(home, String.trim_leading(rest, "/")))
  end

  def expand_home(path), do: Path.expand(path)

  @doc """
  The command an instance with no `binaryPath` runs: `:claude_command` when set,
  else `claude` on the PATH.
  """
  @spec default_command() :: [String.t()]
  def default_command, do: Application.get_env(:hal_c2, :claude_command) || @default_command

  @doc """
  The `claude` a session spawns. On Windows an npm install puts a launcher script
  (`.cmd`/`.bat`/`.ps1`) on the path, which cannot be spawned directly, so the
  program it points to — `bin/claude.exe`, else `cli.js` under Node — is started
  instead. Anywhere else the command is unchanged.
  """
  @spec resolve_command([String.t()], (String.t() -> boolean)) :: [String.t()]
  def resolve_command(command, exists? \\ &File.regular?/1)

  def resolve_command([exe | rest] = command, exists?) do
    if Application.get_env(:hal_c2, :os_type, :os.type()) |> elem(0) == :win32 and
         String.downcase(Path.extname(exe)) in [".cmd", ".bat", ".ps1"] do
      dir = Path.dirname(exe)

      native =
        Path.join([dir, "node_modules", "@anthropic-ai", "claude-code", "bin", "claude.exe"])

      cli = Path.join([dir, "node_modules", "@anthropic-ai", "claude-code", "cli.js"])

      cond do
        exists?.(native) -> [native | rest]
        exists?.(cli) -> ["node", cli | rest]
        true -> command
      end
    else
      command
    end
  end

  def resolve_command(command, _exists?), do: command

  @doc """
  The launch arguments set on a Claude instance (`launchArgs`), split as a shell
  would, as Codex's are (`HalC2.Codex.Provider.launch_args/1`).
  """
  @spec launch_args(String.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  def launch_args(instance \\ "claudeAgent") do
    args = OptionParser.split(HalC2.Settings.instance_setting(instance, "launchArgs") || "")
    {:ok, apply_route_args(instance, args)}
  rescue
    RuntimeError ->
      {:error, "the launch arguments in settings have a quote that is never closed"}
  end

  @doc """
  `args` as the options Claude reads and the plain words it does not: a lone `--` and
  all after it, which are no settings whatever they look like (upstream #25204).
  """
  @spec split_words([String.t()]) :: {[String.t()], [String.t()]}
  def split_words(args), do: Enum.split_while(args, &(&1 != "--"))

  defp apply_route_args(instance, args) when is_binary(instance) do
    case HalC2.Plugins.ProviderRoutes.get(instance) do
      %{route: route} ->
        # The route's own are options, so they stay before the user's plain words.
        {args, words} = split_words(args)

        (route["prependLaunchArgs"] || []) ++
          args ++ (route["appendLaunchArgs"] || []) ++ words

      nil ->
        args
    end
  end

  defp apply_route_args(_instance, args), do: args

  @doc """
  Whether Claude Code listed `model` on `instance` or the manifest knows it, so
  `launch/3` has its context window; another model's is the one Claude reports.
  """
  @spec known?(String.t() | nil, String.t()) :: boolean
  def known?(model, instance \\ "claudeAgent"), do: spec(model, instance) != nil

  @doc """
  The name Claude Code takes `model` by on `instance`: the row it listed for a catalog
  model that Bedrock or Vertex serves under an id of its own, else `model` as it is.
  """
  @spec cli_name(String.t(), String.t()) :: String.t()
  def cli_name(model, instance \\ "claudeAgent") do
    with false <- custom_alias?(model, instance),
         nil <- listed(model, instance),
         {:exact, entry} <- match_manifest_entry(model),
         name when is_binary(name) <- cloud_name(entry, instance) do
      name <> (List.first(Regex.run(~r/\[[^\]]*\]$/, model) || []) || "")
    else
      _ -> model
    end
  end

  # What the row of a cloud backend is called whose model is `entry`: Bedrock adds a
  # region and a version to the catalog's id (`us.anthropic.claude-opus-4-6-v1`) and
  # Vertex a date (`claude-haiku-4-5@20251001`). Claude Code sent the plain id there
  # runs its default model, without a word, when `availableModels` lacks it (upstream
  # #24695). The `default` row says nothing about which model was picked.
  defp cloud_name(entry, instance) do
    Enum.find_value(reported(instance) || [], fn
      %{"value" => value} = row when is_binary(value) and value not in ["", "default"] ->
        id = unsuffixed(text(row["resolvedModel"]) || value)

        catalog_id =
          id
          |> String.replace(~r/^(?:[a-z-]+\.)?anthropic\./, "")
          |> String.replace(~r/-v\d+(?::\d+)?$/, "")
          |> String.replace(~r/@[^@]*$/, "")

        if catalog_id != id and find(catalog_id)["slug"] == entry["slug"],
          do: unsuffixed(value)

      _ ->
        nil
    end)
  end

  defp unsuffixed(id), do: String.replace(id, ~r/\[[^\]]*\]$/, "")

  @doc """
  Whether `model` is one the user added to `instance` under a name Claude Code takes for
  a model of its own (`opus`). Where Claude Code lists that name, it is the user's only
  behind an endpoint of theirs: Anthropic has no model called just `opus`.
  """
  @spec custom_alias?(term, String.t()) :: boolean
  def custom_alias?(model, instance \\ "claudeAgent")

  def custom_alias?(model, instance) when is_map_key(@alias_env, model) do
    settings = HalC2.Settings.settings()

    added =
      HalC2.Settings.instance_config(settings, instance)["customModels"] ||
        get_in(settings, ["providers", "claudeAgent", "customModels"])

    slugs =
      for custom <- List.wrap(added),
          slug <- [if(is_map(custom), do: custom["slug"], else: custom)],
          is_binary(slug),
          do: String.trim(slug)

    model in slugs and
      (custom_endpoint?(instance) or
         not Enum.any?(reported(instance) || [], &(&1["value"] == model)))
  end

  def custom_alias?(_model, _instance), do: false

  @doc """
  The settings that keep Claude Code from running a model of its own for a custom model
  named like one. They are for `--settings`, whose `env` no settings file overrides.
  """
  @spec alias_settings(term, String.t()) :: map
  def alias_settings(model, instance \\ "claudeAgent") do
    if custom_alias?(model, instance),
      do: %{"env" => %{@alias_env[model] => model}},
      else: %{}
  end

  @doc """
  `settings` for `--settings` with the variables the machine's policy sets on Claude: its
  settings file would otherwise go over the ones in its environment.
  """
  @spec with_policy(map) :: map
  def with_policy(settings) do
    case HalC2.ManagedPolicy.Providers.held_variables("claudeAgent") do
      held when held == %{} -> settings
      held -> Map.update(settings, "env", held, &Map.merge(&1, held))
    end
  end

  @doc """
  The name instance `instance` lists `model` under, for one Claude reports by its full id;
  `model` itself when nothing lists it.
  """
  @spec slug(String.t(), String.t()) :: String.t()
  def slug(model, instance \\ "claudeAgent"), do: (spec(model, instance) || %{})["slug"] || model

  # The slug, capabilities and adapter settings `model` runs with on `instance`: the
  # row Claude Code listed for it, else the manifest's model. A custom model named like
  # one of Claude Code's own has neither.
  defp spec(model, instance) do
    if custom_alias?(model, instance), do: nil, else: known_spec(model, instance)
  end

  defp known_spec(model, instance) do
    case listed(model, instance) do
      nil ->
        name = is_binary(model) && cli_name(model, instance)

        case match_manifest_entry(model) do
          {:exact, _entry} ->
            entry = find(unsuffixed(String.trim(model)), instance)
            profile = manifest_profile(entry)
            adapter = get_in(profile, ["adapter", "claudeCode"]) || %{}

            if suffixed?(model) do
              %{
                "slug" => name,
                "capabilities" => drop_context_window(profile["capabilities"]),
                "adapter" => Map.drop(adapter, ["modelId", "modelSuffixes", "fixedModelSuffix"])
              }
            else
              %{
                "slug" => if(name == model, do: entry["slug"], else: name),
                "capabilities" => profile["capabilities"],
                "adapter" =>
                  if(name == model,
                    do: adapter,
                    else: Map.drop(adapter, ["modelId", "fixedModelSuffix"])
                  )
              }
            end

          {:prefix, entry} ->
            profile = manifest_profile(entry)
            adapter = (get_in(profile, ["adapter", "claudeCode"]) || %{}) |> Map.delete("modelId")

            if suffixed?(model) do
              %{
                "slug" => model,
                "capabilities" => drop_context_window(profile["capabilities"]),
                "adapter" => Map.drop(adapter, ["modelSuffixes", "fixedModelSuffix"])
              }
            else
              %{
                "slug" => model,
                "capabilities" => profile["capabilities"],
                "adapter" => adapter
              }
            end

          nil ->
            nil
        end

      row ->
        Map.put(row, "slug", model)
    end
  end

  # The row Claude Code listed for `model` (by its id or an alias), when it has listed any.
  defp listed(model, instance) when is_binary(model) do
    name = String.downcase(model)

    Enum.find(
      cli_models(reported(instance) || [], endpoint(instance)),
      fn row ->
        Enum.any?([row["slug"] | row["aliases"]], &(String.downcase(&1) == name))
      end
    )
  end

  defp listed(_model, _instance), do: nil

  @doc """
  The message as Claude gets it: ultrathink is asked for in the prompt, except on a
  slash command, which the prefix would turn into prose.
  """
  @spec prompt(String.t(), String.t() | nil) :: String.t()
  def prompt(text, "ultrathink") do
    if text =~ ~r{^\s*/[^\s/]+(\s|$)} or String.starts_with?(String.trim(text), "Ultrathink:"),
      do: text,
      else: "Ultrathink:\n" <> String.trim(text)
  end

  def prompt(text, _effort), do: text

  @doc """
  The provider list's word on a CLI too old for a manifest model: it names the
  model needing the lowest newer version and the version to upgrade to. A CLI
  whose version cannot be read is too old for every gated model (gated models
  are left out while the version is unknown), and is named without a version.
  `nil` when the CLI runs every model in the catalog.
  """
  @spec upgrade_message(String.t()) :: String.t() | nil
  def upgrade_message(version) do
    parsed =
      case Version.parse(version) do
        {:ok, parsed} -> parsed
        :error -> nil
      end

    gated =
      for model <- catalog()["models"],
          min when is_binary(min) <- [get_in(model, ["adapter", "claudeCode", "minVersion"])],
          parsed == nil or Version.compare(parsed, min) == :lt,
          do: {min, model["name"]}

    case Enum.sort_by(gated, fn {min, _} -> Version.parse!(min) end, Version) do
      [{min, name} | _] ->
        label = if parsed, do: "v#{parsed}", else: "the installed version"
        "Claude Code #{label} is too old for #{name}. Upgrade to v#{min} or newer to access it."

      [] ->
        nil
    end
  end

  @doc """
  Why instance `instance`'s CLI cannot run `model`, when the manifest gates the model
  on a newer Claude Code than this one: the message names the version to upgrade to.
  `nil` for a model the CLI listed (it runs it, by definition), one it can run, one
  the manifest does not know, or a CLI whose version cannot be read (which is left to
  refuse the model itself).
  """
  @spec too_old(String.t() | nil, String.t()) :: String.t() | nil
  def too_old(model, instance \\ "claudeAgent") do
    with false <- custom_alias?(model, instance),
         nil <- listed(model, instance),
         %{} = entry <- find(model, instance),
         nil <- cloud_name(entry, instance),
         min when is_binary(min) <- get_in(entry, ["adapter", "claudeCode", "minVersion"]),
         path when is_binary(path) <- executable(instance),
         {:ok, version} <- Version.parse(version(path)),
         :lt <- Version.compare(version, min) do
      "Claude Code v#{version} is too old for #{entry["name"]}. Upgrade to v#{min} or newer to access it."
    else
      _ -> nil
    end
  end

  @doc """
  The command instance `id` runs Claude Code with: its `binaryPath`, else the installed
  `claude` that runs (`HalC2.ProviderCli.command/2`).
  """
  @spec command(String.t()) :: [String.t()]
  def command(id) do
    command = HalC2.Settings.instance_command(id, default_command())
    id |> HalC2.ProviderCli.command(command) |> resolve_command()
  end

  # The instance's `claude` on this machine, or nil when it names nothing.
  defp executable(id) do
    with [executable | _] <- command(id),
         path when is_binary(path) <- HalC2.Executable.find(executable),
         do: HalC2.ProviderCli.target(id, path),
         else: (_ -> nil)
  end

  # The catalog model named by its slug or one of its aliases.
  defp find(model) when is_binary(model) do
    name = String.downcase(model)

    Enum.find(catalog()["models"], fn entry ->
      Enum.any?([entry["slug"] | entry["aliases"] || []], &(String.downcase(&1) == name))
    end)
  end

  defp find(_model), do: nil

  # `find/1`, with a short name (`opus`) naming what instance `instance`'s Claude Code can
  # run for it, as Claude Code's own short names do.
  defp find(model, instance) do
    entry = find(model)

    if entry && bare(model) == short_name(entry),
      do: runnable(entry, cli_version(instance)),
      else: entry
  end

  # `entry`, or the newest model of its family the CLI at `version` can run (the catalog
  # lists each family newest first) when it is too old for it. An unknown version is left
  # to refuse the model itself.
  defp runnable(entry, version) do
    if entry == nil or runs?(entry, version) or Version.parse(version) == :error do
      entry
    else
      family = short_name(entry)
      older = &(short_name(&1) == family and runs?(&1, version))
      Enum.find(catalog()["models"], entry, older)
    end
  end

  # The name of a model's family, by which Claude Code takes its newest: `opus`.
  defp short_name(%{"slug" => slug}) do
    case Regex.run(~r/^claude-([a-z]+)-\d/, slug) do
      [_, family] -> family
      nil -> nil
    end
  end

  defp profile(model) do
    case catalog()["profiles"][model["profile"]] do
      %{"capabilities" => %{"optionDescriptors" => [_ | _] = descriptors} = capabilities} =
          profile ->
        descriptors = ultracode_toggle(descriptors)
        %{profile | "capabilities" => %{capabilities | "optionDescriptors" => descriptors}}

      profile ->
        profile || %{}
    end
  end

  # The manifest names Ultracode as an effort level, which servers before this one read.
  # Claude Code takes it as a setting of its own beside the effort (the Agent SDK's
  # `Settings.ultracode`), so it is offered as a switch (upstream #27034).
  defp ultracode_toggle(descriptors) do
    Enum.flat_map(descriptors, fn
      %{"id" => "effort", "options" => options} = effort ->
        case Enum.split_with(options, &(&1["id"] == "ultracode")) do
          {[], _} ->
            [effort]

          # Ultracode ran at extra high, which a model with it therefore takes.
          {_level, levels} ->
            xhigh = %{"id" => "xhigh", "label" => @effort_labels["xhigh"]}
            levels = if option?(levels, "xhigh"), do: levels, else: levels ++ [xhigh]

            [
              %{effort | "options" => levels},
              %{"id" => "ultracode", "label" => "Ultracode", "type" => "boolean"}
            ]
        end

      descriptor ->
        [descriptor]
    end)
  end

  @doc """
  The option selections `options` as a model with `descriptors` reads them: an effort
  saved as "ultracode", from before Ultracode was a switch, is extra high with Ultracode
  on (upstream #27034). Anything else is as it was.
  """
  @spec saved_options([map], [map] | nil) :: [map]
  def saved_options(options, descriptors) do
    legacy = %{"id" => "effort", "value" => "ultracode"}

    if Enum.any?(options, &match?(^legacy, Map.take(&1, ["id", "value"]))) and
         match?(%{"type" => "boolean"}, descriptor(descriptors || [], "ultracode")) do
      Enum.map(options, fn option ->
        if Map.take(option, ["id", "value"]) == legacy,
          do: %{option | "value" => "xhigh"},
          else: option
      end) ++
        if(option?(options, "ultracode"),
          do: [],
          else: [%{"id" => "ultracode", "value" => true}]
        )
    else
      options
    end
  end

  defp descriptor(descriptors, id), do: Enum.find(descriptors, &(&1["id"] == id))

  # The picked value of a select option, or its default when none of its values is picked.
  defp choice(descriptors, id, options) do
    with %{"type" => "select", "options" => values} <- descriptor(descriptors, id) do
      ids = Enum.map(values, & &1["id"])

      if options[id] in ids,
        do: options[id],
        else: Enum.find_value(values, &(&1["isDefault"] == true && &1["id"]))
    else
      _ -> nil
    end
  end

  # A boolean option the model has, when the user set it.
  defp toggle(descriptors, id, options) do
    if match?(%{"type" => "boolean"}, descriptor(descriptors, id)) and is_boolean(options[id]),
      do: options[id]
  end

  # A model gated on a CLI version is left out while the installed version is unknown.
  defp runs?(model, version) do
    case {get_in(model, ["adapter", "claudeCode", "minVersion"]), Version.parse(version)} do
      {nil, _} -> true
      {min, {:ok, v}} -> Version.compare(v, min) != :lt
      {_, :error} -> false
    end
  end

  @doc "The version of the `claude` instance `instance` runs, or \"unknown\"."
  @spec cli_version(String.t()) :: String.t()
  def cli_version(instance) do
    case executable(instance) do
      nil -> "unknown"
      path -> version(path)
    end
  end

  # Read once per executable, so each instance's binary path has its own. The run
  # has the health check's deadline, so a CLI that hangs cannot hang the list.
  defp version(path) do
    versions = :persistent_term.get({__MODULE__, :version}, %{})

    case versions do
      %{^path => version} ->
        version

      _ ->
        version =
          case probe_version("claudeAgent", path) do
            {:ok, version} -> version
            {:error, _message, version} -> version || "unknown"
          end

        HalC2.PersistentTerm.put({__MODULE__, :version}, Map.put(versions, path, version))
        version
    end
  rescue
    _ -> "unknown"
  end
end
