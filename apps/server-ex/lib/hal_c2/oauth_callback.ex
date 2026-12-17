defmodule HalC2.OAuthCallback do
  @moduledoc """
  Temporary cluster-wide loopback HTTP callback listeners for OAuth redirect
  sign-ins.

  An OAuth provider redirects the user's browser to a fixed loopback
  `redirect_uri` such as `http://localhost:54545/callback?code=...&state=...`.
  When the user signs in from another machine in the HAL-C2 cluster — or from
  this machine — the browser lands on that machine's `localhost`, not
  necessarily the MC where the sign-in started.

  `start/1` starts a `Coordinator` on the originating MC and a loopback-only
  `Listener` on every connected MC in the cluster (`[node() | Node.list()]`).
  Whichever machine's browser hits `localhost:<port><path>` with the matching
  OAuth `state`, that MC's listener forwards the callback URL over Erlang
  distribution to the coordinator, which delivers it to the owner process and
  returns an HTML confirmation page to the browser.

  Every listener binds loopback (`127.0.0.1` and/or `::1`) only, refuses the
  MC's own reserved ports, ignores unrelated paths (such as `/favicon.ico`) and
  mismatched `state` values, and stops automatically when the sign-in finishes,
  is cancelled, times out, or the owner or cluster link goes away.
  """

  alias HalC2.OAuthCallback.{Coordinator, Listener}

  @registry HalC2.OAuthCallback.Registry
  @coordinators HalC2.OAuthCallback.Coordinators
  @listeners HalC2.OAuthCallback.Listeners
  @default_ttl_ms 10 * 60_000
  @max_ttl_ms 4_294_967_295
  @loopback_hosts ["localhost", "127.0.0.1", "::1"]

  def child_spec(_opts) do
    children = [
      {Registry, keys: :unique, name: @registry},
      {DynamicSupervisor, name: @coordinators, strategy: :one_for_one},
      {DynamicSupervisor, name: @listeners, strategy: :one_for_one}
    ]

    %{
      id: __MODULE__,
      type: :supervisor,
      start: {Supervisor, :start_link, [children, [strategy: :one_for_one, name: __MODULE__]]}
    }
  end

  @doc """
  Extracts `{:ok, %{host, port, path}}` from an OAuth authorization URL's
  loopback `redirect_uri` query parameter, or `:none` when the URL does not
  name an `http://localhost:<port>...`, `http://127.0.0.1:<port>...`, or
  `http://[::1]:<port>...` redirect with an explicit port.
  """
  @spec parse_redirect_uri(String.t() | nil) ::
          {:ok, %{host: String.t(), port: :inet.port_number(), path: String.t()}} | :none
  def parse_redirect_uri(url) when is_binary(url) do
    with %URI{query: query} when is_binary(query) <- URI.parse(url),
         redirect when is_binary(redirect) and redirect != "" <-
           query_param(query, "redirect_uri"),
         %URI{scheme: scheme, authority: authority, host: host, port: port, path: path}
         when is_binary(scheme) and is_binary(authority) and is_binary(host) and
                is_integer(port) and port in 1..65_535 <- URI.parse(redirect),
         true <- Regex.match?(~r/:\d+$/, authority),
         "http" <- String.downcase(scheme),
         host_down = String.downcase(host),
         true <- host_down in @loopback_hosts,
         {:ok, normalized_path} <- normalize_path(path) do
      {:ok, %{host: host_down, port: port, path: normalized_path}}
    else
      _ -> :none
    end
  end

  def parse_redirect_uri(_), do: :none

  @doc """
  Starts a cluster-wide loopback callback listener for one pending OAuth
  sign-in.

  Accepts a map or keyword list with:
    * `:state` — required non-empty OAuth `state` token to match
    * `:url` — OAuth authorization URL carrying a loopback `redirect_uri`, OR
      explicit `:port` (`0..65_535`), `:path` (default `"/"`), `:host` (default
      `"localhost"`)
    * `:owner` — process to receive `{:hal_c2_oauth_callback, ref, url}`
      (and `{:hal_c2_oauth_callback_closed, ref, reason}` if the wait ends
      without delivery; defaults to `self()`)
    * `:ttl_ms` — lifetime in ms before automatic cleanup (default 10 minutes,
      max `4_294_967_295`)
    * `:nodes` — cluster nodes to listen on (default `[node() | Node.list()]`)

  Returns `{:ok, %{ref: ref, nodes: [node()], port: port}}` when at least one
  MC bound the port, or `{:error, reason}`.
  """
  @spec start(map() | keyword()) ::
          {:ok, %{ref: reference(), nodes: [node()], port: :inet.port_number()}}
          | {:error, atom()}
  def start(opts) when is_list(opts), do: opts |> Map.new() |> start()

  def start(%{} = opts) do
    if Process.whereis(@coordinators) == nil do
      {:error, :not_running}
    else
      with {:ok, spec} <- normalize_spec(opts),
           {:ok, pid} <- DynamicSupervisor.start_child(@coordinators, {Coordinator, spec}) do
        Coordinator.info(pid)
      else
        {:error, {:shutdown, reason}} -> {:error, reason}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  def start(_), do: {:error, :invalid}

  @doc """
  Answers an active callback delivery from the owner process with `:ok`,
  `:pending` / `{:pending, message}`, or `{:error, message}`, which the
  listener renders to the user's browser before closing all cluster listeners
  for this sign-in.
  """
  @spec reply(reference() | nil, :ok | :pending | {:pending, String.t()} | {:error, String.t()}) ::
          :ok
  def reply(ref, result) when is_reference(ref) do
    case lookup_owned(ref) do
      {:ok, pid} -> Coordinator.reply(pid, result)
      :error -> :ok
    end
  end

  def reply(_, _), do: :ok

  @doc """
  Stops a callback coordinator owned by the caller and every cluster listener
  it owns, releasing their ports before returning. Safe to call on `nil` or an
  already-stopped ref.
  """
  @spec stop(reference() | nil) :: :ok
  def stop(ref) when is_reference(ref) do
    case lookup_owned(ref) do
      {:ok, pid} -> Coordinator.stop(pid)
      :error -> :ok
    end
  end

  def stop(_), do: :ok

  @doc false
  def alive?(ref) when is_reference(ref) do
    if Process.whereis(@registry) != nil do
      case Registry.lookup(@registry, ref) do
        [{pid, _}] -> Process.alive?(pid)
        _ -> false
      end
    else
      false
    end
  end

  @doc false
  # Called locally or over `:erpc` by a `Coordinator` on another cluster MC.
  def listen_local(spec) do
    if Process.whereis(@listeners) == nil do
      {:error, :not_running}
    else
      case DynamicSupervisor.start_child(@listeners, {Listener, spec}) do
        {:ok, pid} ->
          case Listener.port(pid) do
            {:ok, port} -> {:ok, pid, port}
            {:error, reason} -> {:error, reason}
          end

        {:error, {:shutdown, reason}} ->
          {:error, reason}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc false
  # Called locally or over `:erpc` by a `Coordinator` when shutting down.
  def stop_local(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      GenServer.stop(pid, :normal, 1_500)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  def stop_local(_), do: :ok

  defp lookup_owned(ref) do
    if Process.whereis(@registry) != nil do
      caller = self()

      case Registry.lookup(@registry, ref) do
        [{pid, ^caller}] -> {:ok, pid}
        _ -> :error
      end
    else
      :error
    end
  end

  defp normalize_spec(opts) do
    state = fetch_opt(opts, :state)
    owner = fetch_opt(opts, :owner) || self()
    ttl_ms = fetch_opt(opts, :ttl_ms) || @default_ttl_ms
    nodes = fetch_opt(opts, :nodes) || [node() | Node.list()]

    with true <- (is_binary(state) and state != "") || {:error, :invalid},
         true <- is_pid(owner) || {:error, :invalid},
         true <-
           (is_integer(ttl_ms) and ttl_ms > 0 and ttl_ms <= @max_ttl_ms) || {:error, :invalid},
         true <-
           (is_list(nodes) and nodes != [] and Enum.all?(nodes, &is_atom/1)) ||
             {:error, :invalid},
         {:ok, target} <- resolve_target(opts) do
      {:ok,
       %{
         owner: owner,
         state: state,
         host: target.host,
         port: target.port,
         path: target.path,
         ttl_ms: ttl_ms,
         nodes: Enum.uniq(nodes)
       }}
    end
  end

  defp resolve_target(opts) do
    case fetch_opt(opts, :url) do
      url when is_binary(url) ->
        case parse_redirect_uri(url) do
          {:ok, target} -> {:ok, target}
          :none -> {:error, :no_loopback_redirect}
        end

      nil ->
        port = fetch_opt(opts, :port)
        raw_host = fetch_opt(opts, :host)
        raw_path = fetch_opt(opts, :path)

        with {:ok, host} <- normalize_host(raw_host),
             {:ok, path} <- normalize_path(raw_path),
             true <- (is_integer(port) and port in 0..65_535) || {:error, :invalid} do
          {:ok, %{host: host, port: port, path: path}}
        end

      _ ->
        {:error, :invalid}
    end
  end

  defp fetch_opt(opts, key), do: Map.get(opts, key, Map.get(opts, Atom.to_string(key)))

  defp normalize_host(nil), do: {:ok, "localhost"}

  defp normalize_host(host) when is_binary(host) do
    down = String.downcase(host)
    if down in @loopback_hosts, do: {:ok, down}, else: {:error, :invalid}
  end

  defp normalize_host(_), do: {:error, :invalid}

  defp normalize_path(nil), do: {:ok, "/"}
  defp normalize_path(""), do: {:ok, "/"}
  defp normalize_path("/" <> _ = path), do: {:ok, path}
  defp normalize_path(_), do: {:error, :invalid}

  defp query_param(query, wanted) do
    query
    |> URI.query_decoder()
    |> Enum.find_value(fn
      {^wanted, value} -> value
      _ -> nil
    end)
  rescue
    ArgumentError -> nil
  end
end
