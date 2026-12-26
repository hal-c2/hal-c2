defmodule HalC2.AgentSandbox do
  @moduledoc """
  The containment a project's agents run in (#1970, #1971): `off`, the `os`
  sandbox, or a `microvm`. Contained providers write only to the thread's
  checkout, their own folders and the thread's temp folder, and reach the network
  only through the MC's egress proxy (`HalC2.AgentSandbox.Proxy`).

  `for_turn/1` returns nil, `{:ok, spec}`, or `{:error, reason}` before a turn;
  a machine that cannot make the selected tier fails instead of running bare.
  `outside_turn/3` answers the same for an agent the MC starts in a project's folder
  without a turn: to list or move its sessions, read its skills, or write a commit
  message. A health check, a sign-in or sign-out, an image and a title written in an
  empty folder belong to no project: they start in a folder of the MC's own or the temp
  folder, away from any project's configuration, and are not contained.
  `review_spec/1` builds a hardened containment spec for untrusted code reviews
  (`HalC2.ReviewSandbox`): no git forges on egress, no SSH agent, read-only shared
  bare clone, and stripped forge/SSH variables.
  `git_spec/1` contains the MC's own git in a project's folder (`HalC2.Git.Contained`).
  `HalC2.Subprocess.start/2` takes the spec as `:contain` and launches through
  `wrap/3`, preserving provider stdio and durable sessions.

  Drivers implement the same two callbacks: Bubblewrap and Seatbelt for the OS
  tier, Cloud Hypervisor on KVM for the Linux microVM tier.
  """

  alias HalC2.AgentSandbox.{Carried, Proxy}

  @typedoc """
  What a contained launch needs: the `driver`, the checkout (`workspace`), the folders
  the provider may write (`writable`) and read (`readable`) beyond the system, those
  inside them that stay read-only (`protected`), the egress proxy's `endpoint` (the
  `thread_id`'s own listener, when the launch is a thread's; nil for no network), and a
  `key` that changes whenever any of it does.
  """
  @type spec :: %{
          required(:driver) => module,
          required(:tier) => String.t(),
          required(:provider) => String.t(),
          required(:workspace) => String.t(),
          required(:writable) => [String.t()],
          required(:readable) => [String.t()],
          required(:protected) => [String.t()],
          required(:no_delete) => [String.t()],
          required(:hosts) => [String.t()],
          required(:endpoint) => Proxy.endpoint() | nil,
          required(:thread_id) => String.t() | nil,
          required(:mc_port) => pos_integer | nil,
          required(:key) => String.t(),
          optional(:dir) => String.t(),
          optional(:programs) => [String.t()],
          optional(:review) => boolean,
          optional(:ssh) => boolean
        }

  @doc "Whether this machine can make the sandbox: `:ok` or `{:error, reason}`."
  @callback check() :: :ok | {:error, String.t()}

  @doc """
  The argv that runs `argv` contained by `spec`, given the program's environment `env`
  (the variables `HalC2.Subprocess` adds to the MC's own).
  """
  @callback wrap(argv :: [String.t()], env :: [{String.t(), String.t()}], spec) :: [String.t()]

  @doc """
  The argv that runs `argv` in `dir` as the user, but able to write only to `writable`.
  """
  @callback guard(argv :: [String.t()], writable :: [String.t()], dir :: String.t()) ::
              [String.t()]

  # A microVM has none: the MC's own git always takes the OS sandbox (`git_spec/1`).
  @optional_callbacks guard: 3

  @doc """
  The `ProxyCommand` that carries ssh's connection to `%h:%p` through the egress proxy
  inside the sandbox, or nil when the sandbox has no way to (git then needs HTTPS remotes).
  """
  @callback ssh_proxy(spec) :: String.t() | nil

  # Hosts every sandboxed agent may reach: the git forges, over HTTPS and SSH. The
  # forges' SSH-over-443 hosts (ssh.github.com, altssh.gitlab.com, altssh.bitbucket.org)
  # are covered by their wildcards.
  @forges ~w(github.com *.github.com *.githubusercontent.com gitlab.com *.gitlab.com
             bitbucket.org *.bitbucket.org codeberg.org
             github.com:22 gitlab.com:22 bitbucket.org:22 codeberg.org:22)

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
    "muse" => ~w(meta.ai *.meta.ai *.facebook.com graph.facebook.com),
    "acpRegistry" => @common_apis
  }

  # Host-side forge/SSH/provider credentials and base URLs stripped from untrusted
  # code-review sandboxes so only the ephemeral per-review CLIProxyAPI gateway token
  # and isolated review home enter the sandbox.
  @review_unset_env ~w(
    SSH_AUTH_SOCK SSH_AGENT_PID GIT_SSH_COMMAND GIT_SSH GIT_ASKPASS SSH_ASKPASS
    GH_TOKEN GITHUB_TOKEN FORGEJO_TOKEN GITLAB_TOKEN
    ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL
    OPENAI_API_KEY OPENAI_BASE_URL OPENAI_API_BASE
    CLIPROXYAPI_API_KEY
    GEMINI_API_KEY GOOGLE_API_KEY GOOGLE_GEMINI_BASE_URL GEMINI_BASE_URL
    GOOGLE_APPLICATION_CREDENTIALS GOOGLE_CLOUD_PROJECT GOOGLE_CLOUD_LOCATION GOOGLE_CLOUD_QUOTA_PROJECT
    KIMI_API_KEY KIMI_BASE_URL
    XAI_API_KEY XAI_BASE_URL GROK_CLI_CHAT_PROXY_BASE_URL GROK_MODELS_BASE_URL
    META_API_KEY
    HAL_C2_CURSOR_CREDENTIALS
    CLAUDE_CONFIG_DIR CODEX_HOME GEMINI_HOME GEMINI_CLI_HOME PI_CODING_AGENT_DIR GROK_HOME
  )

  # What a review inherits of the MC's own environment: what finding and running its
  # tools takes, and nothing that may hold a credential (`env/2`). Not where mise's
  # configuration and trust records are: with those a shim sets the user's `[env]`.
  @review_inherited ~w(
    PATH HOME USER LOGNAME SHELL LANG LANGUAGE TERM COLORTERM TZ TMPDIR TMP TEMP PWD
    NO_COLOR FORCE_COLOR CI EDITOR PAGER
    SSL_CERT_FILE SSL_CERT_DIR NODE_EXTRA_CA_CERTS REQUESTS_CA_BUNDLE CURL_CA_BUNDLE
    GIT_EXEC_PATH JAVA_HOME GOROOT GOPATH CARGO_HOME RUSTUP_HOME NVM_DIR VOLTA_HOME
    BUN_INSTALL PNPM_HOME DENO_DIR
    MISE_DATA_DIR MISE_CACHE_DIR MISE_SHELL
    ASDF_DIR ASDF_DATA_DIR ASDF_CONFIG_FILE
    NIX_PATH NIX_PROFILES NIX_SSL_CERT_FILE NIX_USER_PROFILE_DIR
    XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME XDG_STATE_HOME XDG_CONFIG_DIRS XDG_DATA_DIRS
  )
  # Named one by one past the locale: a tool's prefix also holds its tokens
  # (`MISE_GITHUB_TOKEN`), and XDG_RUNTIME_DIR holds sockets to the user's session.
  @review_inherited_prefixes ~w(LC_)

  @doc "Environment variables cleared/unset inside untrusted code-review sandboxes."
  @spec review_unset_env() :: [String.t()]
  def review_unset_env, do: @review_unset_env

  @doc """
  Environment variables to unset in `spec`'s sandbox: every stripped host
  credential variable except those explicitly populated by `spec.review_env`.
  """
  @spec review_unset_env(spec) :: [String.t()]
  def review_unset_env(spec) do
    kept =
      spec
      |> Map.get(:review_env, [])
      |> MapSet.new(fn {name, _value} -> to_string(name) end)

    Enum.reject(@review_unset_env, &MapSet.member?(kept, &1))
  end

  @doc """
  The sandbox `turn` runs in: nil when its project does not ask for one (or its agent
  runs in a review sandbox, `turn.sandbox` or `turn.review_sandbox`), `{:ok, spec}`,
  or `{:error, reason}` when this machine cannot make it.
  """
  @spec for_turn(map) :: nil | {:ok, spec} | {:error, String.t()}
  def for_turn(turn) do
    settings = HalC2.Settings.for_project(Map.get(turn, :project_id))

    tier = tier(settings["agentSandbox"])

    if tier != "off" and not Map.get(turn, :sandbox, false) and
         not Map.get(turn, :review_sandbox, false) do
      spec(%{
        provider: provider(turn.ids.instance),
        workspace: turn.cwd,
        thread_id: turn.ids.thread,
        tier: tier,
        extra_hosts: List.wrap(settings["agentSandboxAllowedHosts"])
      })
    end
  end

  @doc """
  The sandbox for instance `instance`'s agent in `cwd` outside a turn, that of `project`
  (its id): `{:ok, spec}`, `{:ok, nil}` when the project does not ask for one, or
  `{:error, reason}`, and then nothing may start. Pass the project where it is known;
  without it, it is the one the folder belongs to. Call it in a process that outlives
  the agent: without a thread, the way out to the network closes with its caller.
  """
  @spec outside_turn(String.t(), String.t(), String.t() | nil) ::
          {:ok, spec | nil} | {:error, String.t()}
  def outside_turn(instance, cwd, project \\ nil) do
    for_turn(%{
      project_id: project || HalC2.Projects.at(cwd),
      cwd: cwd,
      ids: %{instance: instance, thread: nil}
    }) || {:ok, nil}
  end

  @doc """
  Whether this machine can make `tier`: `{:ok, driver}`, or `{:error, reason}`.
  The OS check runs bubblewrap once; the microVM check reads its pinned files.
  """
  @spec machine(String.t()) :: {:ok, module} | {:error, String.t()}
  def machine(tier \\ "os") do
    with {:ok, driver} <- driver(tier), :ok <- driver.check(), do: {:ok, driver}
  end

  # A review's agent works for whoever wrote the pull request, and the Seatbelt profile does
  # not hold such an agent: tried on a Mac, a program under it signals the user's others,
  # opens apps, controls launchd's jobs and writes to the shared temp folder. Stricter rules
  # held all of that, but a Mac also lacks what ends a review's detached programs (`/proc`,
  # see `HalC2.Subprocess.Orphans`) and what measures its storage (GNU `du`, see
  # `HalC2.ReviewSandbox.Storage`).
  @no_seatbelt_review "HAL-C2's own sandbox does not hold a review on macOS yet. " <>
                        "Choose OpenShell under Settings › Code review › Review sandbox, " <>
                        "or review on a Linux machine."

  @doc """
  Whether this machine can make `tier` for a review of code nobody here vouched for
  (`review_spec/1`), as `machine/1` answers for a project's own agents.
  """
  @spec review_machine(String.t()) :: {:ok, module} | {:error, String.t()}
  def review_machine(tier) do
    with {:ok, driver} <- review_driver(tier), :ok <- driver.check(), do: {:ok, driver}
  end

  defp review_driver(tier) do
    case driver(tier) do
      {:ok, HalC2.AgentSandbox.Seatbelt} -> {:error, @no_seatbelt_review}
      answer -> answer
    end
  end

  @typedoc "Whether this machine can make one tier: its driver, or why it cannot."
  @type machine_answer :: {:ok, module} | {:error, String.t()}

  @typedoc "The already-checked `machine_answer` of each tier; a missing tier is unknown."
  @type machines :: %{optional(String.t()) => machine_answer}

  @doc """
  What `project`'s row says of its containment (`agentSandbox`, put there by
  `HalC2.Shell`): `"on"`, its `"tier"`, and while on the `"driver"` this machine
  makes it with or the `"reason"` it cannot. `machines` holds the already-checked
  answer of each tier (checked off the Shell, beside the provider list); a tier
  without an answer yet says only that it is on. This does no I/O: the real check
  runs again at turn start (`spec/1`), which stays fail-closed.
  """
  @spec state(map, map, machines | nil) :: map
  def state(project, settings, machines) do
    resolved = HalC2.Settings.resolve(settings, project["id"])
    tier = tier(resolved["agentSandbox"])
    machine = Map.get(machines || %{}, tier)

    if tier != "off" do
      state = %{"on" => true, "tier" => tier}

      case {workspace_allowed(project["workspaceRoot"]), machine} do
        {{:error, reason}, _} -> Map.put(state, "reason", reason)
        {:ok, {:error, reason}} -> Map.put(state, "reason", reason)
        {:ok, {:ok, driver}} -> Map.put(state, "driver", driver_id(driver))
        {:ok, nil} -> state
      end
    else
      %{"on" => false, "tier" => "off"}
    end
  end

  @doc """
  A spec for one launch: `provider` (a driver id such as `"codex"`) in `workspace`, with
  `thread_id`'s temp folder and the project's `extra_hosts`.
  """
  @spec spec(map) :: {:ok, spec} | {:error, String.t()}
  def spec(%{provider: provider, workspace: workspace} = args) do
    tier = tier(Map.get(args, :tier, "os"))

    with {:ok, driver} <- driver(tier),
         :ok <- workspace_allowed(workspace),
         :ok <- driver.check(),
         hosts = hosts(provider, Map.get(args, :extra_hosts, [])),
         {:ok, endpoint} <- Proxy.listen(hosts, args[:thread_id]) do
      git = HalC2.AgentSandbox.Paths.git(workspace)

      spec = %{
        driver: driver,
        tier: tier,
        provider: provider,
        workspace: Path.expand(workspace),
        writable: Enum.reject([thread_dir(args[:thread_id]) | git.writable], &is_nil/1),
        readable: HalC2.AgentSandbox.Paths.readable(),
        protected: git.protected,
        no_delete: [],
        hosts: hosts,
        endpoint: endpoint,
        thread_id: args[:thread_id],
        mc_port: HalC2.Web.port()
      }

      {:ok, Map.put(spec, :key, key(spec))}
    end
  end

  @doc """
  A hardened containment spec for an untrusted code-review thread:
  - Model inference is abstracted through CLIProxyAPI via `HalC2.ReviewSandbox.Gateway`
    on the MC loopback port (`mc_port`), which is bridged into bubblewrap and KVM microVMs
    alike; a Mac's Seatbelt is refused (`review_machine/1`). Egress allows ONLY loopback
    `mc_port` (plus any explicit `extra_hosts`); no direct upstream model hosts and no git
    forges.
  - No host provider credential directories (`~/.claude`, `~/.codex`, `~/.gemini`,
    `~/.config/opencode`, etc.) are mounted; only an ephemeral per-review `review_home`
    directory is writable.
  - No SSH agent socket, no `known_hosts`, no `GIT_SSH_COMMAND`.
  - The repository the checkout is a worktree of (`:clone`) is mounted READ-ONLY, so
    `git diff` / `git show` / `git status` work while untrusted PR code cannot mutate its
    refs, objects, config, or hooks. The agent can read all of it: the caller gives one
    with nothing but the pull request's history (`HalC2Plugins.CodeReview.Checkout`).
  - Of the machine it shows only programs: the system's (`Paths.system_for_review/0`), the
    toolchains' (`Paths.readable_for_review/0`) and what the launch itself runs
    (`Paths.for_launch/3`). Not the tools' sign-ins, the user's git settings, other drives,
    nor anything of the MC's: its code, `<data_dir>/providers` or `Attachments.dir()`.
  """
  @spec review_spec(map) :: {:ok, spec} | {:error, String.t()}
  def review_spec(%{provider: provider, workspace: workspace} = args) do
    tier = tier(Map.get(args, :tier, "os"))
    mc_port = HalC2.Web.port()

    with {:ok, driver} <- review_driver(tier),
         :ok <- workspace_allowed(workspace),
         :ok <- driver.check(),
         hosts = review_hosts(provider, [mc_port], Map.get(args, :extra_hosts, [])),
         {:ok, endpoint} <- Proxy.listen(hosts, args[:thread_id]) do
      git = HalC2.AgentSandbox.Paths.git(workspace)

      clone_readable =
        case Map.get(args, :clone) do
          path when is_binary(path) and path != "" -> [Path.expand(path)]
          _ -> []
        end

      review_home =
        case Map.get(args, :review_home) do
          path when is_binary(path) and path != "" -> Path.expand(path)
          _ -> nil
        end

      review_env =
        args
        |> Map.get(:review_env, [])
        |> Enum.map(fn {k, v} -> {to_string(k), to_string(v)} end)

      review_args = List.wrap(Map.get(args, :review_args, []))

      spec = %{
        driver: driver,
        tier: tier,
        provider: provider,
        workspace: Path.expand(workspace),
        writable: Enum.reject([thread_dir(args[:thread_id]), review_home], &is_nil/1),
        readable:
          Enum.uniq(
            HalC2.AgentSandbox.Paths.readable_for_review() ++ git.writable ++ clone_readable
          ),
        protected: git.protected,
        no_delete: [],
        hosts: hosts,
        endpoint: endpoint,
        thread_id: args[:thread_id],
        mc_port: mc_port,
        review: true,
        review_home: review_home,
        review_env: review_env,
        review_args: review_args,
        ssh: false
      }

      {:ok, Map.put(spec, :key, key(spec))}
    end
  end

  @doc """
  The spec for a git the MC itself runs in a contained project's folder, where the
  agent chose what the repository's settings, hooks and filters are: it sees and writes
  `writable`, reads `readable` beyond the toolchains and the user's git settings, and
  runs in `dir`. With `hosts`, a list, it goes out as the project's agent does, to the
  forges and those, signing with the user's SSH agent; with nil it has no network at all.
  Always the OS sandbox, also where the agent has a microVM, which takes too long to start.
  """
  @spec git_spec(map) :: {:ok, spec} | {:error, String.t()}
  def git_spec(%{dir: dir, writable: [workspace | writable], readable: readable} = args) do
    hosts = if(args[:hosts], do: hosts("git", args.hosts), else: [])

    with {:ok, driver} <- machine("os"),
         :ok <- Enum.find_value([workspace | writable], :ok, &refused/1),
         {:ok, endpoint} <- if(hosts == [], do: {:ok, nil}, else: Proxy.listen(hosts)) do
      spec = %{
        driver: driver,
        tier: "os",
        provider: "git",
        workspace: workspace,
        dir: dir,
        writable: writable,
        readable: HalC2.AgentSandbox.Paths.readable() ++ readable,
        protected: [],
        no_delete: [],
        programs: [Application.get_env(:hal_c2, :git_command, "git")],
        hosts: hosts,
        endpoint: endpoint,
        thread_id: nil,
        mc_port: nil,
        ssh: endpoint != nil
      }

      {:ok, Map.put(spec, :key, key(spec))}
    end
  end

  defp refused(folder), do: with(:ok <- workspace_allowed(folder), do: nil)

  @doc "The loopback ports `spec` bridges into the sandbox: the MC's own."
  @spec loopback_ports(spec) :: [pos_integer]
  def loopback_ports(%{mc_port: mc}) when is_integer(mc), do: [mc]
  def loopback_ports(_spec), do: []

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
  `argv` and `env` as a program that `HalC2.Subprocess` does not start runs them: inside
  `spec` (`outside_turn/3`), or as they are without one. `{:error, reason}` when the
  sandbox cannot be prepared for it.
  """
  @spec launch([String.t()], [{String.t(), String.t()}], spec | nil) ::
          {:ok, [String.t()], [{String.t(), String.t()}]} | {:error, String.t()}
  def launch(argv, env, nil), do: {:ok, argv, env}

  def launch(argv, env, spec) do
    {argv, env} = wrap(argv, env, spec)
    {:ok, argv, env}
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  @doc """
  The variables a contained program gets in place of `env`: the proxy's, through the
  usual variables (Node reads them only when told to), git's SSH command through the
  same proxy (unless `spec.ssh` is false), and a private temp folder where `env`'s is
  hidden. Review sandboxes also clear forge/SSH credentials and host git config, and
  blank every variable inherited from the MC that `env` does not set and that is not
  on the review's short list of what a runtime needs (`@review_inherited`). A project's own
  variables stay hidden in it until the program starts (`HalC2.AgentSandbox.Carried`).
  """
  @spec env([{String.t(), String.t()}], spec) :: [{String.t(), String.t()}]
  def env(env, spec) do
    env = Enum.map(env, fn {name, value} -> {to_string(name), value} end)
    ssh_env = if Map.get(spec, :ssh, true), do: git_ssh(spec, lookup(env)), else: []

    review_env =
      if Map.get(spec, :review, false) do
        override =
          spec
          |> Map.get(:review_env, [])
          |> Enum.map(fn {name, value} -> {to_string(name), to_string(value)} end)

        override_names = MapSet.new(override, &elem(&1, 0))

        cleared =
          for name <- @review_unset_env, not MapSet.member?(override_names, name), do: {name, ""}

        cleared ++
          [
            {"GIT_CONFIG_NOSYSTEM", "1"},
            {"GIT_CONFIG_GLOBAL", "/dev/null"},
            {"GIT_TERMINAL_PROMPT", "0"}
          ] ++ override
      else
        []
      end

    added = proxied(spec) ++ ssh_env ++ review_env

    names = MapSet.new(added, &elem(&1, 0))

    env
    |> Enum.reject(fn {name, _} -> MapSet.member?(names, name) end)
    |> Enum.concat(added)
    |> Enum.concat(review_blanked(env, names, spec))
    |> private_tmp(spec)
  end

  defp proxied(%{endpoint: nil}), do: []

  defp proxied(spec) do
    proxy = "http://127.0.0.1:#{spec.driver.proxy_port(spec)}"

    for(
      name <- ~w(HTTPS_PROXY HTTP_PROXY ALL_PROXY https_proxy http_proxy all_proxy),
      do: {name, proxy}
    ) ++
      [
        {"NO_PROXY", "127.0.0.1,localhost"},
        {"no_proxy", "127.0.0.1,localhost"},
        {"NODE_USE_ENV_PROXY", "1"}
      ]
  end

  # The MC's own variables a review would otherwise inherit, blanked: the launch's
  # environment is the MC's with `env` over it.
  defp review_blanked(env, added, spec) do
    if Map.get(spec, :review, false) do
      set = MapSet.union(added, MapSet.new(env, &elem(&1, 0)))

      for {name, _} <- System.get_env(),
          not MapSet.member?(set, name),
          not review_inherits?(name),
          do: {name, ""}
    else
      []
    end
  end

  defp review_inherits?(name) do
    name in @review_inherited or String.starts_with?(name, @review_inherited_prefixes)
  end

  # git over SSH goes out through the proxy too, so it reaches the allowed hosts on
  # their SSH ports and nothing else. ssh never asks (an agent has no terminal to
  # answer on): a forge's key it has not seen is learned, one that differs from the
  # user's own known_hosts is refused. The keys it learns go to a file of this launch's
  # own: on bubblewrap /tmp is private anyway, but Seatbelt's is the machine's shared
  # /private/tmp, where a fixed name would let one sandbox plant a forge's key for all.
  # ssh splits UserKnownHostsFile on whitespace and honours double quotes.
  # No ssh config is read (`-F /dev/null`): the user's is hidden, and in bubblewrap's
  # user namespace the system's files are owned by nobody, which ssh refuses outright.
  defp git_ssh(spec, lookup) do
    case spec.driver.ssh_proxy(spec) do
      nil ->
        []

      proxy ->
        learned =
          "/tmp/hal-c2-ssh-known_hosts-" <>
            Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

        known =
          [learned | List.wrap(ssh(lookup).known_hosts)]
          |> Enum.map_join(" ", &~s("#{&1}"))

        command =
          Enum.join(
            [
              "ssh",
              "-F",
              "/dev/null",
              "-o",
              shell_quote("ProxyCommand=" <> proxy),
              "-o",
              "BatchMode=yes",
              "-o",
              "StrictHostKeyChecking=accept-new",
              "-o",
              shell_quote("UserKnownHostsFile=" <> known)
            ],
            " "
          )

        [{"GIT_SSH_COMMAND", command}]
    end
  end

  @doc """
  What a sandbox shows of the user's SSH setup, from the launch's variables (`lookup`):
  the SSH agent's socket (`SSH_AUTH_SOCK`), so a push can sign with the user's keys
  without the sandbox seeing them, and the user's known_hosts, read-only. Never the
  private keys or the ssh config. Each nil when missing.
  """
  @spec ssh((String.t() -> String.t() | nil)) :: %{
          agent: String.t() | nil,
          known_hosts: String.t() | nil
        }
  def ssh(lookup) do
    agent = lookup.("SSH_AUTH_SOCK")
    home = lookup.("HOME") || HalC2.Paths.user_home()
    known = Path.join([home, ".ssh", "known_hosts"])

    %{
      agent: if(agent && socket?(agent), do: Path.expand(agent)),
      # Quoted for ssh, which cannot take a double quote inside one.
      known_hosts: if(File.regular?(known) and not String.contains?(known, ~s(")), do: known)
    }
  end

  defp socket?(path) do
    match?({:ok, %File.Stat{type: :other}}, File.stat(path)) and String.starts_with?(path, "/")
  end

  defp shell_quote(text), do: "'" <> String.replace(text, "'", ~S('"'"')) <> "'"

  # A temp folder the sandbox hides (one under the home folder, say) would leave the
  # agent nowhere to write: the private /tmp takes its place.
  defp private_tmp(env, spec) do
    lookup = lookup(env)
    writable = [spec.workspace | spec.writable] ++ provider_dirs_for(spec, lookup)
    env = Carried.settle(env, fn dir -> Enum.any?(writable, &inside?(dir, &1)) end)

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
  The writable provider folders for `spec`. Untrusted code-review sandboxes
  (`review: true`) NEVER mount the host user's provider directories (`~/.claude`,
  `~/.codex`, `~/.gemini`, `~/.config/opencode`, etc.) — only their isolated
  ephemeral `review_home` directory, if set.
  """
  @spec provider_dirs_for(spec, (String.t() -> String.t() | nil)) :: [String.t()]
  def provider_dirs_for(%{review: true} = spec, _lookup) do
    case Map.get(spec, :review_home) do
      path when is_binary(path) and path != "" -> [Path.expand(path)]
      _ -> []
    end
  end

  def provider_dirs_for(spec, lookup), do: provider_dirs(spec.provider, lookup)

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
  The hosts an untrusted code-review sandbox may reach: only the allowed loopback
  ports (the MC port serving both `code_review_report` MCP and the per-review
  CLIProxyAPI gateway) and explicit `extra` hosts. Never git forges and never
  direct upstream model hosts.
  """
  @spec review_hosts(String.t(), [pos_integer], [String.t()]) :: [String.t()]
  def review_hosts(_provider, loopback_ports, extra \\ []) do
    loopback =
      Enum.flat_map(loopback_ports, fn port ->
        ["127.0.0.1:#{port}", "localhost:#{port}"]
      end)

    extra = for entry <- extra, {:ok, pattern} <- [host_pattern(entry)], do: pattern

    (loopback ++ extra)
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

  # The value of a project's variable, which may be no path at all.
  defp inside?(path, dir), do: Path.type(path) == :absolute and within?(path, dir)

  # Where a provider's sign-in, settings and sessions are (`provider_dirs/2`), and the
  # user's SSH agent.
  @sign_in_vars ~w(HOME CODEX_HOME CLAUDE_CONFIG_DIR GROK_HOME GEMINI_HOME GEMINI_CLI_HOME
                   PI_CODING_AGENT_DIR XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME
                   XDG_STATE_HOME SSH_AUTH_SOCK)

  @doc """
  A project's own variables `env` as an agent in `spec` gets them, and the names of those
  it does not: one that says a sign-in is in a folder the sandbox does not show, which the
  project does not get to have shown.
  """
  @spec carry([{String.t(), String.t()}], spec) :: {[{String.t(), String.t()}], [String.t()]}
  def carry(env, spec) do
    {refused, kept} =
      Enum.split_with(env, fn {name, value} ->
        name in @sign_in_vars and
          not Enum.any?([spec.workspace | spec.writable], &inside?(value, &1))
      end)

    {Carried.hide(kept), Enum.map(refused, &elem(&1, 0))}
  end

  @doc "Whether `path` is `dir` or inside it."
  @spec within?(String.t(), String.t()) :: boolean
  def within?(path, dir) do
    path = Path.expand(path)
    dir = Path.expand(dir)
    path == dir or String.starts_with?(path, String.trim_trailing(dir, "/") <> "/")
  end

  @doc "The containment tier saved by a current or older settings file."
  @spec tier(term) :: String.t()
  def tier(true), do: "os"
  def tier(value) when value in [false, nil, "off"], do: "off"
  def tier(value) when value in ["os", "microvm"], do: value
  def tier(_unknown), do: "off"

  # The driver of this OS and tier.
  defp driver("microvm") do
    case Application.get_env(:hal_c2, :os_type, :os.type()) do
      {:unix, :linux} -> {:ok, HalC2.AgentSandbox.MicroVM}
      _ -> {:error, "The agent microVM is supported only on Linux."}
    end
  end

  defp driver("os") do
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

  # Not the endpoint: a listener stays open while a session uses it, but one closed
  # between turns may open again on another port (macOS), which changes no sandbox.
  defp key(spec) do
    spec
    |> Map.take([
      :driver,
      :tier,
      :provider,
      :workspace,
      :writable,
      :readable,
      :protected,
      :no_delete,
      :hosts,
      :review,
      :ssh
    ])
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  @doc "The driver id the provider instance runs on, which names its folders and hosts."
  @spec provider(String.t()) :: String.t()
  def provider(instance) when is_binary(instance) do
    cond do
      driver = HalC2.Acp.driver(instance) ->
        driver

      HalC2.Settings.known_instance?(instance, "claudeAgent") ->
        "claudeAgent"

      HalC2.Settings.known_instance?(instance, "codex") ->
        "codex"

      HalC2.Settings.known_instance?(instance, "pi") ->
        "pi"

      HalC2.Settings.known_instance?(instance, "muse") ->
        "muse"

      true ->
        case get_in(HalC2.Settings.settings(), ["providerInstances", instance, "driver"]) do
          driver when is_binary(driver) and driver != "" -> driver
          _ -> "codex"
        end
    end
  end
end
