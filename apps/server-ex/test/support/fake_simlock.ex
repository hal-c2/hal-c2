defmodule HalC2.Test.FakeSimlock do
  @moduledoc """
  A Simlock gateway on loopback, so nothing reaches a real pool. `start/1` serves one that
  takes `tokens` (by token, who it is: `%{"name", "role"}`) and offers `models` (by
  platform, by model, its runtimes; a platform whose workers are away has none). Its
  agent-device front leases a device to `test/support/fake_agent_device.mjs`.

  The process that starts it hears `{:simlock, url, event}` for each lease `{:leased, id}`,
  `{:renewed, id}` and `{:returned, id}` as the gateway answers it. `requests/1` lists what
  it was asked, with the token each request carried.
  """
  @behaviour Plug

  import Plug.Conn

  @iphone %{"ios" => %{"iPhone 17" => ["26.0", "26.1"]}, "android" => %{}}

  def start(opts \\ []) do
    state = %{
      owner: self(),
      url: nil,
      tokens: opts[:tokens] || %{},
      models: opts[:models] || @iphone,
      leases: %{},
      count: 0,
      requests: []
    }

    # Outlive the MC's services, which return their leases as they stop.
    {:ok, agent} = Agent.start(fn -> state end)
    {:ok, server} = Bandit.start_link(plug: {__MODULE__, agent}, port: 0, ip: :loopback)
    Process.unlink(server)
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    url = "http://127.0.0.1:#{port}"
    Agent.update(agent, &%{&1 | url: url})

    # `unreachable/1` may have stopped the server before.
    stop = fn ->
      if Process.alive?(server), do: Supervisor.stop(server)
      Agent.stop(agent)
    end

    unless opts[:unsupervised], do: ExUnit.Callbacks.on_exit(stop)
    %{url: url, agent: agent, server: server, stop: stop}
  end

  @doc "Refuses every connection from now on."
  def unreachable(%{server: server}), do: Supervisor.stop(server)

  def requests(%{agent: agent}), do: Agent.get(agent, &Enum.reverse(&1.requests))

  @doc "The ids of the devices leased now."
  def leases(%{agent: agent}), do: Agent.get(agent, &(&1.leases |> Map.keys() |> Enum.sort()))

  @doc "Takes these `tokens` and no others from now on."
  def tokens(%{agent: agent}, tokens), do: Agent.update(agent, &%{&1 | tokens: tokens})

  def models(%{agent: agent}, models), do: Agent.update(agent, &%{&1 | models: models})

  @impl true
  def init(agent), do: agent

  @impl true
  def call(conn, agent) do
    {:ok, body, conn} = read_body(conn)
    token = conn |> get_req_header("authorization") |> List.first("") |> bearer()

    {owner, url, {status, answer, event}} =
      Agent.get_and_update(agent, fn state ->
        request = %{method: conn.method, path: conn.request_path, token: token}
        state = %{state | requests: [request | state.requests]}

        {reply, state} =
          case state.tokens[token] do
            nil -> {{401, %{"error" => %{"message" => "Unauthorized"}}, nil}, state}
            who -> answer({conn.method, conn.path_info}, body, who, state)
          end

        {{state.owner, state.url, reply}, state}
      end)

    if event, do: send(owner, {:simlock, url, event})
    conn |> put_resp_content_type("application/json") |> send_resp(status, JSON.encode!(answer))
  end

  defp bearer("Bearer " <> token), do: token
  defp bearer(_header), do: nil

  defp answer({"GET", ["v1", "identity"]}, _body, who, state), do: {{200, who, nil}, state}

  defp answer({"GET", ["v1", "catalog"]}, _body, _who, state) do
    platforms =
      for {platform, models} <- state.models,
          do: %{"platform" => platform, "modelRuntimes" => models}

    {{200, %{"platforms" => platforms}, nil}, state}
  end

  defp answer({"POST", ["v1", "agent-device", "rpc"]}, body, %{"role" => role}, state) do
    case JSON.decode!(body)["params"] do
      _ when role != "agent" ->
        {{403, %{"error" => %{"message" => "Not an agent"}}, nil}, state}

      %{"command" => "open", "platform" => platform, "device" => model} ->
        id = "lease-#{state.count + 1}"
        state = %{state | count: state.count + 1}

        {{200, %{"leaseId" => id}, {:leased, id}},
         put_in(state.leases[id], %{platform: platform, model: model})}

      _ ->
        {{200, %{}, nil}, state}
    end
  end

  defp answer({"POST", ["v1", "leases", id, "renew"]}, _body, _who, state)
       when is_map_key(state.leases, id),
       do: {{200, %{}, {:renewed, id}}, state}

  defp answer({"DELETE", ["v1", "leases", id]}, _body, _who, state)
       when is_map_key(state.leases, id),
       do: {{200, %{}, {:returned, id}}, %{state | leases: Map.delete(state.leases, id)}}

  defp answer(_request, _body, _who, state), do: {{404, %{}, nil}, state}
end
