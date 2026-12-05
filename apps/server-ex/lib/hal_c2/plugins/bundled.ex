defmodule HalC2.Plugins.Bundled do
  @moduledoc """
  What ships with the MC: the provider adapters Codex, Claude, and the ACP agents
  (the built-in ones and those added from the ACP registry) as modules, and the
  plugin packages under the repository's `plugins/` that `priv/bundled-plugins.txt`
  lists. They are plugins like any other (`HalC2.Plugins`), except that the modules
  are on until the user turns them off, a package is on by default only when its
  manifest says so (`defaultEnabled`), neither can be removed, and a plugin file
  or package with the same id replaces one (how a bundled plugin is updated
  without a new MC version; removing the replacement brings the bundled one back).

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
        __MODULE__.Acp
      ])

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
  def manifest(id, name, driver, capabilities) do
    %{
      id: id,
      name: name,
      version: HalC2.Upgrade.version(),
      api_version: HalC2.Plugins.api_version(),
      settings: [],
      provider: %{driver: driver, name: name, capabilities: capabilities}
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

  @impl true
  def manifest,
    do:
      HalC2.Plugins.Bundled.manifest(
        "codex",
        "Codex",
        "codex",
        ~w(interrupt active_steering fork rollback approvals plan_updates model_switching interaction_mode text_generation usage_limits)a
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

  @impl true
  def manifest,
    do:
      HalC2.Plugins.Bundled.manifest(
        "claude",
        "Claude",
        "claudeAgent",
        ~w(interrupt active_steering fork rollback approvals plan_updates model_switching interaction_mode text_generation usage_limits)a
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

defmodule HalC2.Plugins.Bundled.Acp do
  @moduledoc """
  Every ACP agent (`HalC2.Acp`): the built-in ones and those added from the ACP
  registry, which need no plugin of their own.

  It does not implement `await_background/3` (`hal_c2_background_wait` answers
  unsupported for Grok, Cursor, OpenCode, Antigravity and every other ACP
  agent), so their background commands and monitors never hold a thread
  Working or block settlement; only their subagents do. The work still counts
  in `runningBackgroundTasks` for idle release and recovery.
  """
  @behaviour HalC2.Plugins.ProviderAdapter
  alias HalC2.Acp.ThreadRuntime

  @impl true
  def manifest,
    do:
      HalC2.Plugins.Bundled.manifest(
        "acp",
        "ACP agents",
        "acp",
        ~w(interrupt rollback approvals plan_updates model_switching interaction_mode native_sessions sign_in)a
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
  def providers(_settings), do: HalC2.Acp.entries()
end
