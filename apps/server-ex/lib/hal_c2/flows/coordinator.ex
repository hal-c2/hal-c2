defmodule HalC2.Flows.Coordinator do
  @moduledoc """
  Cluster-wide coordination for flow triggers:

    * **Claim deduplication** (`claim/2`, `claimed?/1`, `release/1`): ensures that when
      several connected MCs observe the same trigger event, at most one claims and fires
      it. Standalone MCs (`Node.list() == []`) take an O(1) local ETS fast path with no
      cluster traffic. Clustered MCs serialize per key with `:global.trans/4` and query
      connected peers with bounded `:erpc.multicall/5`, running in the caller's process
      so `HalC2.Flows.Live` never stalls.

    * **Deterministic leader election** (`leader/2`, `leader?/2`): rendezvous hashing
      (highest random weight) over the connected MCs that have a resource armed, so
      every MC independently agrees on one leader without extra coordination rounds and
      failover only moves keys whose winner left.
  """

  use GenServer

  @table HalC2.Flows.Claims
  @default_ttl_ms 86_400_000
  @sweep_ms 300_000
  @rpc_timeout_ms 5_000
  @trans_retries 20

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Claims `key` for this MC so no other MC in the cluster fires the same trigger.

  Returns `:ok` if this call won the claim, `{:error, {:already_claimed, claim}}` if
  this MC or a connected peer already holds an unexpired claim for `key`, or
  `{:error, :timeout | :aborted}` if cluster coordination could not complete within its
  bounds.

  The second argument may be a metadata map or a keyword list supporting `:meta`,
  `:ttl_ms`, and `:timeout`.
  """
  def claim(key, opts \\ []) when is_binary(key) do
    {meta, ttl_ms, timeout} = parse_opts(opts)

    if :ets.whereis(@table) == :undefined do
      :ok
    else
      case Node.list() do
        [] -> claim_local(key, meta, ttl_ms)
        peers -> claim_cluster(key, meta, ttl_ms, timeout, peers)
      end
    end
  end

  @doc """
  Whether `key` currently has an unexpired claim on this MC or any connected peer.
  """
  def claimed?(key, opts \\ []) when is_binary(key) do
    timeout =
      if Keyword.keyword?(opts),
        do: Keyword.get(opts, :timeout, @rpc_timeout_ms),
        else: @rpc_timeout_ms

    cond do
      local_claim(key) != nil ->
        true

      Node.list() == [] ->
        false

      true ->
        peers = Node.list()

        peers
        |> :erpc.multicall(__MODULE__, :local_claim, [key], timeout)
        |> Enum.any?(&match?({:ok, %{}}, &1))
    end
  end

  @doc """
  Releases a local claim for `key` (for example, when a flow refused a trigger as
  `:rearmed` or `:not_started` so a later retry may take it).
  """
  def release(key) when is_binary(key) do
    if :ets.whereis(@table) != :undefined do
      :ets.delete(@table, key)
    end

    :ok
  end

  @doc """
  Picks one deterministic leader from `nodes` for `key` using rendezvous hashing
  (highest random weight). Returns `nil` when `nodes` is empty.

  Every MC given the same `key` and candidate set computes the same leader regardless
  of list order. When a node leaves, only keys it led move to a new leader.
  """
  def leader(_key, []), do: nil

  def leader(key, nodes) when is_binary(key) and is_list(nodes) do
    nodes
    |> Enum.uniq()
    |> Enum.max_by(fn candidate ->
      {:crypto.hash(:sha256, "#{key}\0#{candidate}"), Atom.to_string(candidate)}
    end)
  end

  @doc "Whether this MC (`node()`) is the elected leader for `key` among `nodes`."
  def leader?(key, nodes) when is_binary(key) and is_list(nodes), do: leader(key, nodes) == node()

  @doc false
  # Unexpired local claim for `key`, or `nil`; exported for peer `:erpc.multicall/5`.
  def local_claim(key) do
    if :ets.whereis(@table) != :undefined do
      case :ets.lookup(@table, key) do
        [{^key, %{expires_at: expires_at} = entry}] ->
          if expires_at > System.monotonic_time(:millisecond) do
            public_claim(entry)
          else
            :ets.match_delete(@table, {key, entry})
            nil
          end

        [] ->
          nil
      end
    end
  end

  # --- server -------------------------------------------------------------------------

  @impl true
  def init(:ok) do
    :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, :ok}
  end

  @impl true
  def handle_info(:sweep, state) do
    now = System.monotonic_time(:millisecond)
    # Delete entries whose monotonic `expires_at` has passed.
    :ets.select_delete(@table, [{{:_, %{expires_at: :"$1"}}, [{:"=<", :"$1", now}], [true]}])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # --- claim internals ----------------------------------------------------------------

  defp claim_local(key, meta, ttl_ms) do
    entry = new_entry(meta, ttl_ms)

    if :ets.insert_new(@table, {key, entry}) do
      :ok
    else
      case local_claim(key) do
        nil ->
          if :ets.insert_new(@table, {key, entry}) do
            :ok
          else
            {:error, {:already_claimed, local_claim(key) || %{node: node()}}}
          end

        existing ->
          {:error, {:already_claimed, existing}}
      end
    end
  end

  defp claim_cluster(key, meta, ttl_ms, timeout, peers) do
    case local_claim(key) do
      %{} = existing ->
        {:error, {:already_claimed, existing}}

      nil ->
        case :global.trans(
               {{__MODULE__, {:claim, key}}, self()},
               fn -> do_claim_cluster(key, meta, ttl_ms, timeout) end,
               [node() | peers],
               @trans_retries
             ) do
          :aborted -> {:error, :aborted}
          result -> result
        end
    end
  end

  defp do_claim_cluster(key, meta, ttl_ms, timeout) do
    case local_claim(key) do
      %{} = existing ->
        {:error, {:already_claimed, existing}}

      nil ->
        case peer_claim(key, Node.list(), timeout) do
          {:claimed, claim} ->
            {:error, {:already_claimed, claim}}

          :timeout ->
            {:error, :timeout}

          :none ->
            :ets.insert(@table, {key, new_entry(meta, ttl_ms)})
            :ok
        end
    end
  end

  defp peer_claim(_key, [], _timeout), do: :none

  defp peer_claim(key, peers, timeout) do
    peers
    |> :erpc.multicall(__MODULE__, :local_claim, [key], timeout)
    |> reduce_peer_claims()
  end

  @doc false
  def reduce_peer_claims(results) when is_list(results) do
    Enum.reduce_while(results, :none, fn
      {:ok, %{} = claim}, _acc ->
        {:halt, {:claimed, claim}}

      {:ok, nil}, acc ->
        {:cont, acc}

      {:error, {:erpc, :noconnection}}, acc ->
        {:cont, acc}

      {:error, {:exception, :undef, _}}, acc ->
        {:cont, acc}

      {:exit, {:exception, :noproc}}, acc ->
        {:cont, acc}

      _unanswered, _acc ->
        {:cont, :timeout}
    end)
  end

  defp new_entry(meta, ttl_ms) do
    %{
      node: node(),
      meta: meta,
      claimed_at: System.system_time(:millisecond),
      expires_at: System.monotonic_time(:millisecond) + ttl_ms
    }
  end

  defp public_claim(%{node: owner, meta: meta, claimed_at: claimed_at}),
    do: %{node: owner, meta: meta, claimed_at: claimed_at}

  defp parse_opts(opts) do
    default_ttl = Application.get_env(:hal_c2, :flow_coordinator_ttl_ms, @default_ttl_ms)

    if Keyword.keyword?(opts) do
      meta = Keyword.get(opts, :meta, %{})
      ttl_ms = Keyword.get(opts, :ttl_ms, default_ttl)
      timeout = Keyword.get(opts, :timeout, @rpc_timeout_ms)
      {meta, ttl_ms, timeout}
    else
      {opts, default_ttl, @rpc_timeout_ms}
    end
  end
end
