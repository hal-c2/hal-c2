defmodule HalC2.Plugins.Bundled do
  @moduledoc """
  What ships with the MC: the provider adapters Codex, Claude, Grok and the ACP
  agents (the built-in ones that have no package of their own yet, and those
  added from the ACP registry) as modules, and the plugin packages under the
  repository's `plugins/` that `priv/bundled-plugins.txt` lists — Grok's
  package among them, replacing its module here under the same id. They are
  plugins like any other (`HalC2.Plugins`), except that the modules are on
  until the user turns them off, a package is on by default only when its
  manifest says so (`defaultEnabled`), neither can be removed, and a plugin
  file or package with the same id replaces one (how a bundled plugin is
  updated without a new MC version; removing the replacement brings the
  bundled one back).

  Each provider declares the settings its instances need in its manifest's
  `provider.instance_settings` (`HalC2.Plugins.ProviderSettings`), which is
  what clients build the Providers form from and what the MC checks a saved
  instance against. The ACP adapter serves several drivers until each has a
  package of its own, so it declares theirs under
  `provider.instance_settings_by_driver`; moving a driver to a package means
  deleting its entry there and declaring the same fields in its package.

  The module list is the `:bundled_plugins` application setting and the package
  list the `:bundled_packages` one, so an MC can start with none of either.
  """

  @list Path.expand("../../../priv/bundled-plugins.txt", __DIR__)
  @external_resource @list
  @packages (if File.exists?(@list) do
               @list
               |> File.read!()
               |> String.split(["\n", "\r"], trim: true)
               |> Enum.map(&String.trim/1)
               |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
             else
               []
             end)
  # A checkout's bundled packages, when the release's priv/ has none staged.
  @checkout Path.expand("../../../../../plugins", __DIR__)

  @doc "The bundled plugin modules."
  def modules,
    do:
      Application.get_env(:hal_c2, :bundled_plugins, [
        __MODULE__.Codex,
        __MODULE__.Claude,
        __MODULE__.Grok,
        __MODULE__.Cursor,
        __MODULE__.Acp
      ])

  @doc """
  The ACP agents with a package of their own (`HalC2.Plugins.Bundled.AcpAgent`),
  whatever `modules/0` holds: each is served by its own plugin or, with that
  off or absent, by nothing, never by the shared ACP adapter.
  """
  def agents, do: [__MODULE__.Grok, __MODULE__.Cursor]

  @doc "The ids of the bundled plugin packages, from `priv/bundled-plugins.txt`."
  def packages, do: Application.get_env(:hal_c2, :bundled_packages, @packages)

  @doc """
  The directory of each bundled package that is there: the root the
  `:bundled_packages_dir` application setting names (tests), then the release's
  `priv/bundled-plugins/<id>` (staged from the repository's `plugins/<id>`),
  then a checkout's `plugins/<id>`. One that is nowhere is left out, so a
  release built without its packages says nothing about them.
  """
  def package_dirs do
    for id <- packages(), dir = package_dir(id), do: dir
  end

  defp package_dir(id) do
    candidates =
      case Application.get_env(:hal_c2, :bundled_packages_dir) do
        root when is_binary(root) -> [Path.join(root, id)]
        _ -> []
      end ++
        [
          Application.app_dir(:hal_c2, Path.join(["priv", "bundled-plugins", id])),
          Path.join(@checkout, id)
        ]

    Enum.find(candidates, &File.exists?(Path.join(&1, "plugin.json")))
  end

  @doc false
  def manifest(id, name, driver, capabilities, opts \\ []) do
    %{
      id: id,
      name: name,
      version: HalC2.Upgrade.version(),
      api_version: HalC2.Plugins.api_version(),
      settings: [],
      provider: %{
        driver: driver,
        name: name,
        capabilities: capabilities,
        default_enabled: Keyword.get(opts, :default_enabled, true),
        instance_settings: Keyword.get(opts, :instance_settings, []),
        instance_settings_by_driver: Keyword.get(opts, :instance_settings_by_driver, %{})
      }
    }
  end

  # The fields most drivers share, in the words their forms have always used.
  @doc false
  def binary_path(description, placeholder, order) do
    %{
      key: "binaryPath",
      label: "Binary path",
      type: "text",
      description: description,
      placeholder: placeholder,
      clear_when_empty: "omit",
      order: order,
      exec: true
    }
  end

  @doc false
  def hidden(key, type \\ "object") do
    %{key: key, label: key, type: type, hidden: true}
  end

  # A bundled package's `plugin.json` as its stand-in module's manifest
  # (`HalC2.Plugins.Bundled.AcpAgent`): versioned with the MC, as every bundled
  # module is, and declaring what the package declares.
  @doc false
  def package_manifest(json) do
    %{
      id: json["id"],
      name: json["name"],
      version: HalC2.Upgrade.version(),
      api_version: HalC2.Plugins.api_version(),
      settings: [],
      provider: HalC2.Plugins.Package.provider_manifest(json["provider"])
    }
  end
