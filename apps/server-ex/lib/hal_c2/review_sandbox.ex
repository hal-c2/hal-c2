defmodule HalC2.ReviewSandbox do
  @moduledoc """
  Code-review sandboxes backed by HAL-C2's built-in `HalC2.AgentSandbox` (`"os"`
  Bubblewrap or KVM `"microvm"`, both on Linux), with ALL model inference
  abstracted through CLIProxyAPI via `HalC2.ReviewSandbox.Gateway`.

  Every built-in agent whose runtime supports `:contain` (`codex`, `claudeAgent`,
  `antigravity`, `opencode`, `grok`, `pi`, `muse`, `acpRegistry`) can
  review inside an `AgentSandbox` — on BOTH `"os"` AND `"microvm"` tiers —
  without ever receiving host credentials. Cursor cannot: it only talks to Cursor's own
  service, with the user's own key.

  - On `open/1`, HAL-C2 resolves the running CLIProxyAPI upstream (from the
    CLIProxyAPI plugin's registered proxy endpoint, an active `ProviderRoutes`
    route, or a CLIProxyAPI provider instance), mints a 256-bit per-review
    ephemeral gateway token, and creates an isolated ephemeral `review_home`.
  - Inside the sandbox, every provider is configured via `review_env` (and
    `review_args` for Codex) to talk ONLY to the host-side gateway at
    `http://127.0.0.1:<mc_port>/review-proxy/<token>` using the ephemeral token.
    The host gateway injects the real CLIProxyAPI key on the host side and blocks
    CLIProxyAPI's management API.
  - Egress allows ONLY loopback `<mc_port>` (which serves both `code_review_report`
    MCP and `/review-proxy/<token>`); no direct upstream provider hosts and no git
    forges.
  - Host provider credential directories (`~/.claude`, `~/.codex`, `~/.gemini`,
    `~/.config/opencode`, `~/.pi`, `~/.grok`, `~/.cursor`, `~/.muse`,
    `<data_dir>/providers`) are NEVER mounted into the sandbox.
  - No SSH agent socket, `known_hosts`, `GIT_SSH_COMMAND`, `.gitconfig`,
    `.config/git`, or `Attachments.dir()`.
  - The repository of the checkout (`:clone`), which holds the pull request's history
    alone, is mounted read-only while the detached worktree is writable, so `git diff` /
    `git show` / `git status` work without allowing PR code to tamper with its refs,
    objects, config, or hooks.

  Bindings and gateway tokens live strictly in memory (ETS): after an MC restart,
  a closed sandbox, an expired deadline, or an exceeded token budget, the gateway
  token is revoked immediately, active egress tunnels and subprocesses are killed,
  and `for_turn/1` refuses fail-closed without ever falling back to running bare.
  """

  use GenServer

  import Kernel, except: [binding: 1]

  alias HalC2.AgentSandbox
  alias HalC2.AgentSandbox.Proxy
  alias HalC2.ReviewSandbox.Storage

  @table __MODULE__
  # The `spent` key of the tokens the gateway charged (`charged/3`); a runtime's keys are its sessions'.
  @calls {__MODULE__, :calls}
  @forget_ms :timer.hours(1)
  # More than an agent and its subagents have open together, and few enough that the
  # calls let in before one is charged cannot take a review far past its token budget.
  @max_model_calls 16
  # How often in a row a review's storage may fail to be measured before the review ends.
  @measure_tries 3
  # How long a review's agent may take over a polite stop before its programs are killed.
  @stop_ms 2_000

  # Every built-in driver whose runtime honours `:contain` (`HalC2.Orchestration.session_registry/1`)
  # and can reach its model through the gateway, which Cursor cannot.
  @drivers ~w(codex claudeAgent antigravity opencode grok pi muse acpRegistry)
  @tiers ~w(os microvm)

  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The provider drivers that can review inside `HalC2.AgentSandbox`."
  @spec drivers() :: [String.t()]
  def drivers, do: @drivers

  @doc "Whether `driver` can run a code review inside `HalC2.AgentSandbox`."
  @spec supported?(term) :: boolean
  def supported?(driver) when is_binary(driver), do: driver in @drivers
  def supported?(_driver), do: false

  @doc "Whether `tier` (`\"os\"` or `\"microvm\"`) is an AgentSandbox review tier."
  @spec tier?(term) :: boolean
  def tier?(tier), do: tier in @tiers

  @doc "Whether this machine can run a review in `tier` (`\"os\"` or `\"microvm\"`)."
  @spec check(String.t()) :: {:ok, module} | {:error, String.t()}
  def check(tier \\ "os")
  def check(tier) when tier in @tiers, do: AgentSandbox.review_machine(tier)
  def check(tier), do: {:error, "Unknown agent sandbox tier: #{inspect(tier)}."}

  @doc """
  Whether this machine can open a review sandbox of `tier` now: this MC runs review
  sandboxes, it can contain the agent, and the CLIProxyAPI `open/1` routes its model
  calls through is there.
  """
  @spec ready?(String.t()) :: boolean
  def ready?(tier \\ "os"),
    do:
      running() == :ok and match?({:ok, _}, check(tier)) and
        match?({:ok, _}, resolve_proxy(nil))

  @doc """
  Readiness map for UI settings: `%{"ready" => boolean, "driver" | "reason" => string}`.
  Not ready, with its reason, when this MC does not run review sandboxes, when the
  machine cannot contain the agent, or when no CLIProxyAPI is there to route its model
  calls (`ready?/1`).
  """
  @spec machine_status(String.t()) :: map
  def machine_status(tier) when tier in @tiers do
    with :ok <- running(),
         {:ok, driver} <- check(tier),
         {:ok, _proxy} <- resolve_proxy(nil) do
      %{"ready" => true, "driver" => driver |> Module.split() |> List.last() |> String.downcase()}
    else
      {:error, reason} -> %{"ready" => false, "reason" => reason}
    end
  end

  def machine_status(tier),
    do: %{"ready" => false, "reason" => "Unknown sandbox tier: #{inspect(tier)}."}

  @doc "The live binding of review-sandboxed thread `thread_id`, or nil."
  def binding(thread_id) do
    case lookup({:binding, thread_id}) do
      [{_, binding}] -> binding
      _ -> nil
    end
  end

  @doc """
  Looks up an active per-review CLIProxyAPI gateway token. Returns
  `{:ok, %{thread_id, base, key, deadline}}` only while the review sandbox is
  still open and within its deadline; `:error` otherwise.
  """
  @spec lookup_gateway(String.t()) :: {:ok, map()} | :error
  def lookup_gateway(token) when is_binary(token) and token != "" do
    case lookup({:gateway, token}) do
      [{_, %{deadline: deadline} = entry}] ->
        if now() < deadline, do: {:ok, entry}, else: :error

      _ ->
        :error
    end
  end

  def lookup_gateway(_token), do: :error

  @doc "Whether `token` currently belongs to an active, unexpired review sandbox."
  @spec gateway_active?(String.t()) :: boolean()
  def gateway_active?(token), do: match?({:ok, _}, lookup_gateway(token))

  @doc """
  Has the calling gateway request hear its review close: the close sends it
  `{:review_sandbox_closed, thread_id}`, so a request waiting on its upstream ends then
  instead of at its idle timeout. `:ok` while `token` is still active, checked after the
  watch is in place, so a close either finds the watch or this finds the token gone
  (`:closed`). `:busy`, watching nothing, when the review has #{@max_model_calls} requests
  open already. `unwatch_gateway/1` takes the watch back.
  """
  @spec watch_gateway(String.t(), String.t()) :: :ok | :busy | :closed
  def watch_gateway(token, thread_id) do
    :ets.insert(@table, {{:watch, thread_id, self()}, token})

    cond do
      not gateway_active?(token) ->
        :closed

      # Counted with its own watch in place, so requests that come at once cannot all pass.
      watching(token, thread_id) > @max_model_calls ->
        unwatch_gateway(thread_id)
        :busy

      true ->
        :ok
    end
  rescue
    ArgumentError -> :closed
  end

  # A request that was killed never took its watch back: past the limit, those go first.
  defp watching(token, thread_id) do
    pids = :ets.select(@table, [{{{:watch, thread_id, :"$1"}, token}, [], [:"$1"]}])

    if length(pids) > @max_model_calls do
      {live, dead} = Enum.split_with(pids, &Process.alive?/1)
      for pid <- dead, do: :ets.delete(@table, {:watch, thread_id, pid})
      length(live)
    else
      length(pids)
    end
  end

  @doc "Takes back the calling request's `watch_gateway/2`."
  def unwatch_gateway(thread_id) do
    :ets.delete(@table, {:watch, thread_id, self()})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  The plugin that opened or closed the AgentSandbox review of `thread_id` first,
  which alone may open or close it from then on, or nil.
  """
  def opener(thread_id) do
    case lookup({:opener, thread_id}) do
      [{_, owner}] -> owner
      _ -> nil
    end
  end

  @doc """
  Whether `name` is the tool the open review sandbox of `thread_id` reports with (`open/1`'s
  `:tool`). A report taken through it is the review, so `HalC2.Mcp` closes the sandbox
  with `"reported"` after answering it, as `HalC2.OpenShell.Broker` does.
  """
  @spec report_tool?(String.t() | nil, String.t()) :: boolean
  def report_tool?(thread_id, name), do: match?(%{tool: ^name}, binding(thread_id))

  @doc "Why the review sandbox of `thread_id` was closed, or nil (`\"time\"`, `\"tokens\"`, ...)."
  def ended(thread_id) do
    case lookup({:ended, thread_id}) do
      [{_, reason}] -> reason
      _ -> nil
    end
  end

  @doc """
  `ended/1` once pending token-usage casts (`spent/3`) are processed. Matches
  `HalC2.OpenShell.Review.ended_settled/2`.
  """
  def ended_settled(thread_id, tries \\ 3) do
    server = Process.whereis(__MODULE__)

    if server && server != self() do
      try do
        GenServer.call(server, :settle, 5_000)
        ended(thread_id)
      catch
        :exit, {:timeout, _} ->
          case ended(thread_id) do
            nil when tries > 1 -> ended_settled(thread_id, tries - 1)
            nil -> :unsettled
            reason -> reason
          end

        :exit, _ ->
          ended(thread_id)
      end
    else
      ended(thread_id)
    end
  end

  @doc "Human-readable sentence for why a review sandbox ended."
  def ended_text("time"), do: "The review reached its sandbox time limit."
  def ended_text("tokens"), do: "The review reached its sandbox token budget."

  def ended_text("storage"), do: "The review filled the storage its sandbox may use."

  def ended_text("unmeasured"),
    do: "The review was stopped because this machine could not measure what it wrote."

  def ended_text("disk"),
    do: "The review was stopped because this machine's disk is almost full."

  def ended_text("restart"), do: "The review's sandbox closed when its lease was lost."
  def ended_text("reported"), do: "The review is reported, and its sandbox was deleted."
  def ended_text(_other), do: "The review's sandbox is gone."

  @doc """
  Extra launch arguments injected by a review sandbox for `turn` (for example,
  Codex `-c model_provider=cliproxyapi ...` pointing at the per-review gateway).
  """
  @spec launch_args(map) :: [String.t()]
  def launch_args(%{contain: %{review: true, review_args: args}}) when is_list(args), do: args
  def launch_args(_turn), do: []

  @doc """
  Opens a hardened `HalC2.AgentSandbox` for `thread_id`, abstracting all model
  traffic through CLIProxyAPI via a per-review gateway token on the MC loopback
  port.

  Expected keys in `spec`:
  - `:thread_id` (required): thread id
  - `:owner` (required): owning plugin id
  - `:driver` (required): provider driver id (`"antigravity"`, `"claudeAgent"`, `"codex"`, ...)
  - `:workspace` or `:checkout` (required): detached PR worktree path
  - `:instance` (optional): provider instance id (defaults to `:driver`)
  - `:tier` (optional): `"os"` (default) or `"microvm"`
  - `:minutes` (optional): time limit in minutes (default 60)
  - `:tokens` (optional): token budget (0 or nil = unlimited)
  - `:tool` (optional): the plugin tool the agent reports with (`report_tool?/2`)
  """
  @spec open(map) :: {:ok, %{sandbox: String.t(), deadline: integer}} | {:error, String.t()}
  def open(%{thread_id: thread_id, owner: owner} = args)
      when is_binary(thread_id) and is_binary(owner) do
    raw_driver = Map.get(args, :driver)
    instance = Map.get(args, :instance) || raw_driver
    driver = resolve_driver(raw_driver || instance)
    tier = Map.get(args, :tier, "os")
    workspace = Map.get(args, :workspace) || Map.get(args, :checkout)
    clone = Map.get(args, :clone)
    minutes = Map.get(args, :minutes, 60)
    tokens = Map.get(args, :tokens, 0)

    cond do
      not is_binary(driver) or driver == "" ->
        {:error, "The review sandbox requires a thread, owner, and provider."}

      not supported?(driver) ->
        {:error, "This review runs in a sandbox, which #{driver_name(driver)} cannot run in yet."}

      not tier?(tier) ->
        {:error, "Unknown review sandbox tier #{inspect(tier)}."}

      not (is_binary(workspace) and workspace != "") ->
        {:error, "The review sandbox needs a checkout directory."}

      true ->
        with :ok <- own_provider(driver, instance, workspace),
             :ok <- server({:prepare, thread_id, owner}),
             {:ok, upstream} <- resolve_proxy(instance),
             {:ok, review_home} <- prepare_review_home(driver) do
          gateway_token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
          mc_port = HalC2.Web.port()
          gateway_url = "http://127.0.0.1:#{mc_port}/review-proxy/#{gateway_token}"
          review_env = proxy_env(driver, gateway_url, gateway_token, review_home)
          review_args = proxy_args(driver, gateway_url)

          spec =
            AgentSandbox.review_spec(%{
              provider: driver,
              workspace: workspace,
              clone: clone,
              thread_id: thread_id,
              tier: tier,
              review_home: review_home,
              review_env: review_env,
              review_args: review_args
            })

          with {:ok, sandbox_spec} <- spec,
               {:ok, filled} <- filled(sandbox_spec) do
            deadline = now() + max(round(minutes * 60), 1)
            timeout_ms = max(round(minutes * 60_000), 1_000)

            binding = %{
              thread_id: thread_id,
              owner: owner,
              driver: driver,
              instance: instance,
              tier: tier,
              tool: Map.get(args, :tool),
              spec: sandbox_spec,
              filled: filled,
              review_home: review_home,
              gateway_token: gateway_token,
              upstream: upstream,
              deadline: deadline,
              tokens: if(is_number(tokens) and tokens > 0, do: trunc(tokens), else: 0),
              spent: %{}
            }

            case server({:commit, thread_id, owner, binding, timeout_ms}) do
              :ok ->
                {:ok, %{sandbox: "agent:#{tier}:#{thread_id}", deadline: deadline}}

              {:error, reason} ->
                Proxy.close_thread(thread_id)
                cleanup_review_home(review_home)
                {:error, reason}
            end
          else
            {:error, reason} ->
              cleanup_review_home(review_home)
              {:error, reason}
          end
        end
    end
  end

  def open(_args), do: {:error, "The review sandbox requires a thread, owner, and provider."}

  # Where Codex's requests go when it stays on a provider a review may run on.
  @endpoints [
    ~w(openai_base_url),
    ~w(chatgpt_base_url),
    ~w(model_providers openai base_url),
    ~w(model_providers cliproxyapi base_url)
  ]

  # Codex reviews here on CLIProxyAPI's models, without its instance's launch arguments. One
  # whose `--oss`, `--local-provider` or `--profile` names a model provider or an endpoint
  # was asked to send its prompts there, so it does not review.
  defp own_provider("codex", instance, cwd) do
    alias HalC2.Codex.{LaunchArgs, Provider}

    with {:ok, launch} <- Provider.launch_args(instance),
         {:ok, args} <- Provider.app_server_args(instance, cwd) do
      config = LaunchArgs.overrides(args)
      own = LaunchArgs.overrides(launch)
      provider = config["model_provider"]

      cond do
        args == launch ->
          :ok

        provider not in [nil, "openai", "cliproxyapi"] ->
          elsewhere("run it on the model provider #{provider}")

        endpoint = Enum.find(@endpoints, &endpoint?(&1, config, own, instance)) ->
          elsewhere("set #{Enum.join(endpoint, ".")}")

        true ->
          :ok
      end
    else
      {:error, why} -> {:error, "This provider's Codex launch arguments cannot be read: #{why}."}
    end
  end

  defp own_provider(_driver, _instance, _cwd), do: :ok

  defp elsewhere(what),
    do:
      {:error,
       "This provider's Codex launch arguments #{what}, and a review sandbox reaches CLIProxyAPI alone. Pick another review agent in Settings › Code review."}

  # Whether the launch arguments' profile sets the endpoint at `path`, and not to the
  # CLIProxyAPI the review goes to. The user's own overrides (`own`) are not read for it.
  defp endpoint?(path, config, own, instance) do
    url = setting(config, path)

    is_binary(url) and url != "" and url != setting(own, path) and not proxy?(url, instance)
  end

  defp proxy?(url, instance) do
    case resolve_proxy(instance) do
      {:ok, %{base: base}} -> base == strip_v1_suffix(url)
      _ -> false
    end
  end

  defp setting(config, path) do
    Enum.reduce(path, config, fn
      key, %{} = table -> table[key]
      _key, _set -> nil
    end)
  end

  # This MC's review sandboxes are this process's (`start_link/1`), which holds their
  # bindings. While it is not running (not started, or restarting) none opens: `open/1`
  # says so, as `HalC2.OpenShell.Review` does, rather than exiting its caller, whose
  # review then fails for want of a sandbox and is offered to a machine that has one.
  @not_running "Review sandboxes are not running on this MC."

  defp running, do: if(Process.whereis(__MODULE__), do: :ok, else: {:error, @not_running})

  defp server(request) do
    with :ok <- running(), do: GenServer.call(__MODULE__, request)
  catch
    :exit, _ -> {:error, "The review sandbox server did not answer."}
  end

  @doc """
  The `HalC2.AgentSandbox.spec()` for a `review_sandbox` turn, or `{:error, message}`
  (fail-closed: never falls back to running bare).
  """
  @spec for_turn(map) :: {:ok, AgentSandbox.spec()} | {:error, String.t()}
  def for_turn(%{ids: %{thread: thread_id} = ids}) do
    raw_driver = Map.get(ids, :driver)
    instance = Map.get(ids, :instance)
    driver = resolve_driver(instance || raw_driver)

    cond do
      not supported?(driver) ->
        {:error, "This review runs in a sandbox, which #{driver_name(driver)} cannot run in yet."}

      true ->
        case binding(thread_id) do
          nil ->
            {:error, ended_text(ended(thread_id)) <> " Run the review again."}

          %{driver: bound_driver} when bound_driver != driver ->
            {:error,
             "This review's sandbox was opened for #{driver_name(bound_driver)}, not #{driver_name(driver)}. Run the review again."}

          %{instance: bound_instance}
          when is_binary(instance) and is_binary(bound_instance) and bound_instance != instance ->
            {:error,
             "This review's sandbox was opened for #{bound_instance}, not #{instance}. Run the review again."}

          %{deadline: deadline} = b when deadline <= 0 ->
            close(thread_id, "time", b.owner)
            {:error, ended_text("time") <> " Run the review again."}

          %{deadline: deadline, spec: spec} = b ->
            if now() >= deadline do
              close(thread_id, "time", b.owner)
              {:error, ended_text("time") <> " Run the review again."}
            else
              {:ok, spec}
            end
        end
    end
  end

  def for_turn(_turn), do: {:error, "The review's sandbox is gone. Run the review again."}

  @doc """
  Records the tokens `thread_id` has spent under `key` (a session, subagent or result),
  as its runtime counts them, replacing that key's last count, zero included, as
  `HalC2.OpenShell.Review.spent/3` does. The review has spent the keys' sum, or what its
  model calls were charged (`charged/3`) when that is more; past the sandbox's
  `sandboxTokens` budget, closes the sandbox with `"tokens"`. No-op for threads without
  an active AgentSandbox review binding.
  """
  @spec spent(String.t(), term, number) :: :ok
  def spent(thread_id, key, count)
      when is_binary(thread_id) and is_number(count) and count >= 0 do
    budgeted(thread_id, {:spent, thread_id, key, trunc(count)})
  end

  def spent(_thread_id, _key, _count), do: :ok

  @doc """
  Adds `tokens` to what `thread_id`'s model calls cost, as CLIProxyAPI reported them
  through `HalC2.ReviewSandbox.Gateway` for a call made with `gateway_token`. Unlike a
  runtime's count of its context, it counts every call in full, a context read again
  included. Closes the sandbox as `spent/3` does. A call that outlived its sandbox costs
  the one opened after it on the same thread nothing.
  """
  @spec charged(String.t(), String.t(), non_neg_integer) :: :ok
  def charged(thread_id, gateway_token, tokens)
      when is_binary(thread_id) and is_integer(tokens) and tokens > 0,
      do: budgeted(thread_id, {:charged, thread_id, gateway_token, tokens})

  def charged(_thread_id, _gateway_token, _tokens), do: :ok

  defp budgeted(thread_id, message) do
    with %{tokens: limit} when limit > 0 <- binding(thread_id),
         server when is_pid(server) <- Process.whereis(__MODULE__),
         do: GenServer.cast(server, message)

    :ok
  end

  @doc """
  The count `spent/3` takes from a runtime that reports how full its context is
  (`used`), not a running total: a compaction lowers `used`, so each fall starts a new
  run on top of the peak before it. `run` is what the last call returned (nil at first);
  returns `{count, run}`. The count never falls, and is at least every context filled.
  """
  @spec running_count({non_neg_integer, non_neg_integer} | nil, non_neg_integer) ::
          {non_neg_integer, {non_neg_integer, non_neg_integer}}
  def running_count(run, used) do
    {base, last} = run || {0, 0}
    base = if used < last, do: base + last, else: base
    {base + used, {base, used}}
  end

  @doc """
  Closes the review sandbox of `thread_id`: its gateway token is revoked and its egress
  listener and tunnels are closed before the call returns, and its agent's programs
  are killed and its ephemeral home deleted after (`stop_review/4`; a boot finishes
  what a crash left). Safe to call before `open/1` (prevents a concurrent `open/1` from
  succeeding). `{:error, _}` when the lease server is not there to confirm the close.
  """
  @spec close(String.t(), String.t() | nil, String.t() | nil) :: :ok | {:error, String.t()}
  def close(thread_id, reason \\ nil, owner \\ nil) when is_binary(thread_id) do
    case Process.whereis(__MODULE__) do
      nil -> {:error, "The review sandbox server is not running, so the close is unconfirmed."}
      server -> GenServer.call(server, {:close, thread_id, reason, owner}, 10_000)
    end
  catch
    :exit, _ -> {:error, "The review sandbox server did not confirm the close."}
  end

  @doc """
  Resolves the CLIProxyAPI upstream `%{base: url, key: api_key}` for sandboxed
  reviews. Checks:
  1. Explicit `:review_sandbox_proxy` application env (test seam).
  2. Active CLIProxyAPI `ProviderRoutes` entry for `instance` (if provided).
  3. Ephemeral proxy endpoint published by the running `"cliproxyapi"` plugin
     (`HalC2.Plugins.ProviderRoutes.proxy("cliproxyapi")`).
  4. Any active `"cliproxyapi"` route in `ProviderRoutes.all/0`.
  5. Standalone CLIProxyAPI provider instance (`plugin_cliproxyapi_*`) in
     `settings.json` (preferring `instance` if it is one).
  """
  @spec resolve_proxy(String.t() | nil) ::
          {:ok, %{base: String.t(), key: String.t()}} | {:error, String.t()}
  def resolve_proxy(instance \\ nil) do
    candidates =
      [
        app_env_proxy(),
        route_proxy(instance),
        plugin_proxy(),
        any_cliproxyapi_route(),
        settings_instance_proxy(instance),
        any_settings_cliproxyapi_proxy()
      ]
      |> Enum.reject(&is_nil/1)

    case Enum.find_value(candidates, &normalize_proxy/1) do
      %{base: _, key: _} = proxy ->
        {:ok, proxy}

      nil ->
        {:error,
         "Sandboxed code review requires CLIProxyAPI to be running. " <>
           "Enable and start the CLIProxyAPI plugin in Settings › Plugins (or connect it to a remote CLIProxyAPI server) " <>
           "so review agents route through it without host credentials."}
    end
  end

  @doc """
  Per-provider environment variables injected into a review sandbox so the agent
  talks exclusively to the per-review CLIProxyAPI gateway using `token` and keeps
  all config/state inside the ephemeral `review_home`.
  """
  @spec proxy_env(String.t(), String.t(), String.t(), String.t()) :: [{String.t(), String.t()}]
  def proxy_env(driver, gateway_url, token, review_home) do
    v1 = gateway_url <> "/v1"

    xdg = [
      {"XDG_CONFIG_HOME", Path.join(review_home, ".config")},
      {"XDG_DATA_HOME", Path.join(review_home, ".local/share")},
      {"XDG_CACHE_HOME", Path.join(review_home, ".cache")},
      {"XDG_STATE_HOME", Path.join(review_home, ".local/state")}
    ]

    provider_vars =
      case driver do
        "claudeAgent" ->
          [
            {"ANTHROPIC_BASE_URL", gateway_url},
            {"ANTHROPIC_AUTH_TOKEN", token},
            {"ANTHROPIC_API_KEY", ""},
            {"CLAUDE_CONFIG_DIR", Path.join(review_home, ".claude")},
            {"CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1"}
          ]

        "codex" ->
          [
            {"CLIPROXYAPI_API_KEY", token},
            {"OPENAI_BASE_URL", v1},
            {"OPENAI_API_KEY", token},
            {"CODEX_HOME", Path.join(review_home, ".codex")}
          ]

        "antigravity" ->
          [
            {"GOOGLE_GEMINI_BASE_URL", gateway_url},
            {"GEMINI_BASE_URL", gateway_url},
            {"GEMINI_API_KEY", token},
            {"GEMINI_HOME", Path.join(review_home, ".gemini")},
            {"GEMINI_CLI_HOME", review_home},
            {"AGY_ACP_FORCE_FILE_STORAGE", "1"}
          ]

        "opencode" ->
          [
            {"OPENAI_BASE_URL", v1},
            {"OPENAI_API_KEY", token},
            {"ANTHROPIC_BASE_URL", gateway_url},
            {"ANTHROPIC_AUTH_TOKEN", token},
            {"ANTHROPIC_API_KEY", ""},
            {"GOOGLE_GEMINI_BASE_URL", gateway_url},
            {"GEMINI_API_KEY", token}
          ]

        "pi" ->
          [
            {"OPENAI_BASE_URL", v1},
            {"OPENAI_API_KEY", token},
            {"ANTHROPIC_BASE_URL", gateway_url},
            {"ANTHROPIC_AUTH_TOKEN", token},
            {"ANTHROPIC_API_KEY", ""},
            {"GOOGLE_GEMINI_BASE_URL", gateway_url},
            {"GEMINI_API_KEY", token},
            {"PI_CODING_AGENT_DIR", Path.join(review_home, ".pi")}
          ]

        "grok" ->
          [
            {"XAI_BASE_URL", v1},
            {"XAI_API_KEY", token},
            {"OPENAI_BASE_URL", v1},
            {"OPENAI_API_KEY", token},
            {"GROK_CLI_CHAT_PROXY_BASE_URL", v1},
            {"GROK_MODELS_BASE_URL", v1},
            {"GROK_HOME", Path.join(review_home, ".grok")}
          ]

        "acpRegistry" ->
          [
            {"GOOGLE_GEMINI_BASE_URL", gateway_url},
            {"GEMINI_BASE_URL", gateway_url},
            {"GEMINI_API_KEY", token},
            {"GEMINI_HOME", Path.join(review_home, ".gemini")},
            {"GEMINI_CLI_HOME", review_home},
            {"KIMI_BASE_URL", v1},
            {"KIMI_API_KEY", token},
            {"OPENAI_BASE_URL", v1},
            {"OPENAI_API_KEY", token},
            {"ANTHROPIC_BASE_URL", gateway_url},
            {"ANTHROPIC_AUTH_TOKEN", token},
            {"ANTHROPIC_API_KEY", ""}
          ]

        _ ->
          # muse, and any future AgentSandbox-capable driver
          [
            {"OPENAI_BASE_URL", v1},
            {"OPENAI_API_KEY", token},
            {"ANTHROPIC_BASE_URL", gateway_url},
            {"ANTHROPIC_AUTH_TOKEN", token},
            {"ANTHROPIC_API_KEY", ""}
          ]
      end

    xdg ++ provider_vars
  end

  @doc "Extra launch arguments for `driver` to target the per-review CLIProxyAPI gateway."
  @spec proxy_args(String.t(), String.t()) :: [String.t()]
  def proxy_args("codex", gateway_url) do
    v1 = gateway_url <> "/v1"

    [
      "-c",
      "model_provider=cliproxyapi",
      "-c",
      "model_providers.cliproxyapi.name=CLIProxyAPI",
      "-c",
      "model_providers.cliproxyapi.base_url=#{v1}",
      "-c",
      "model_providers.cliproxyapi.env_key=CLIPROXYAPI_API_KEY",
      "-c",
      "model_providers.cliproxyapi.wire_api=responses"
    ]
  end

  def proxy_args(_driver, _gateway_url), do: []

  # --- Proxy resolution helpers ----------------------------------------------------------

  defp app_env_proxy do
    case Application.get_env(:hal_c2, :review_sandbox_proxy) do
      %{base: _, key: _} = map -> map
      %{"base" => _, "key" => _} = map -> map
      _ -> nil
    end
  end

  defp plugin_proxy, do: HalC2.Plugins.ProviderRoutes.proxy("cliproxyapi")

  defp route_proxy(instance) when is_binary(instance) do
    case HalC2.Plugins.ProviderRoutes.get(instance) do
      %{plugin_id: "cliproxyapi", route: route} -> extract_proxy_from_route(route)
      _ -> nil
    end
  end

  defp route_proxy(_), do: nil

  defp any_cliproxyapi_route do
    HalC2.Plugins.ProviderRoutes.all()
    |> Enum.find_value(fn
      {_id, %{plugin_id: "cliproxyapi", route: route}} -> extract_proxy_from_route(route)
      _ -> nil
    end)
  end

  defp extract_proxy_from_route(route) when is_map(route) do
    env = Map.get(route, "env") || %{}

    args =
      List.wrap(Map.get(route, "prependLaunchArgs")) ++
        List.wrap(Map.get(route, "appendLaunchArgs"))

    base =
      Map.get(route, "proxyBase") ||
        base_from_env(env) ||
        base_from_launch_args(args)

    key = key_from_env(env)
    if is_binary(base) and is_binary(key), do: %{base: base, key: key}, else: nil
  end

  defp extract_proxy_from_route(_), do: nil

  defp settings_instance_proxy(instance) when is_binary(instance) do
    case get_in(HalC2.Settings.settings(), ["providerInstances", instance]) do
      %{} = config ->
        if String.starts_with?(instance, "plugin_cliproxyapi_") do
          extract_proxy_from_instance(instance, config)
        end

      _ ->
        nil
    end
  end

  defp settings_instance_proxy(_), do: nil

  defp any_settings_cliproxyapi_proxy do
    instances = get_in(HalC2.Settings.settings(), ["providerInstances"]) || %{}

    Enum.find_value(instances, fn
      {"plugin_cliproxyapi_" <> _ = id, %{} = config} ->
        if Map.get(config, "enabled", true) != false,
          do: extract_proxy_from_instance(id, config),
          else: nil

      _ ->
        nil
    end)
  end

  # A standalone instance keeps its variables in `environment` (secrets resolved by
  # `HalC2.Settings.instance_env/1`, as its runtime launches with) and Codex's proxy in
  # its `config.launchArgs` string.
  defp extract_proxy_from_instance(id, config) when is_map(config) do
    env = HalC2.Settings.instance_env(id)
    args = launch_args_list(get_in(config, ["config", "launchArgs"]))
    base = base_from_env(env) || base_from_launch_args(args)
    key = key_from_env(env)
    if is_binary(base) and is_binary(key), do: %{base: base, key: key}, else: nil
  end

  defp launch_args_list(args) when is_binary(args), do: OptionParser.split(args)
  defp launch_args_list(args) when is_list(args), do: args
  defp launch_args_list(_), do: []

  defp base_from_env(env) when is_map(env) do
    ~w(ANTHROPIC_BASE_URL GOOGLE_GEMINI_BASE_URL GEMINI_BASE_URL OPENAI_BASE_URL KIMI_BASE_URL XAI_BASE_URL)
    |> Enum.find_value(fn var ->
      case Map.get(env, var) do
        val when is_binary(val) and val != "" -> strip_v1_suffix(val)
        _ -> nil
      end
    end)
  end

  defp base_from_env(_), do: nil

  defp base_from_launch_args(args) when is_list(args) do
    Enum.find_value(args, fn
      "model_providers.cliproxyapi.base_url=" <> url -> strip_v1_suffix(url)
      _ -> nil
    end)
  end

  defp key_from_env(env) when is_map(env) do
    ~w(CLIPROXYAPI_API_KEY ANTHROPIC_AUTH_TOKEN OPENAI_API_KEY GEMINI_API_KEY KIMI_API_KEY XAI_API_KEY ANTHROPIC_API_KEY)
    |> Enum.find_value(fn var ->
      case Map.get(env, var) do
        val when is_binary(val) and val != "" -> val
        _ -> nil
      end
    end)
  end

  defp key_from_env(_), do: nil

  defp strip_v1_suffix(url) do
    trimmed = url |> String.trim() |> String.trim_trailing("/")

    if String.ends_with?(trimmed, "/v1"),
      do: String.replace_suffix(trimmed, "/v1", ""),
      else: trimmed
  end

  defp normalize_proxy(%{base: base, key: key}), do: validate_proxy_pair(base, key)
  defp normalize_proxy(%{"base" => base, "key" => key}), do: validate_proxy_pair(base, key)
  defp normalize_proxy(_), do: nil

  defp validate_proxy_pair(base, key) when is_binary(base) and is_binary(key) do
    trimmed_base = base |> String.trim() |> String.trim_trailing("/")
    trimmed_key = String.trim(key)

    with true <- trimmed_key != "" and not String.contains?(key, <<0>>),
         %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil}
         when scheme in ["http", "https"] and is_binary(host) and host != "" <-
           URI.parse(trimmed_base) do
      %{base: trimmed_base, key: key}
    else
      _ -> nil
    end
  end

  defp validate_proxy_pair(_, _), do: nil

  # --- Ephemeral review home -------------------------------------------------------------

  # Only creates private directories inside `HalC2.Paths.cache_dir()/review-sandboxes`.
  # sobelow_skip ["Traversal.FileModule"]
  defp prepare_review_home(driver) do
    id = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    dir = Path.join([HalC2.Paths.cache_dir(), "review-sandboxes", id])

    subdirs = [
      ".claude",
      ".codex",
      ".gemini",
      ".pi",
      ".grok",
      ".config",
      ".local/share",
      ".cache",
      ".local/state"
    ]

    with :ok <- mkdir_private(dir),
         :ok <- Enum.reduce_while(subdirs, :ok, &mkdir_child(dir, &1, &2)),
         :ok <- seed_driver_config(driver, dir) do
      {:ok, dir}
    else
      {:error, reason} ->
        cleanup_review_home(dir)
        {:error, "Could not prepare isolated review home: #{reason}"}
    end
  end

  # Antigravity defaults to Google OAuth unless its settings.json selects
  # `gemini-api-key`. Pre-seeding inside the ephemeral review home routes it
  # cleanly through our CLIProxyAPI gateway without touching host profiles.
  # sobelow_skip ["Traversal.FileModule"]
  defp seed_driver_config("antigravity", review_home) do
    agy_dir = Path.join([review_home, ".gemini", "antigravity-acp"])
    settings = Path.join(agy_dir, "settings.json")

    with :ok <- mkdir_private(agy_dir),
         :ok <- File.write(settings, JSON.encode!(%{"auth" => %{"type" => "gemini-api-key"}})) do
      _ = File.chmod(settings, 0o600)
      :ok
    else
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  defp seed_driver_config(_driver, _review_home), do: :ok

  defp mkdir_child(base, sub, :ok),
    do:
      case(mkdir_private(Path.join(base, sub)),
        do: (
          :ok -> {:cont, :ok}
          err -> {:halt, err}
        )
      )

  defp mkdir_private(path) do
    HalC2.Paths.mkdir_private!(path)
    :ok
  rescue
    error in File.Error -> {:error, Exception.message(error)}
  end

  # Only removes an ephemeral review home created under `cache_dir()/review-sandboxes`.
  defp cleanup_review_home(path) when is_binary(path) and path != "" do
    root = Path.expand(Path.join(HalC2.Paths.cache_dir(), "review-sandboxes"))
    expanded = Path.expand(path)

    if expanded != root and String.starts_with?(expanded, root <> "/"),
      do: HalC2.Paths.remove_tree(expanded),
      else: :ok
  end

  defp cleanup_review_home(_), do: :ok

  # --- GenServer ------------------------------------------------------------------------

  @impl true
  def init(_opts) do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    end

    {:ok, %{timers: %{}, spent: %{}}, {:continue, :reclaim}}
  end

  # A binding, its deadline timer and its spend live in this process, so a restart of it
  # (or of the MC) loses them while the review may still run. Each open lease leaves a
  # file the sandbox cannot see (`lease_path/1`); the leases found here were lost, and
  # their reviews are stopped, latched closed with "restart", and cleaned up.
  # Reads and removes only the MC's own `leases_dir/0` entries.
  # sobelow_skip ["Traversal.FileModule"]
  @impl true
  def handle_continue(:reclaim, state) do
    for lease <- Path.wildcard(Path.join(leases_dir(), "*.json")) do
      with {:ok, body} <- File.read(lease),
           {:ok, %{"thread" => thread_id} = record} when is_binary(thread_id) <-
             JSON.decode(body) do
        owner = record["owner"]
        if is_binary(owner), do: :ets.insert_new(@table, {{:opener, thread_id}, owner})
        :ets.insert(@table, {{:closed, thread_id}, true})
        :ets.insert_new(@table, {{:ended, thread_id}, "restart"})
        stop_review(thread_id, owner, "restart", record["home"], record["scratch"])
        Process.send_after(self(), {:forget, thread_id}, @forget_ms)
      else
        _ -> File.rm(lease)
      end
    end

    {:noreply, state}
  end

  @impl true
  def handle_call(:settle, _from, state), do: {:reply, :ok, state}

  def handle_call({:prepare, thread_id, owner}, _from, state) do
    case check_owner(thread_id, owner) do
      :ok ->
        if closed?(thread_id) do
          {:reply, {:error, "The review was stopped before its sandbox was made."}, state}
        else
          :ets.insert_new(@table, {{:opener, thread_id}, owner})
          {:reply, :ok, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:commit, thread_id, owner, binding, timeout_ms}, _from, state) do
    case check_owner(thread_id, owner) do
      :ok ->
        with false <- closed?(thread_id),
             :ok <- write_lease(thread_id, owner, binding) do
          # If re-opening a previously open sandbox on the same thread, revoke its old token/home.
          case binding(thread_id) do
            %{gateway_token: old_token, review_home: old_home} ->
              :ets.delete(@table, {:gateway, old_token})
              hang_up(thread_id, old_token)
              cleanup_review_home(old_home)

            _ ->
              :ok
          end

          :ets.insert(@table, {{:opener, thread_id}, owner})
          :ets.insert(@table, {{:binding, thread_id}, binding})

          :ets.insert(
            @table,
            {{:gateway, binding.gateway_token},
             %{
               thread_id: thread_id,
               base: binding.upstream.base,
               key: binding.upstream.key,
               deadline: binding.deadline
             }}
          )

          # The replacement lease has its own budget, and its own deadline: an expiry
          # the old one's timer already queued names the old token, and is ignored.
          state = cancel_timer(state, thread_id)
          expire = {:expire, thread_id, binding.gateway_token}
          ref = Process.send_after(self(), expire, timeout_ms)
          measure_after(0, thread_id, binding.gateway_token)

          state = %{
            state
            | timers: Map.put(state.timers, thread_id, ref),
              spent: Map.delete(state.spent, thread_id)
          }

          {:reply, :ok, state}
        else
          true -> {:reply, {:error, "The review was stopped before its sandbox was made."}, state}
          {:error, reason} -> {:reply, {:error, reason}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:close, thread_id, reason, owner}, _from, state) do
    case check_owner(thread_id, owner) do
      :ok ->
        {:reply, :ok, do_close(state, thread_id, reason, owner)}

      {:error, message} ->
        {:reply, {:error, message}, state}
    end
  end

  @impl true
  def handle_cast({:spent, thread_id, key, count}, state),
    do: {:noreply, spend(state, thread_id, &Map.put(&1, key, count))}

  def handle_cast({:charged, thread_id, token, tokens}, state) do
    case binding(thread_id) do
      %{gateway_token: ^token} ->
        charge = &Map.update(&1, @calls, tokens, fn n -> n + tokens end)
        {:noreply, spend(state, thread_id, charge)}

      _ ->
        {:noreply, state}
    end
  end

  defp spend(state, thread_id, update) do
    case binding(thread_id) do
      %{tokens: limit, owner: owner} when limit > 0 ->
        next = update.(Map.get(state.spent, thread_id, %{}))
        state = %{state | spent: Map.put(state.spent, thread_id, next)}
        {calls, counts} = Map.pop(next, @calls, 0)

        if max(calls, counts |> Map.values() |> Enum.sum()) > limit,
          do: do_close(state, thread_id, "tokens", owner),
          else: state

      _ ->
        state
    end
  end

  @impl true
  def handle_info({:expire, thread_id, token}, state) do
    case binding(thread_id) do
      %{owner: owner, gateway_token: ^token} ->
        {:noreply, do_close(state, thread_id, "time", owner)}

      nil ->
        {:noreply, %{state | timers: Map.delete(state.timers, thread_id)}}

      _replaced ->
        {:noreply, state}
    end
  end

  # Measured apart from this process, which every review's calls go through. The token
  # tells a reopened review's measurements from the last one's.
  def handle_info({:measure, thread_id, token}, state) do
    with %{gateway_token: ^token, spec: spec, filled: filled} <- binding(thread_id) do
      server = self()

      Task.start(fn ->
        {ms, exceeded} = :timer.tc(fn -> exceeded(spec, filled) end, :millisecond)
        send(server, {:measured, thread_id, token, exceeded, ms})
      end)
    end

    {:noreply, state}
  end

  def handle_info({:measured, thread_id, token, exceeded, ms}, state) do
    case binding(thread_id) do
      %{gateway_token: ^token, owner: owner} when is_binary(exceeded) ->
        {:noreply, do_close(state, thread_id, exceeded, owner)}

      %{gateway_token: ^token} ->
        measure_after(ms, thread_id, token)
        {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:forget, thread_id}, state) do
    if binding(thread_id) == nil do
      :ets.delete(@table, {:ended, thread_id})
      :ets.delete(@table, {:closed, thread_id})
      :ets.delete(@table, {:opener, thread_id})
    end

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp measure_after(ms, thread_id, token),
    do: Process.send_after(self(), {:measure, thread_id, token}, Storage.pause(ms))

  # A measurement that fails says nothing of the review; the next one may, but a review
  # nothing can measure is not left running. One that does not end in time is not tried
  # again: what the agent wrote may be why.
  defp exceeded(spec, filled, tries \\ @measure_tries) do
    case measured(fn -> Storage.exceeded(spec, filled) end) do
      {:ok, exceeded} ->
        exceeded

      :failed when tries > 1 ->
        Process.sleep(Storage.pause(0))
        exceeded(spec, filled, tries - 1)

      _unmeasured ->
        "unmeasured"
    end
  end

  # What the review's folders hold as it opens, which its limits count from.
  defp filled(spec) do
    with unmeasured when unmeasured in [:failed, :late] <-
           measured(fn -> Storage.measure(spec) end),
         do: {:error, "This machine could not measure the review's storage, so it did not open."}
  end

  # What `fun` returns, in a process of its own that has only as long as one measurement
  # may take: `:late` when it took longer, `:failed` when it raised.
  defp measured(fun) do
    {pid, ref} = spawn_monitor(fn -> exit({:measured, fun.()}) end)

    receive do
      {:DOWN, ^ref, _, _, {:measured, result}} -> {:ok, result}
      {:DOWN, ^ref, _, _, _raised} -> :failed
    after
      Storage.limits().measure_ms ->
        Process.demonitor(ref, [:flush])
        Process.exit(pid, :kill)
        :late
    end
  end

  defp do_close(state, thread_id, reason, owner) do
    if is_binary(owner), do: :ets.insert_new(@table, {{:opener, thread_id}, owner})
    :ets.insert(@table, {{:closed, thread_id}, true})

    if is_binary(reason) and reason != "" do
      :ets.insert_new(@table, {{:ended, thread_id}, reason})
    end

    prev = binding(thread_id)
    :ets.delete(@table, {:binding, thread_id})

    if match?(%{gateway_token: _}, prev) do
      :ets.delete(@table, {:gateway, prev.gateway_token})
    end

    hang_up(thread_id, :_)

    state = cancel_timer(state, thread_id)
    state = %{state | spent: Map.delete(state.spent, thread_id)}

    # Tear down the thread's egress proxy listener AND active tunnels immediately so
    # an over-budget or timed-out review cannot make another network connection.
    _ = Proxy.close_thread(thread_id)

    effective_owner = owner || (is_map(prev) && prev.owner) || opener(thread_id)

    if prev != nil,
      do: stop_review(thread_id, effective_owner, reason, prev.review_home, scratch(prev))

    Process.send_after(self(), {:forget, thread_id}, @forget_ms)
    state
  end

  # Ends the gateway's requests made with `token` (`:_` for any) now, not when their
  # upstream next answers.
  defp hang_up(thread_id, token) do
    for [pid] <- :ets.match(@table, {{:watch, thread_id, :"$1"}, token}) do
      :ets.delete(@table, {:watch, thread_id, pid})
      send(pid, {:review_sandbox_closed, thread_id})
    end
  end

  # The thread's scratch folder as the sandbox was granted it. The user may since have
  # chosen another place for temporary files.
  defp scratch(%{spec: spec, review_home: home}),
    do: Enum.find(spec.writable, &(&1 != Path.expand(home)))

  # Stops the review's active turn (on a report, a limit or a lost lease) and ALL its subprocesses
  # (durable + non-durable) asynchronously, so ReviewSandbox never deadlocks with
  # Orchestration, then wipes review_home and the thread's scratch folder, which no later
  # turn uses. Its lease file goes last, and only once the programs are killed and both
  # folders are gone (absent ones included): an MC that goes down first, or a folder that
  # would not go, leaves the lease for the next boot to stop the review again. Its receipt
  # is `[:hal_c2, :review_sandbox, :stopped]`, with the thread and whether the lease went
  # (`cleared`). The lease path is `lease_path/1`'s.
  # sobelow_skip ["Traversal.FileModule"]
  defp stop_review(thread_id, owner, reason, review_home, scratch) do
    Task.start(fn ->
      # The turn's stop is best effort (an MC still starting has no streams to ask), and
      # short: an agent that ignores it works on until the kill below, which ends its
      # programs either way, and only that keeps or frees the lease.
      if is_binary(owner) and reason in ~w(reported time tokens storage unmeasured disk restart) do
        try do
          _ = HalC2.Orchestration.stop_plugin_thread(thread_id, owner, @stop_ms)
        rescue
          _ -> :ok
        catch
          _, _ -> :ok
        end
      end

      stopped =
        try do
          _ = Proxy.close_thread(thread_id)
          _ = HalC2.Subprocess.kill_thread(thread_id)
          true
        rescue
          _ -> false
        catch
          _, _ -> false
        end

      emptied = HalC2.Scratch.remove_thread_dir(thread_id, scratch) == :ok
      cleared = cleanup_review_home(review_home) == :ok and emptied and stopped
      if cleared, do: File.rm(lease_path(thread_id))

      :telemetry.execute([:hal_c2, :review_sandbox, :stopped], %{}, %{
        thread_id: thread_id,
        cleared: cleared
      })
    end)
  end

  defp leases_dir, do: Path.join(HalC2.Paths.cache_dir(), "review-leases")

  defp lease_path(thread_id),
    do: Path.join(leases_dir(), Base.url_encode64(thread_id, padding: false) <> ".json")

  # The lease's record for `handle_continue(:reclaim, _)`, outside review_home so the
  # agent in the sandbox cannot rewrite it. A review without one would outlive a restart
  # unseen, so it does not open; the rename keeps a reopened thread's last one whole.
  # Writes only `lease_path/1`, the MC's cache plus the url-encoded thread id.
  # sobelow_skip ["Traversal.FileModule"]
  defp write_lease(thread_id, owner, binding) do
    path = lease_path(thread_id)
    partial = path <> ".partial"

    record =
      JSON.encode!(%{
        thread: thread_id,
        owner: owner,
        home: binding.review_home,
        scratch: scratch(binding)
      })

    with :ok <- mkdir_private(leases_dir()),
         :ok <- File.write(partial, record),
         :ok <- File.chmod(partial, 0o600),
         :ok <- File.rename(partial, path) do
      :ok
    else
      {:error, reason} ->
        _ = File.rm(partial)
        reason = if is_binary(reason), do: reason, else: :file.format_error(reason)
        {:error, "The review's lease could not be recorded (#{reason}), so it did not open."}
    end
  end

  defp check_owner(_thread_id, nil), do: :ok

  defp check_owner(thread_id, owner) do
    case opener(thread_id) do
      nil ->
        :ok

      ^owner ->
        :ok

      other ->
        {:error, "Thread #{thread_id}'s review sandbox is owned by #{other}, not #{owner}."}
    end
  end

  # The rows under `key`, or none once the table is gone: it dies with this process, even
  # between a check that it is there and the read.
  defp lookup(key) do
    :ets.lookup(@table, key)
  rescue
    ArgumentError -> []
  end

  defp closed?(thread_id) do
    case lookup({:closed, thread_id}) do
      [{_, true}] -> true
      _ -> false
    end
  end

  defp cancel_timer(state, thread_id) do
    case Map.pop(state.timers, thread_id) do
      {nil, timers} ->
        %{state | timers: timers}

      {ref, timers} ->
        Process.cancel_timer(ref)
        %{state | timers: timers}
    end
  end

  defp resolve_driver(id) when is_binary(id) do
    cond do
      id in @drivers ->
        id

      HalC2.Acp.agent?(id) ->
        driver = HalC2.Acp.driver(id)
        if driver in @drivers, do: driver, else: "acpRegistry"

      true ->
        driver = HalC2.Orchestration.driver_for(id)
        if driver in @drivers, do: driver, else: resolve_secondary_driver(driver)
    end
  end

  defp resolve_driver(_), do: nil

  defp resolve_secondary_driver(driver) when is_binary(driver) do
    if HalC2.Acp.agent?(driver), do: "acpRegistry", else: driver
  end

  defp resolve_secondary_driver(other), do: other

  defp driver_name("claudeAgent"), do: "Claude"
  defp driver_name("codex"), do: "Codex"
  defp driver_name("antigravity"), do: "Antigravity"
  defp driver_name("opencode"), do: "OpenCode"
  defp driver_name("cursor"), do: "Cursor"
  defp driver_name("grok"), do: "Grok"
  defp driver_name("pi"), do: "Pi"
  defp driver_name("muse"), do: "Muse"
  defp driver_name("acpRegistry"), do: "this ACP agent"
  defp driver_name(other), do: to_string(other)

  defp now, do: System.system_time(:second)
end
