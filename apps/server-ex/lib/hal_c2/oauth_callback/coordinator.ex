defmodule HalC2.OAuthCallback.Coordinator do
  @moduledoc """
  Owns one active OAuth callback wait on the originating MC, fan-out starting
  a `HalC2.OAuthCallback.Listener` on this MC and every connected cluster peer.

  Delivers the first matching callback URL to the `owner` process via
  `{:hal_c2_oauth_callback, ref, callback_url}` without blocking the
  coordinator's mailbox, waits for the owner's `reply/2`, and then stops every
  cluster listener in parallel so all ports are freed immediately.
  """

  use GenServer, restart: :temporary

  @registry HalC2.OAuthCallback.Registry
  @erpc_timeout 3_000
  @stop_timeout 1_500
  @deliver_timeout 15_000
  @reply_timeout 12_000

  def start_link(spec), do: GenServer.start_link(__MODULE__, spec)

  def info(pid) do
    GenServer.call(pid, :info, 5_000)
  catch
    :exit, _ -> {:error, :closed}
  end

  def deliver(pid, callback_url) do
    GenServer.call(pid, {:deliver, callback_url}, @deliver_timeout)
  catch
    :exit, _ -> {:error, "This sign-in is no longer active."}
  end

  def reply(pid, result) do
    GenServer.cast(pid, {:reply, result})
  end

  def stop(pid) do
    GenServer.call(pid, :stop, 5_000)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(spec) do
    Process.flag(:trap_exit, true)
    ref = make_ref()
    owner_mon = Process.monitor(spec.owner)

    {listeners, bound_port} = start_listeners(spec)

    if map_size(listeners) == 0 do
      {:stop, {:shutdown, :unavailable}}
    else
      {:ok, _} = Registry.register(@registry, ref, spec.owner)
      ttl_timer = Process.send_after(self(), :ttl, spec.ttl_ms)

      {:ok,
       %{
         ref: ref,
         owner: spec.owner,
         owner_mon: owner_mon,
         listeners: listeners,
         port: bound_port,
         delivered: false,
         waiter: nil,
         reply_timer: nil,
         ttl_timer: ttl_timer
       }}
    end
  end

  @impl true
  def handle_call(:info, _from, state) do
    nodes = state.listeners |> Map.values() |> Enum.map(& &1.node) |> Enum.uniq()
    {:reply, {:ok, %{ref: state.ref, nodes: nodes, port: state.port}}, state}
  end

  def handle_call({:deliver, callback_url}, from, %{delivered: false} = state) do
    send(state.owner, {:hal_c2_oauth_callback, state.ref, callback_url})
    reply_timer = Process.send_after(self(), :reply_timeout, @reply_timeout)
    {:noreply, %{state | delivered: true, waiter: from, reply_timer: reply_timer}}
  end

  def handle_call({:deliver, _callback_url}, _from, %{delivered: true} = state) do
    {:reply, {:error, "This sign-in callback was already handled."}, state}
  end

  def handle_call(:stop, _from, state) do
    state = answer_waiter(state, {:error, "This sign-in was cancelled."})
    stop_listeners(state.listeners)
    {:stop, :normal, :ok, %{state | listeners: %{}}}
  end

  @impl true
  def handle_cast({:reply, result}, state) do
    state = answer_waiter(state, normalize_reply(result))
    stop_listeners(state.listeners)
    {:stop, :normal, %{state | listeners: %{}}}
  end

  @impl true
  def handle_info(:reply_timeout, state) do
    state = answer_waiter(state, {:error, "Timed out completing sign-in."})
    stop_listeners(state.listeners)
    {:stop, :normal, %{state | listeners: %{}}}
  end

  def handle_info(:ttl, state) do
    state = answer_waiter(state, {:error, "This sign-in expired."})
    stop_listeners(state.listeners)
    {:stop, :normal, %{state | listeners: %{}}}
  end

  def handle_info({:DOWN, mon, :process, _pid, _reason}, %{owner_mon: mon} = state) do
    state = answer_waiter(state, {:error, "This sign-in is no longer active."})
    stop_listeners(state.listeners)
    {:stop, :normal, %{state | listeners: %{}}}
  end

  def handle_info({:DOWN, _mon, :process, pid, _reason}, state) do
    if Map.has_key?(state.listeners, pid) do
      listeners = Map.delete(state.listeners, pid)

      if map_size(listeners) == 0 and not state.delivered do
        {:stop, :normal, %{state | listeners: listeners}}
      else
        {:noreply, %{state | listeners: listeners}}
      end
    else
      {:noreply, state}
    end
  end

  @impl true
  def terminate(_reason, state) do
    answer_waiter(state, {:error, "This sign-in is no longer active."})
    stop_listeners(state.listeners)
    :ok
  end

  defp start_listeners(spec) do
    local? = node() in spec.nodes
    remotes = Enum.reject(spec.nodes, &(&1 == node()))

    listener_spec = %{
      coordinator: self(),
      host: spec.host,
      port: spec.port,
      path: spec.path,
      state: spec.state
    }

    {listeners, bound_port} =
      if local? do
        case HalC2.OAuthCallback.listen_local(listener_spec) do
          {:ok, pid, port} ->
            {%{pid => %{node: node(), mon: Process.monitor(pid)}}, port}

          {:error, _} ->
            {%{}, spec.port}
        end
      else
        {%{}, spec.port}
      end

    remote_spec = %{listener_spec | port: bound_port}

    if remotes == [] do
      {listeners, bound_port}
    else
      results =
        :erpc.multicall(
          remotes,
          HalC2.OAuthCallback,
          :listen_local,
          [remote_spec],
          @erpc_timeout
        )

      Enum.zip(remotes, results)
      |> Enum.reduce({listeners, bound_port}, fn
        {remote, {:ok, {:ok, pid, port}}}, {acc, current_port} ->
          entry = %{node: remote, mon: Process.monitor(pid)}
          next_port = if current_port == 0, do: port, else: current_port
          {Map.put(acc, pid, entry), next_port}

        _, acc ->
          acc
      end)
    end
  end

  defp stop_listeners(listeners) when map_size(listeners) == 0, do: :ok

  defp stop_listeners(listeners) do
    {local, remote} =
      Enum.split_with(listeners, fn {_pid, %{node: n}} -> n == node() end)

    for {pid, %{mon: mon}} <- local do
      Process.demonitor(mon, [:flush])
      HalC2.OAuthCallback.stop_local(pid)
    end

    requests =
      for {pid, %{node: remote_node, mon: mon}} <- remote do
        Process.demonitor(mon, [:flush])
        :erpc.send_request(remote_node, HalC2.OAuthCallback, :stop_local, [pid])
      end

    deadline = System.monotonic_time(:millisecond) + @stop_timeout

    for req <- requests do
      remaining = max(deadline - System.monotonic_time(:millisecond), 0)

      try do
        :erpc.wait_response(req, remaining)
      catch
        _, _ -> :ok
      end
    end

    :ok
  end

  defp answer_waiter(%{waiter: nil} = state, _reply), do: cancel_reply_timer(state)

  defp answer_waiter(%{waiter: from} = state, reply) do
    GenServer.reply(from, reply)
    %{cancel_reply_timer(state) | waiter: nil}
  end

  defp cancel_reply_timer(%{reply_timer: nil} = state), do: state

  defp cancel_reply_timer(%{reply_timer: timer} = state) do
    Process.cancel_timer(timer)
    %{state | reply_timer: nil}
  end

  defp normalize_reply(:ok), do: :ok
  defp normalize_reply({:error, message}) when is_binary(message), do: {:error, message}
  defp normalize_reply({:error, other}), do: {:error, inspect(other)}
  defp normalize_reply(_), do: {:error, "Sign-in could not be completed."}
end