end

defmodule HalC2.Plugins.Bundled.Codex do
  @moduledoc """
  Codex (`codex app-server`) as a bundled provider plugin.

  It does not implement `await_background/3` (`hal_c2_background_wait` answers
  unsupported), so its background commands and monitors never hold a thread
  Working or block settlement; only its subagents do. The work still counts
  in `runningBackgroundTasks` for idle release and recovery.
  """
  @behaviour HalC2.Plugins.ProviderAdapter
  alias HalC2.Codex.ThreadRuntime
  alias HalC2.Plugins.Bundled

  @impl true
  def manifest,
    do:
      Bundled.manifest(
        "codex",
        "Codex",
        "codex",
        ~w(interrupt active_steering fork rollback approvals plan_updates model_switching interaction_mode text_generation usage_limits)a,
        instance_settings: [
          Bundled.binary_path("Path to the Codex binary used by this instance.", "codex", 0),
          %{
            key: "homePath",
            label: "CODEX_HOME path",
            type: "text",
            description: "Custom Codex home and config directory.",
            placeholder: "~/.codex",
            clear_when_empty: "omit",
            order: 1
          },
          %{
            key: "shadowHomePath",
            label: "Shadow home path",
            type: "text",
            description:
              "Account-specific Codex home. Keeps auth.json separate while sharing state from CODEX_HOME.",
            placeholder: "~/.codex-hal-c2/personal",
            clear_when_empty: "omit",
            order: 2
          },
          %{
            key: "launchArgs",
            label: "Launch arguments",
            type: "text",
            description: "Additional CLI arguments passed to codex app-server on session start.",
            clear_when_empty: "omit",
            order: 3
          },
          Bundled.hidden("enabled", "boolean"),
          %{
            key: "setupMode",
            label: "setupMode",
            type: "choice",
            hidden: true,
            options: [
              %{"value" => "managed", "label" => "Managed"},
              %{"value" => "existing", "label" => "Existing"}
            ]
          },
          Bundled.hidden("customModels")
        ]
      )

  @impl true
  defdelegate start_turn(thread_id, turn), to: ThreadRuntime
  @impl true
  defdelegate interrupt(thread_id, run_id), to: ThreadRuntime
  @impl true
  defdelegate steer(thread_id, run_id, text), to: ThreadRuntime
  @impl true
  defdelegate respond(thread_id, request_id, response), to: ThreadRuntime
  @impl true
  defdelegate rollback(thread_id, plan), to: ThreadRuntime

  @impl true
  def providers(_settings),
    do:
      for(
        entry <- HalC2.Codex.Provider.entries(),
        do: HalC2.ProviderUsageLimits.put(entry)
      )
end

