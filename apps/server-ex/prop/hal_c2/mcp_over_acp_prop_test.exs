defmodule HalC2.McpOverAcpPropTest do
  @moduledoc """
  `HalC2.Mcp.OverAcp` against a model of its promises: only the `"hal-c2"`
  server connects, at most 16 connections are open at once, a message or
  disconnect on a connection that is not open is refused, disposing of
  the bridge closes every connection, a bridge a restarted MC opens with the ids of the
  connections the agent has goes on with those and no other, no request goes out under the
  session id and request id of an earlier one, which is how the MC tells calls apart
  (`HalC2.Mcp.call_key/3`), and its formatted status (with `:sys.log/2` recording every
  event) never shows the bearer it holds. The transport is a stub answering `ping` and
  `initialize`, which gives a session as the MC does; an agent initializes a connection
  once, as it opens it, not again after a restart. A handle (an integer)
  names each connection the bridge opened, so a counterexample reads `ping(3)`.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity

  @bearer "Bearer prop-secret-bearer"

  property "connections keep their promises", numtests: HalC2.Prop.numtests(100), max_size: 50 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            {:ok, registry} =
              Agent.start_link(fn -> %{bridge: nil, ids: %{}, next: 1, calls: []} end)

            Process.put(:over_acp_registry, registry)

            open_bridge(registry, [])
            {history, state, result} = run_commands(__MODULE__, cmds)
            bridge = Agent.get(registry, & &1.bridge)
            if Process.alive?(bridge), do: GenServer.stop(bridge)
            Agent.stop(registry)

            result == :ok or
              (IO.inspect({history, state, result}, label: "over-acp counterexample") and false)
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- the stub transport -------------------------------------------------------

  defp post(registry, headers, body, emit) do
    request = JSON.decode!(body)

    if request["id"] do
      call = {Map.new(headers)["mcp-session-id"], request["id"]}
      Agent.update(registry, &%{&1 | calls: [{request["method"], call} | &1.calls]})

      result =
        if request["method"] == "initialize",
          do: %{"protocolVersion" => "2025-06-18"},
          else: %{}

      emit.(%{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
    end

    session =
      if request["method"] == "initialize",
        do: %{"mcp-session-id" => "s-#{System.unique_integer([:positive])}"},
        else: %{}

    {:ok, 200, session}
  end

  defp open_bridge(registry, connections) do
    {:ok, bridge} =
      HalC2.Mcp.OverAcp.start_link(
        endpoint: "http://mc.invalid/mcp",
        authorization: @bearer,
        post: fn _endpoint, headers, body, emit -> post(registry, headers, body, emit) end,
        delete: fn _endpoint, _headers -> {:ok, 200} end,
        connections: connections
      )

    :ok = :sys.log(bridge, true)
    Agent.update(registry, &%{&1 | bridge: bridge})
  end

  # --- wrappers the commands call ------------------------------------------------

  # The MC stops, its bridge with it, and the next one opens a bridge with the ids of the
  # connections of `handles`, which the agent goes on using.
  def restart(handles) do
    registry = Process.get(:over_acp_registry)
    %{bridge: bridge, ids: ids} = Agent.get(registry, & &1)
    GenServer.stop(bridge)
    open_bridge(registry, Enum.map(handles, &Map.fetch!(ids, &1)))
  end

  def connect(server) do
    registry = Process.get(:over_acp_registry)
    bridge = Agent.get(registry, & &1.bridge)

    case HalC2.Mcp.OverAcp.connect(bridge, server) do
      {:ok, connection_id} ->
        {:ok, %{}} = HalC2.Mcp.OverAcp.message(bridge, connection_id, "initialize")

        handle =
          Agent.get_and_update(registry, fn state ->
            {state.next,
             %{state | ids: Map.put(state.ids, state.next, connection_id), next: state.next + 1}}
          end)

        {:ok, handle}

      {:error, _message} = error ->
        error
    end
  end

  def disconnect(handle) do
    registry = Process.get(:over_acp_registry)
    %{bridge: bridge, ids: ids} = Agent.get(registry, & &1)
    HalC2.Mcp.OverAcp.disconnect(bridge, ids[handle] || "no-such-connection")
  end

  def ping(handle) do
    registry = Process.get(:over_acp_registry)
    %{bridge: bridge, ids: ids} = Agent.get(registry, & &1)
    answer = HalC2.Mcp.OverAcp.message(bridge, ids[handle] || "no-such-connection", "ping")
    {answer, Agent.get(registry, &told_apart?(&1.calls))}
  end

  # A connection's first request names no session yet: the answer gives it one.
  defp told_apart?(calls) do
    calls = for {method, call} <- calls, method != "initialize", do: call
    calls == Enum.uniq(calls)
  end

  def dispose do
    registry = Process.get(:over_acp_registry)
    bridge = Agent.get(registry, & &1.bridge)
    HalC2.Mcp.OverAcp.dispose(bridge)
  end

  # The credential every state in the status holds, and whether the bearer shows
  # anywhere in it: the part `format_status/1` shapes, which a crash report prints
  # too (the raw sys debug log beside it is the caller's own, as `:sys.get_state/1`).
  def status do
    registry = Process.get(:over_acp_registry)
    bridge = Agent.get(registry, & &1.bridge)

    {:status, ^bridge, _module, [_pdict, _sys, _parent, _debug, formatted]} =
      :sys.get_status(bridge)

    {credentials(formatted), inspect(formatted, limit: :infinity) =~ @bearer}
  end

  defp credentials(%{authorization: credential} = map),
    do: [credential | map |> Map.delete(:authorization) |> Map.values() |> credentials()]

  defp credentials(map) when is_map(map), do: map |> Map.values() |> credentials()
  defp credentials([head | tail]), do: credentials(head) ++ credentials(tail)
  defp credentials(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> credentials()
  defp credentials(_other), do: []

  # --- the model -------------------------------------------------------------------

  def initial_state, do: %{open: MapSet.new(), next: 1}

  def command(state) do
    handles = Enum.to_list(1..max(state.next, 1))

    frequency([
      {4, {:call, __MODULE__, :connect, [oneof(["hal-c2", "hal-c2", "other"])]}},
      {3, {:call, __MODULE__, :disconnect, [oneof(handles)]}},
      {6, {:call, __MODULE__, :ping, [oneof(handles)]}},
      {1, {:call, __MODULE__, :dispose, []}},
      {1, {:call, __MODULE__, :restart, [Enum.sort(state.open)]}},
      {1, {:call, __MODULE__, :status, []}}
    ])
  end

  def precondition(state, {:call, _, :restart, [handles]}), do: handles == Enum.sort(state.open)
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :connect, [server]}) do
    if server == "hal-c2" and MapSet.size(state.open) < 16 do
      %{state | open: MapSet.put(state.open, state.next), next: state.next + 1}
    else
      state
    end
  end

  def next_state(state, _result, {:call, _, :disconnect, [handle]}),
    do: %{state | open: MapSet.delete(state.open, handle)}

  def next_state(state, _result, {:call, _, :dispose, []}), do: %{state | open: MapSet.new()}
  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, _, :connect, [server]}, result) do
    if server == "hal-c2" and MapSet.size(state.open) < 16 do
      result == {:ok, state.next}
    else
      match?({:error, _}, result)
    end
  end

  def postcondition(state, {:call, _, :disconnect, [handle]}, result) do
    if MapSet.member?(state.open, handle), do: result == :ok, else: match?({:error, _}, result)
  end

  def postcondition(state, {:call, _, :ping, [handle]}, result) do
    if MapSet.member?(state.open, handle),
      do: result == {{:ok, %{}}, true},
      else: match?({{:error, _}, true}, result)
  end

  def postcondition(_state, {:call, _, call, _}, result) when call in [:dispose, :restart],
    do: result == :ok

  def postcondition(_state, {:call, _, :status, []}, {credentials, bearer_shown?}),
    do: credentials != [] and Enum.all?(credentials, &(&1 == :redacted)) and not bearer_shown?
end
