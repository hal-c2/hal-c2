defmodule HalC2.AgentSandbox do
  @moduledoc """
  The OS sandbox a project's agents run in when its `agentSandbox` setting is on
  (#1970): the provider and everything it starts write only to the thread's checkout,
  the provider's own folders and the thread's temp folder, and reach the network only
  through the MC's egress proxy (`HalC2.AgentSandbox.Proxy`), which lets through the
  provider's API hosts, the git forges, the MC itself and the hosts the project adds.

  `for_turn/1` decides, before a turn starts, whether its provider runs contained and in
  what: `nil` (not contained), `{:ok, spec}`, or `{:error, reason}` when the project wants
  a sandbox this machine cannot make, which fails the turn rather than run it bare.
  `HalC2.Subprocess.start/2` takes the spec as `:contain` and launches the provider
  through `wrap/3`.

  A driver is the OS mechanism, one per platform: `HalC2.AgentSandbox.Bubblewrap` on
  Linux and `HalC2.AgentSandbox.Seatbelt` on macOS. Another tier (a microVM, #1971)
  is another driver with the same two callbacks.
  """

  alias HalC2.AgentSandbox.Proxy

  @typedoc """
  What a contained launch needs: the `driver`, the checkout (`workspace`), the folders
  the provider may write (`writable`) and read (`readable`) beyond the system, those
  inside them that stay read-only (`protected`), the egress proxy's `endpoint`, and a
  `key` that changes whenever any of it does.
  """
  @type spec :: %{
          driver: module,
          provider: String.t(),
          workspace: String.t(),
          writable: [String.t()],
          readable: [String.t()],
          protected: [String.t()],
          hosts: [String.t()],
          endpoint: Proxy.endpoint(),
          mc_port: pos_integer,
          key: String.t()
        }

  @doc "Whether this machine can make the sandbox: `:ok` or `{:error, reason}`."
  @callback check() :: :ok | {:error, String.t()}

  @doc """
  The argv that runs `argv` contained by `spec`, given the program's environment `env`
  (the variables `HalC2.Subprocess` adds to the MC's own).
  """
  @callback wrap(argv :: [String.t()], env :: [{String.t(), String.t()}], spec) :: [String.t()]

  # Hosts every sandboxed agent may reach: the git forges, over HTTPS.
  @forges ~w(github.com *.github.com *.githubusercontent.com gitlab.com *.gitlab.com
             bitbucket.org *.bitbucket.org codeberg.org)

  # The hosts each provider signs in and talks to. A multi-provider agent (OpenCode, Pi)
  # gets the common model APIs; others it is set up for go in the project's list.
  @common_apis ~w(api.openai.com api.anthropic.com generativelanguage.googleapis.com
                  openrouter.ai)
  @provider_hosts %{
    "codex" => ~w(api.openai.com chatgpt.com *.chatgpt.com auth.openai.com),
    "claudeAgent" =>
      ~w(api.anthropic.com *.anthropic.com claude.ai *.claude.ai claude.com *.claude.com),
    "cursor" => ~w(cursor.com *.cursor.com *.cursor.sh),
    "grok" => ~w(x.ai *.x.ai),
    "antigravity" => ~w(*.googleapis.com accounts.google.com oauth2.googleapis.com),
    "opencode" => ~w(opencode.ai *.opencode.ai models.dev) ++ @common_apis,
    "pi" => @common_apis,
    "muse" => ~w(meta.ai *.meta.ai *.facebook.com graph.facebook.com)
  }

  @doc """
  The sandbox `turn` runs in: nil when its project does not ask for one (or its agent
  runs in a review sandbox elsewhere, `turn.sandbox`), `{:ok, spec}`, or `{:error,
  reason}` when this machine cannot make it.
  """
  @spec for_turn(map) :: nil | {:ok, spec} | {:error, String.t()}
  def for_turn(turn) do
    settings = HalC2.Settings.for_project(Map.get(turn, :project_id))

    if settings["agentSandbox"] == true and not Map.get(turn, :sandbox, false) do
      spec(%{
        provider: provider(turn.ids.instance),
        workspace: turn.cwd,
        thread_id: turn.ids.thread,
        extra_hosts: List.wrap(settings["agentSandboxAllowedHosts"])
      })
    end
  end

  @doc """
  Whether this machine can make the sandbox: `{:ok, driver}`, or `{:error, reason}`.
  It runs the driver's check, which for bubblewrap starts `bwrap` once.
  """
  @spec machine() :: {:ok, module} | {:error, String.t()}
  def machine do
    with {:ok, driver} <- driver(), :ok <- driver.check(), do: {:ok, driver}
  end

  @doc """
  What `project`'s row says of its sandbox (`agentSandbox`, put there by `HalC2.Shell`),
  so a client on any machine shows the state of the MC that runs the project's agents:
  `"on"`, and while it is on, the `"driver"` this machine makes it with or the
  `"reason"` it cannot. `machine` is `machine/0`'s answer, or nil until it is known
  (then only `"on"`). `settings` are this MC's.
  """
  @spec state(map, map, nil | {:ok, module} | {:error, String.t()}) :: map
  def state(project, settings, machine) do
    resolved = HalC2.Settings.resolve(settings, project["id"])

    if resolved["agentSandbox"] == true do
      case {workspace_allowed(project["workspaceRoot"]), machine} do
        {{:error, reason}, _} -> %{"on" => true, "reason" => reason}
        {:ok, {:error, reason}} -> %{"on" => true, "reason" => reason}
        {:ok, {:ok, driver}} -> %{"on" => true, "driver" => driver_id(driver)}
        {:ok, nil} -> %{"on" => true}
      end
    else
      %{"on" => false}
    end
  end

  @doc """
  A spec for one launch: `provider` (a driver id such as `"codex"`) in `workspace`, with
  `thread_id`'s temp folder and the project's `extra_hosts`.
  """
  @spec spec(map) :: {:ok, spec} | {:error, String.t()}
  def spec(%{provider: provider, workspace: workspace} = args) do
    with {:ok, driver} <- driver(),
         :ok <- workspace_allowed(workspace),
         :ok <- driver.check(),
         hosts = hosts(provider, Map.get(args, :extra_hosts, [])),
         {:ok, endpoint} <- Proxy.listen(hosts) do
      git = HalC2.AgentSandbox.Paths.git(workspace)

      spec = %{
        driver: driver,
        provider: provider,
        workspace: Path.expand(workspace),
        writable: Enum.reject([thread_dir(args[:thread_id]) | git.writable], &is_nil/1),
        readable: HalC2.AgentSandbox.Paths.readable(),
        protected: git.protected,
        hosts: hosts,
        endpoint: endpoint,
        mc_port: HalC2.Web.port()
      }

      {:ok, Map.put(spec, :key, key(spec))}
    end
  end

  @doc """
  The argv and environment that launch `argv` (with the variables `env`) inside `spec`.
  """
  @spec wrap([String.t()], [{String.t(), String.t()}], spec) ::
          {[String.t()], [{String.t(), String.t()}]}
  def wrap(argv, env, spec) do
    env = env(env, spec)
    {spec.driver.wrap(argv, env, spec), env}
  end

  @doc """
  The variables a contained program gets in place of `env`: the proxy's, through the
  usual variables (Node reads them only when told to), and a private temp folder where
  `env`'s is hidden.
  """
  @spec env([{String.t(), String.t()}], spec) :: [{String.t(), String.t()}]
  def env(env, spec) do
    env = Enum.map(env, fn {name, value} -> {to_string(name), value} end)
    proxy = "http://127.0.0.1:#{spec.driver.proxy_port(spec)}"

    added =
      for(
        name <- ~w(HTTPS_PROXY HTTP_PROXY ALL_PROXY https_proxy http_proxy all_proxy),
        do: {name, proxy}
      ) ++
        [
          {"NO_PROXY", "127.0.0.1,localhost"},
          {"no_proxy", "127.0.0.1,localhost"},
          {"NODE_USE_ENV_PROXY", "1"}
        ]

    names = MapSet.new(added, &elem(&1, 0))

    env
    |> Enum.reject(fn {name, _} -> MapSet.member?(names, name) end)
    |> Enum.concat(added)
    |> private_tmp(spec)
  end

  # A temp folder the sandbox hides (one under the home folder, say) would leave the
  # agent nowhere to write: the private /tmp takes its place.
  defp private_tmp(env, spec) do
    lookup = lookup(env)
    writable = [spec.workspace | spec.writable] ++ provider_dirs(spec.provider, lookup)

    Enum.reduce(~w(TMPDIR TMP TEMP CLAUDE_CODE_TMPDIR), env, fn name, env ->
      case lookup.(name) do
        nil ->
          env

        dir ->
          if Enum.any?(writable, &within?(dir, &1)),
            do: env,
            else: List.keystore(env, name, 0, {name, "/tmp"})
      end
    end)
  end

  @doc """
  The folders `provider` keeps its sign-in, settings and sessions in, which it must be
  able to write, from its environment `env` (the launch's variables over the MC's).
  """
  @spec provider_dirs(String.t(), (String.t() -> String.t() | nil)) :: [String.t()]
  def provider_dirs(provider, lookup) do
    home = lookup.("HOME") || HalC2.Paths.user_home()
    at = &Path.join(home, &1)
    xdg = fn var, default, name -> Path.join(lookup.(var) || at.(default), name) end

    case provider do
      "codex" ->
        [lookup.("CODEX_HOME") || at.(".codex")]

      "claudeAgent" ->
        [lookup.("CLAUDE_CONFIG_DIR") || at.(".claude"), at.(".claude.json")]

      "cursor" ->
        [at.(".cursor"), xdg.("XDG_CONFIG_HOME", ".config", "cursor")]

      "grok" ->
        [lookup.("GROK_HOME") || at.(".grok")]

      # Its Google profile is the MC's (`HalC2.Acp.Antigravity.profile/1`), named by
      # GEMINI_HOME.
      "antigravity" ->
        [lookup.("GEMINI_HOME"), Path.join(lookup.("GEMINI_CLI_HOME") || home, ".gemini")]

      "opencode" ->
        [
          xdg.("XDG_DATA_HOME", ".local/share", "opencode"),
          xdg.("XDG_CONFIG_HOME", ".config", "opencode"),
          xdg.("XDG_CACHE_HOME", ".cache", "opencode"),
          xdg.("XDG_STATE_HOME", ".local/state", "opencode")
        ]

      "pi" ->
        [lookup.("PI_CODING_AGENT_DIR") || at.(".pi")]

      "muse" ->
        [at.(".muse"), xdg.("XDG_CONFIG_HOME", ".config", "muse")]

      # An agent from the ACP registry: nothing is known about it, so it keeps only its
      # checkout. What it needs goes in through the project's settings (a follow-up).
      _ ->
        []
    end
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&Path.expand/1)
    |> Enum.reject(&unsafe_writable?(&1, home))
  end

  # Never the home folder, anything above it, or the MC's own folders, but for the
  # provider profiles the MC keeps for its agents.
  defp unsafe_writable?(path, home) do
    profiles = Path.join(HalC2.Paths.data_dir(), "providers")

    within?(home, path) or
      Enum.any?(Map.values(HalC2.Paths.dirs()), &within?(&1, path)) or
      (Enum.any?(Map.values(HalC2.Paths.dirs()), &within?(path, &1)) and
         not (within?(path, profiles) and path != profiles))
  end

  @doc "The hosts `provider` may reach, with the forges, the MC and `extra` (the project's)."
  @spec hosts(String.t(), [String.t()]) :: [String.t()]
  def hosts(provider, extra) do
    mc = ["127.0.0.1:#{HalC2.Web.port()}", "localhost:#{HalC2.Web.port()}"]

    extra = for entry <- extra, {:ok, pattern} <- [host_pattern(entry)], do: pattern

    (Map.get(@provider_hosts, provider, []) ++ @forges ++ mc ++ extra)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  An allowed-hosts entry as the proxy matches it, from what a user may type or paste:
  `{:ok, pattern}`, a bare `host` or `*.domain` with any `:port` kept and a URL's scheme,
  user, path, query and fragment dropped; `:blank`; or `{:error, reason}` when it names
  no host.
  """
  @spec host_pattern(term) :: {:ok, String.t()} | :blank | {:error, String.t()}
  def host_pattern(entry) when is_binary(entry) do
    authority =
      entry
      |> String.trim()
      |> String.downcase()
      |> String.replace(~r{\A[a-z][a-z0-9+.-]*://}, "")
      |> String.split(["/", "?", "#"], parts: 2)
      |> hd()
      |> String.split("@")
      |> List.last()

    {host, port} =
      case Regex.run(~r/\A(.*):(\d{1,5})\z/, authority) do
        [_, host, port] -> {host, String.to_integer(port)}
        nil -> {authority, nil}
      end

    host = String.trim_trailing(host, ".")

    cond do
      String.trim(entry) == "" ->
        :blank

      (port != nil and port not in 1..65_535) or
          not (host =~ ~r/\A(\*\.)?[a-z0-9_-]+(\.[a-z0-9_-]+)*\z/) ->
        {:error,
         "#{inspect(String.trim(entry))} is not a host the agent sandbox can allow: " <>
           "write a name such as example.com, *.example.com or example.com:8443."}

      port ->
        {:ok, "#{host}:#{port}"}

      true ->
        {:ok, host}
    end
  end

  def host_pattern(entry),
    do:
      {:error,
       "#{inspect(entry)} is not a host the agent sandbox can allow: write a name such as example.com."}

  @doc "A variable from `env` (a launch's own), else from the MC's environment."
  @spec lookup([{String.t(), String.t()}]) :: (String.t() -> String.t() | nil)
  def lookup(env) do
    given = Map.new(env, fn {name, value} -> {to_string(name), value} end)

    fn name ->
      case Map.fetch(given, name) do
        {:ok, value} when value not in [nil, ""] -> value
        {:ok, _blank} -> nil
        :error -> System.get_env(name)
      end
    end
  end

  @doc "Whether `path` is `dir` or inside it."
  @spec within?(String.t(), String.t()) :: boolean
  def within?(path, dir) do
    path = Path.expand(path)
    dir = Path.expand(dir)
    path == dir or String.starts_with?(path, String.trim_trailing(dir, "/") <> "/")
  end

  # The driver of this OS.
  defp driver do
    case Application.get_env(:hal_c2, :os_type, :os.type()) do
      {:unix, :linux} -> {:ok, HalC2.AgentSandbox.Bubblewrap}
      {:unix, :darwin} -> {:ok, HalC2.AgentSandbox.Seatbelt}
      {:win32, _} -> {:error, "The agent sandbox is not supported on Windows yet."}
      other -> {:error, "The agent sandbox does not support this system (#{inspect(other)})."}
    end
  end

  # A checkout that is the whole system or holds the home folder would leave nothing
  # contained.
  defp workspace_allowed(nil), do: :ok

  defp workspace_allowed(workspace) do
    home = HalC2.Paths.user_home()

    if within?(home, workspace) or Path.expand(workspace) == "/",
      do:
        {:error,
         "The agent sandbox cannot contain a project rooted at #{workspace}: it holds your home folder."},
      else: :ok
  end

  # The id clients see: "bubblewrap", "seatbelt".
  defp driver_id(driver), do: driver |> Module.split() |> List.last() |> String.downcase()

  defp thread_dir(nil), do: nil
  defp thread_dir(thread_id), do: HalC2.Scratch.thread_dir(thread_id)

  defp key(spec) do
    spec
    |> Map.take([
      :driver,
      :provider,
      :workspace,
      :writable,
      :readable,
      :protected,
      :hosts,
      :endpoint
    ])
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  # The driver id the provider instance runs on, which names its folders and hosts.
  defp provider("claudeAgent"), do: "claudeAgent"

  defp provider(instance) do
    cond do
      driver = HalC2.Acp.driver(instance) -> driver
      HalC2.Settings.known_instance?(instance, "claudeAgent") -> "claudeAgent"
      true -> "codex"
    end
  end
end