defmodule HalC2.Plugins.Bundled.Claude do
  @moduledoc "Claude (the Claude Agent SDK) as a bundled provider plugin."
  @behaviour HalC2.Plugins.ProviderAdapter
  alias HalC2.Claude.ThreadRuntime
  alias HalC2.Plugins.Bundled

  @impl true
  def manifest,
    do:
      Bundled.manifest(
        "claude",
        "Claude",
        "claudeAgent",
        ~w(interrupt active_steering fork rollback approvals plan_updates model_switching interaction_mode text_generation usage_limits)a,
        instance_settings: [
          Bundled.binary_path("Path to the Claude binary used by this instance.", "claude", 0),
          %{
            key: "homePath",
            label: "CLAUDE_CONFIG_DIR path",
            type: "text",
            description:
              "Custom Claude home and config directory. Keeps .claude.json and .claude separate.",
            placeholder: "~/.claude",
            clear_when_empty: "omit",
            order: 1
          },
          %{
            key: "autoCompactWindow",
            label: "Auto-compact after",
            type: "text",
            description:
              "Compact after 100,000 to 1,000,000 tokens. Leave empty to use Claude's default.",
            placeholder: "e.g. 300000",
            clear_when_empty: "omit",
            pattern: "^(?:|[1-9][0-9]{5}|1000000)$",
            order: 2
          },
          %{
            key: "launchArgs",
            label: "Launch arguments",
            type: "text",
            description: "Additional CLI arguments passed on session start.",
            placeholder: "e.g. --chrome",
            clear_when_empty: "omit",
            order: 3
          },
          Bundled.hidden("enabled", "boolean"),
          Bundled.hidden("customModels")
        ]
      )

  @impl true
  defdelegate start_turn(thread_id, turn), to: ThreadRuntime
  @impl true
  defdelegate interrupt(thread_id, run_id), to: ThreadRuntime
  @impl true
  defdelegate steer(thread_id, run_id, text), to: ThreadRuntime
  @impl true
  defdelegate respond(thread_id, request_id, response), to: ThreadRuntime
  @impl true
  defdelegate rollback(thread_id, plan), to: ThreadRuntime
  @impl true
  defdelegate await_background(thread_id, task_ids, awaited), to: ThreadRuntime

  @impl true
  def providers(_settings),
    do:
      for(
        entry <- HalC2.Claude.Provider.entries(),
        do: HalC2.ProviderUsageLimits.put(entry)
      )
end

defmodule HalC2.Plugins.Bundled.AcpAgent do
  @moduledoc """
  The stand-in for an ACP agent's bundled package (`plugins/<id>`, listed in
  `priv/bundled-plugins.txt`): the same id, manifest and adapter, so the agent
  is offered wherever the package is not staged, and a staged package replaces
  it under the same id, as a plugin file replaces a bundled one. The manifest
  is the package's own `plugin.json`, read when the MC is built, so the fields
  are declared once.

  The engine that runs the agent stays in core (`runtime`: `HalC2.Acp`, or
  Pi's and Muse's own protocols), and the orchestration runs a bundled ACP
  agent's turns on it directly (`HalC2.Orchestration.runtime/1`). The plugin
  is what offers the agent: with it off or absent, the agent's provider is not
  listed and its threads refuse a new turn naming it.

  It does not implement `await_background/3` (`hal_c2_background_wait` answers
  unsupported for every ACP agent), so their background commands and monitors
  never hold a thread Working or block settlement; only their subagents do.
  The work still counts in `runningBackgroundTasks` for idle release and
  recovery.

      use HalC2.Plugins.Bundled.AcpAgent, id: "cursor", runtime: HalC2.Acp.ThreadRuntime
  """

  defmacro __using__(opts) do
    id = Keyword.fetch!(opts, :id)
    runtime = Keyword.fetch!(opts, :runtime)

    quote bind_quoted: [id: id, runtime: runtime] do
      @behaviour HalC2.Plugins.ProviderAdapter

      @package_json Path.expand("../../../../../plugins/#{id}/plugin.json", __DIR__)
      @external_resource @package_json
      @package @package_json |> File.read!() |> JSON.decode!()
      @driver @package["provider"]["driver"]
      @runtime runtime

      @impl true
      def manifest, do: HalC2.Plugins.Bundled.package_manifest(@package)

      @impl true
      def start_turn(thread_id, turn), do: @runtime.start_turn(thread_id, turn)
      @impl true
      def interrupt(thread_id, run_id), do: @runtime.interrupt(thread_id, run_id)
      @impl true
      def steer(thread_id, run_id, text), do: @runtime.steer(thread_id, run_id, text)
      @impl true
      def respond(thread_id, request_id, response),
        do: @runtime.respond(thread_id, request_id, response)

      @impl true
      def rollback(thread_id, plan), do: @runtime.rollback(thread_id, plan)

      @impl true
      def providers(_settings), do: HalC2.Acp.entries_for(@driver)
    end
  end
