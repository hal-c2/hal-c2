defmodule HalC2.ReviewSandbox do
  @moduledoc """
  Code-review sandboxes backed by HAL-C2's built-in `HalC2.AgentSandbox` (`"os"`
  Bubblewrap/Seatbelt or Linux KVM `"microvm"`).

  Unlike `HalC2.OpenShell.Review` (which runs Claude or Codex inside an OpenShell
  container over an exec stream), every built-in agent whose runtime supports
  `:contain` (`codex`, `claudeAgent`, `antigravity`, `opencode`, `cursor`, `grok`,
  `pi`, `muse`, `acpRegistry`) can review inside an `AgentSandbox` using its normal
  sign-in, API key, or local proxy route (such as CLIProxyAPI on the OS tier).

  Isolation is hardened specifically for untrusted pull requests
  (`HalC2.AgentSandbox.review_spec/1`):
  - Egress allows ONLY the provider's model hosts and allowed loopback ports (the
    MC's MCP port for `code_review_report` plus any loopback provider route); git
    forges are excluded.
  - No SSH agent socket, `known_hosts`, `GIT_SSH_COMMAND`, `.gitconfig`,
    `.config/git`, `<data_dir>/providers`, or `Attachments.dir()`.
  - Forge/SSH env vars (`GH_TOKEN`, `GITHUB_TOKEN`, `FORGEJO_TOKEN`, `GITLAB_TOKEN`,
    `SSH_AUTH_SOCK`, `SSH_AGENT_PID`) are stripped and host git config disabled.
  - The shared bare git clone is mounted read-only while the detached worktree is
    writable so `git diff` / `git show` / `git status` work without allowing PR code
    to tamper with shared refs, objects, config, or hooks.

  Bindings live strictly in memory (ETS): after an MC restart, a closed sandbox, an
  expired deadline, or an exceeded token budget, `for_turn/1` refuses fail-closed and
  never falls back to running bare.
  """

  use GenServer

  import Kernel, except: [binding: 1]

  alias HalC2.AgentSandbox
  alias HalC2.AgentSandbox.Proxy

  require Logger

  @table __MODULE__
  @forget_ms :timer.hours(1)

  # Every built-in driver whose runtime honours `:contain` (`HalC2.Orchestration.session_registry/1`).
  @drivers ~w(codex claudeAgent antigravity opencode cursor grok pi muse acpRegistry)
  @tiers ~w(os microvm)

  # Environment variables that may carry a loopback model proxy URL (e.g. CLIProxyAPI).
  @route_url_vars ~w(ANTHROPIC_BASE_URL OPENAI_BASE_URL OPENAI_API_BASE GEMINI_BASE_URL
                     GOOGLE_GEMINI_BASE_URL XAI_BASE_URL)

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

  @doc "Whether this machine can run `tier` (`\"os\"` or `\"microvm\"`)."
  @spec check(String.t()) :: {:ok, module} | {:error, String.t()}
  def check(tier \\ "os")
  def check(tier) when tier in @tiers, do: AgentSandbox.machine(tier)
  def check(tier), do: {:error, "Unknown agent sandbox tier: #{inspect(tier)}."}

  @doc "Whether this machine can open a review sandbox of `tier` now."
  @spec ready?(String.t()) :: boolean
  def ready?(tier \\ "os"), do: match?({:ok, _}, check(tier))

  @doc "Readiness map for UI settings: `%{\"ready\" => boolean, \"driver\" | \"reason\" => string}`."
  @spec machine_status(String.t()) :: map
  def machine_status(tier) when tier in @tiers do
    case check(tier) do
      {:ok, driver} ->
        %{
          "ready" => true,
          "driver" => driver |> Module.split() |> List.last() |> String.downcase()
        }

      {:error, reason} ->
        %{"ready" => false, "reason" => reason}
    end
  end

  def machine_status(tier),
    do: %{"ready" => false, "reason" => "Unknown sandbox tier: #{inspect(tier)}."}

  @doc "The live binding of review-sandboxed thread `thread_id`, or nil."
  def binding(thread_id) do
    case :ets.whereis(@table) != :undefined and :ets.lookup(@table, {:binding, thread_id}) do
      [{_, binding}] -> binding
      _ -> nil
    end
  end

  @doc """
  The plugin that opened or closed the AgentSandbox review of `thread_id` first,
  which alone may open or close it from then on, or nil.
  """
  def opener(thread_id) do
    case :ets.whereis(@table) != :undefined and :ets.lookup(@table, {:opener, thread_id}) do
      [{_, owner}] -> owner
      _ -> nil
    end
  end

  @doc "Why the review sandbox of `thread_id` was closed, or nil (`\"time\"`, `\"tokens\"`, ...)."
  def ended(thread_id) do
    case :ets.whereis(@table) != :undefined and :ets.lookup(@table, {:ended, thread_id}) do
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
  def ended_text(_other), do: "The review's sandbox is gone."

  @doc """
  Opens a hardened `HalC2.AgentSandbox` for `thread_id`.

  Expected keys in `spec`:
  - `:thread_id` (required): thread id
  - `:owner` (required): owning plugin id
  - `:driver` (required): provider driver id (`"antigravity"`, `"claudeAgent"`, `"codex"`, ...)
  - `:workspace` or `:checkout` (required): detached PR worktree path
  - `:instance` (optional): provider instance id (defaults to `:driver`)
  - `:tier` (optional): `"os"` (default) or `"microvm"`
  - `:minutes` (optional): time limit in minutes (default 60)
  - `:tokens` (optional): token budget (0 or nil = unlimited)
  """
  @spec open(map) :: {:ok, %{sandbox: String.t(), deadline: integer}} | {:error, String.t()}
  def open(%{thread_id: thread_id, owner: owner} = args)
      when is_binary(thread_id) and is_binary(owner) do
    instance = Map.get(args, :instance) || Map.get(args, :driver)
    driver = Map.get(args, :driver) || resolve_driver(instance)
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
        with :ok <- GenServer.call(__MODULE__, {:prepare, thread_id, owner}),
             loopback = route_loopback_ports(instance),
             {:ok, sandbox_spec} <-
               AgentSandbox.review_spec(%{
                 provider: driver,
                 workspace: workspace,
                 clone: clone,
                 thread_id: thread_id,
                 tier: tier,
                 loopback_ports: loopback
               }) do
          deadline = now() + max(round(minutes * 60), 1)
          timeout_ms = max(round(minutes * 60_000), 1_000)

          binding = %{
            thread_id: thread_id,
            owner: owner,
            driver: driver,
            instance: instance,
            tier: tier,
            spec: sandbox_spec,
            deadline: deadline,
            tokens: if(is_number(tokens) and tokens > 0, do: trunc(tokens), else: 0),
            spent: %{}
          }

          case GenServer.call(__MODULE__, {:commit, thread_id, owner, binding, timeout_ms}) do
            :ok ->
              {:ok, %{sandbox: "agent:#{tier}:#{thread_id}", deadline: deadline}}

            {:error, reason} ->
              Proxy.close_thread(thread_id)
              {:error, reason}
          end
        end
    end
  end

  def open(_args), do: {:error, "The review sandbox requires a thread, owner, and provider."}

  @doc """
  The `HalC2.AgentSandbox.spec()` for a `review_sandbox` turn, or `{:error, message}`
  (fail-closed: never falls back to running bare).
  """
  @spec for_turn(map) :: {:ok, AgentSandbox.spec()} | {:error, String.t()}
  def for_turn(%{ids: %{thread: thread_id, driver: driver} = ids}) do
    instance = Map.get(ids, :instance)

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
  Records cumulative tokens spent by `thread_id` under `key` (e.g. session or subagent id).
  If the sum exceeds the sandbox's `sandboxTokens` budget, closes the sandbox with `"tokens"`.
  No-op for threads without an active AgentSandbox review binding.
  """
  @spec spent(String.t(), term, number) :: :ok
  def spent(thread_id, key, count)
      when is_binary(thread_id) and is_number(count) and count > 0 do
    case binding(thread_id) do
      %{tokens: limit} when limit > 0 ->
        if server = Process.whereis(__MODULE__) do
          GenServer.cast(server, {:spent, thread_id, key, trunc(count)})
        end

        :ok

      _ ->
        :ok
    end
  end

  def spent(_thread_id, _key, _count), do: :ok

  @doc """
  Closes the review sandbox of `thread_id`, immediately tearing down its egress proxy
  listener and stopping any running agent process. Safe to call before `open/1` (prevents
  a concurrent `open/1` from succeeding).
  """
  @spec close(String.t(), String.t() | nil, String.t() | nil) :: :ok | {:error, String.t()}
  def close(thread_id, reason \\ nil, owner \\ nil) when is_binary(thread_id) do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      server -> GenServer.call(server, {:close, thread_id, reason, owner}, 10_000)
    end
  catch
    :exit, _ -> :ok
  end

  @doc """
  Loopback ports (e.g. CLIProxyAPI on `127.0.0.1:8317`) configured for `instance` via
  `HalC2.Plugins.ProviderRoutes` or `providerInstances[instance]` settings.
  """
  @spec route_loopback_ports(String.t()) :: [pos_integer]
  def route_loopback_ports(instance) when is_binary(instance) do
    route_urls =
      case HalC2.Plugins.ProviderRoutes.get(instance) do
        %{route: route} -> urls_from_route(route)
        _ -> []
      end

    instance_urls =
      case get_in(HalC2.Settings.settings(), ["providerInstances", instance]) do
        %{} = config -> urls_from_instance(config)
        _ -> []
      end

    (route_urls ++ instance_urls)
    |> Enum.flat_map(&loopback_port/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  def route_loopback_ports(_instance), do: []

  defp urls_from_route(route) when is_map(route) do
    env = Map.get(route, "env") || Map.get(route, :env) || %{}

    env_urls =
      if is_map(env) do
        for {k, v} <- env,
            to_string(k) in @route_url_vars or String.ends_with?(to_string(k), "_BASE_URL"),
            is_binary(v),
            do: v
      else
        []
      end

    base =
      for key <- ["baseUrl", "base_url", :baseUrl, :base_url],
          val = Map.get(route, key),
          is_binary(val),
          do: val

    env_urls ++ base
  end

  defp urls_from_route(_), do: []

  defp urls_from_instance(config) do
    env = Map.get(config, "env") || %{}

    env_urls =
      if is_map(env) do
        for {k, v} <- env,
            is_binary(k) and (k in @route_url_vars or String.ends_with?(k, "_BASE_URL")),
            is_binary(v),
            do: v
      else
        []
      end

    base =
      for key <- ~w(baseUrl apiBaseUrl),
          val = Map.get(config, key),
          is_binary(val),
          do: val

    env_urls ++ base
  end

  defp loopback_port(url) when is_binary(url) do
    case URI.parse(String.trim(url)) do
      %URI{scheme: scheme, host: host, port: port}
      when scheme in ["http", "https"] and host in ["127.0.0.1", "localhost", "::1"] and
             is_integer(port) and port in 1..65_535 ->
        [port]

      _ ->
        []
    end
  end

  defp loopback_port(_), do: []

  # --- GenServer ------------------------------------------------------------------------

  @impl true
  def init(_opts) do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    end

    {:ok, %{timers: %{}, spent: %{}}}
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
    cond do
      check_owner(thread_id, owner) != :ok ->
        {:reply, {:error, "Thread #{thread_id}'s sandbox belongs to another plugin."}, state}

      closed?(thread_id) ->
        {:reply, {:error, "The review was stopped before its sandbox was made."}, state}

      true ->
        state = cancel_timer(state, thread_id)
        timer = Process.send_after(self(), {:deadline, thread_id}, timeout_ms)
        :ets.insert(@table, {{:binding, thread_id}, binding})
        :ets.insert_new(@table, {{:opener, thread_id}, owner})
        {:reply, :ok, %{state | timers: Map.put(state.timers, thread_id, timer)}}
    end
  end

  def handle_call({:close, thread_id, reason, owner}, _from, state) do
    case check_owner(thread_id, owner) do
      :ok ->
        if owner, do: :ets.insert_new(@table, {{:opener, thread_id}, owner})
        state = do_close(state, thread_id, reason, owner)
        {:reply, :ok, state}

      {:error, msg} ->
        {:reply, {:error, msg}, state}
    end
  end

  @impl true
  def handle_cast({:spent, thread_id, key, count}, state) do
    case binding(thread_id) do
      %{tokens: limit, owner: owner} when limit > 0 ->
        per_thread = Map.get(state.spent, thread_id, %{})
        updated = Map.update(per_thread, key, count, &max(&1, count))
        total = updated |> Map.values() |> Enum.sum()
        state = %{state | spent: Map.put(state.spent, thread_id, updated)}

        if total > limit do
          Logger.info(
            "review sandbox: closing #{thread_id} after #{total} tokens (limit #{limit})"
          )

          {:noreply, do_close(state, thread_id, "tokens", owner)}
        else
          {:noreply, state}
        end

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:deadline, thread_id}, state) do
    case binding(thread_id) do
      %{owner: owner} ->
        Logger.info("review sandbox: closing #{thread_id} at deadline")
        {:noreply, do_close(state, thread_id, "time", owner)}

      nil ->
        {:noreply, %{state | timers: Map.delete(state.timers, thread_id)}}
    end
  end

  def handle_info({:forget, thread_id}, state) do
    if binding(thread_id) == nil do
      :ets.delete(@table, {:ended, thread_id})
      :ets.delete(@table, {:opener, thread_id})
      :ets.delete(@table, {:closed, thread_id})
    end

    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp do_close(state, thread_id, reason, owner) do
    had_binding = binding(thread_id)
    effective_owner = owner || (had_binding && had_binding.owner) || opener(thread_id)
    state = cancel_timer(state, thread_id)
    state = %{state | spent: Map.delete(state.spent, thread_id)}

    :ets.delete(@table, {:binding, thread_id})
    :ets.insert(@table, {{:closed, thread_id}, true})

    if is_binary(reason) and reason != "" do
      :ets.insert_new(@table, {{:ended, thread_id}, reason})
    end

    Process.send_after(self(), {:forget, thread_id}, @forget_ms)

    # Immediately sever outbound network access for this thread.
    Proxy.close_thread(thread_id)

    # Stop active turns / durable subprocesses asynchronously so ReviewSandbox never
    # deadlocks against Orchestration.
    if had_binding != nil do
      Task.start(fn ->
        try do
          if is_binary(effective_owner) and reason in ~w(time tokens) do
            _ = HalC2.Orchestration.stop_plugin_thread(thread_id, effective_owner)
          end

          _ = HalC2.Subprocess.Durable.kill_thread(thread_id)
        rescue
          _ -> :ok
        catch
          _, _ -> :ok
        end
      end)
    end

    state
  end

  defp check_owner(_thread_id, nil), do: :ok

  defp check_owner(thread_id, owner) do
    case opener(thread_id) do
      nil -> :ok
      ^owner -> :ok
      _other -> {:error, "Thread #{thread_id}'s sandbox belongs to another plugin."}
    end
  end

  defp closed?(thread_id) do
    case :ets.lookup(@table, {:closed, thread_id}) do
      [{_, true}] -> true
      _ -> false
    end
  end

  defp cancel_timer(state, thread_id) do
    case Map.pop(state.timers, thread_id) do
      {nil, _} ->
        state

      {ref, timers} ->
        Process.cancel_timer(ref)
        %{state | timers: timers}
    end
  end

  defp resolve_driver(instance) when is_binary(instance) do
    cond do
      supported?(instance) ->
        instance

      true ->
        case HalC2.Plugins.ProviderRoutes.get(instance) do
          %{route: %{"driver" => driver}} when is_binary(driver) ->
            driver

          %{route: %{driver: driver}} when is_binary(driver) ->
            driver

          _ ->
            case get_in(HalC2.Settings.settings(), ["providerInstances", instance]) do
              %{"driver" => driver} when is_binary(driver) -> driver
              _ -> instance
            end
        end
    end
  end

  defp resolve_driver(_instance), do: nil

  defp driver_name("claudeAgent"), do: "Claude"
  defp driver_name("codex"), do: "Codex"
  defp driver_name("antigravity"), do: "Antigravity"
  defp driver_name("opencode"), do: "OpenCode"
  defp driver_name("cursor"), do: "Cursor"
  defp driver_name("grok"), do: "Grok"
  defp driver_name("pi"), do: "Pi"
  defp driver_name("muse"), do: "Muse"
  defp driver_name("acpRegistry"), do: "ACP"
  defp driver_name(other), do: to_string(other)

  defp now, do: System.system_time(:second)
end