end

defmodule HalC2.Plugins.Bundled.Grok do
  @moduledoc "Grok's stand-in for its package `plugins/grok` (`HalC2.Plugins.Bundled.AcpAgent`)."
  use HalC2.Plugins.Bundled.AcpAgent, id: "grok", runtime: HalC2.Acp.ThreadRuntime
end

defmodule HalC2.Plugins.Bundled.Cursor do
  @moduledoc "Cursor's stand-in for its package `plugins/cursor` (`HalC2.Plugins.Bundled.AcpAgent`)."
  use HalC2.Plugins.Bundled.AcpAgent, id: "cursor", runtime: HalC2.Acp.ThreadRuntime
end

defmodule HalC2.Plugins.Bundled.Acp do
  @moduledoc """
  The ACP agents with no package of their own yet (`HalC2.Acp`). One with a
  package (`HalC2.Plugins.Bundled.AcpAgent`) is offered by it, not from here.

  It does not implement `await_background/3` (`hal_c2_background_wait` answers
  unsupported for every ACP agent), so their background commands and monitors
  never hold a thread Working or block settlement; only their subagents do.
  The work still counts in `runningBackgroundTasks` for idle release and
  recovery.
  """
  @behaviour HalC2.Plugins.ProviderAdapter
  alias HalC2.Acp.ThreadRuntime
  alias HalC2.Plugins.Bundled

  @impl true
  def manifest,
    do:
      Bundled.manifest(
        "acp",
        "ACP agents",
        "acp",
        ~w(interrupt rollback approvals plan_updates model_switching interaction_mode native_sessions sign_in)a,
        instance_settings_by_driver: %{
          # Each of these moves into its driver's own package in wave 2 of the
          # plugin moves; until then the fields live here, with their driver.
          "antigravity" => [
            %{
              key: "authMethod",
              label: "Sign-in method",
              type: "choice",
              description:
                "Google accounts use your subscription; API keys and Agent Platform bill usage.",
              options: [
                %{"value" => "oauth-personal", "label" => "Google account"},
                %{"value" => "oauth-business", "label" => "Gemini Enterprise"},
                %{"value" => "gemini-api-key", "label" => "Gemini API key"},
                %{"value" => "agent-platform", "label" => "Agent Platform (Vertex AI)"}
              ],
              default: "oauth-personal",
              clear_when_empty: "omit",
              order: 0
            },
            %{
              key: "apiKey",
              label: "API key",
              type: "secret",
              description: "Gemini or Vertex AI express key. Stored in plain text.",
              placeholder: "Optional",
              clear_when_empty: "omit",
              order: 1
            },
            %{
              key: "gcpProject",
              label: "GCP project",
              type: "text",
              description:
                "Required for Gemini Enterprise. Agent Platform uses it when no API key is set.",
              placeholder: "my-project-id",
              clear_when_empty: "omit",
              order: 2
            },
            %{
              key: "gcpLocation",
              label: "GCP location",
              type: "text",
              description: "Region for Gemini Enterprise or Agent Platform.",
              placeholder: "us-central1",
              clear_when_empty: "omit",
              order: 3
            },
            %{
              Bundled.binary_path(
                "Custom ACP executable. Leave empty to select automatically.",
                "Automatic",
                4
              )
              | clear_when_empty: "persist"
            },
            Bundled.hidden("enabled", "boolean"),
            Bundled.hidden("customModels")
          ],
          "pi" => [
            Bundled.binary_path("Path to the Pi coding agent binary.", "pi", 0),
            %{
              key: "launchArgs",
              label: "Launch arguments",
              type: "text",
              description: "Additional CLI arguments passed to pi --mode rpc on session start.",
              clear_when_empty: "omit",
              order: 1
            },
            Bundled.hidden("enabled", "boolean"),
            Bundled.hidden("customModels")
          ],
          "muse" => [
            Bundled.binary_path(
              "Path to the Muse Code binary on this environment. Sign in with `muse login` on that host.",
              "muse",
              0
            ),
            Bundled.hidden("enabled", "boolean"),
            Bundled.hidden("customModels")
          ],
          "opencode" => [
            Bundled.binary_path("Path to the OpenCode binary.", "opencode", 0),
            %{
              key: "serverUrl",
              label: "Server URL",
              type: "text",
              description: "Leave blank to let HAL-C2 spawn the server when needed.",
              placeholder: "http://127.0.0.1:4096",
              clear_when_empty: "omit",
              order: 1
            },
            %{
              key: "serverPassword",
              label: "Server password",
              type: "secret",
              description: "Kept in the secret store, never in the settings file.",
              placeholder: "Optional",
              clear_when_empty: "omit",
              order: 2
            },
            Bundled.hidden("enabled", "boolean"),
            Bundled.hidden("customModels")
          ],
          "acpRegistry" => [
            %{
              key: "agentId",
              label: "Registry agent ID",
              type: "text",
              description:
                "Agent identifier from the official ACP Registry, for example 'devin'.",
              placeholder: "devin",
              clear_when_empty: "persist",
              order: 0
            },
            %{
              key: "commandPath",
              label: "Executable override",
              type: "text",
              description:
                "Optional local executable to use instead of installing the registry distribution. Registry arguments and environment are still applied.",
              placeholder: "Registry default",
              clear_when_empty: "omit",
              order: 1
            },
            %{
              key: "authMethodId",
              label: "Authentication method",
              type: "text",
              description:
                "Optional ACP authentication method ID. By default, the first agent-managed method is selected.",
              placeholder: "auto",
              clear_when_empty: "omit",
              order: 2
            },
            %{
              key: "distribution",
              label: "distribution",
              type: "choice",
              hidden: true,
              options: [
                %{"value" => "auto", "label" => "auto"},
                %{"value" => "binary", "label" => "binary"},
                %{"value" => "npx", "label" => "npx"},
                %{"value" => "uvx", "label" => "uvx"}
              ]
            },
            Bundled.hidden("enabled", "boolean"),
            Bundled.hidden("customModels")
          ]
        }
      )

  @impl true
  defdelegate start_turn(thread_id, turn), to: ThreadRuntime
  @impl true
  defdelegate interrupt(thread_id, run_id), to: ThreadRuntime
  @impl true
  defdelegate steer(thread_id, run_id, text), to: ThreadRuntime
  @impl true
  defdelegate respond(thread_id, request_id, response), to: ThreadRuntime
  @impl true
  defdelegate rollback(thread_id, plan), to: ThreadRuntime

  @impl true
  def providers(_settings) do
    own = for module <- Bundled.agents(), do: module.manifest()[:provider][:driver]
    Enum.reject(HalC2.Acp.entries(), &(&1["driver"] in own))
  end
end
