defmodule HalC2.SimlockPropTest do
  @moduledoc """
  The devices leased from a Simlock pool (`HalC2.Devices.Simlock`) and the token each
  gateway is sent, against a model of the pool as it was saved and the threads that have a
  device open. The pool is saved with a token, a reference that cannot be read or none,
  moved between two gateways as a client that read the settings saves it, limited, removed;
  threads open and close devices; the MC is stopped and started, or crashes.

  After every command the gateways lease exactly the devices threads have open, the pool's
  limit was kept, and no gateway was ever sent a token that was not saved for it: not one
  saved for the other, and the machine's own only by a pool with none at the machine's
  gateway. A pool whose token cannot be read leases nothing.

  An EAS host is saved with each shape of token too, and removed. The settings, started
  again or not, have it as it was saved, and there is a file for each token that was typed
  in and is still a host's (`HalC2.Settings.TokenFiles`), and no other.

  The gateways are `HalC2.Test.FakeSimlock`, which take every token there is, so a token
  that strays shows as sent.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Devices, Rpc, Settings}
  alias HalC2.Devices.{HostTokens, Simlock}
  alias HalC2.Test.FakeSimlock

  @moduletag timeout: :infinity

  @fake Path.expand("../../test/support/fake_agent_device.mjs", __DIR__)
  @threads ~w(t1 t2 t3)
  @tokens ~w(first second)
  @machine "machine"
  @unreadable %{"secret" => %{"provider" => "vault", "reference" => "op://vault/item/token"}}
  @vault %{
    "vault" => %{"kind" => "one_password", "label" => "Work", "config" => %{"account" => "work"}}
  }

  setup_all do
    HalC2.Prop.trap_real_clis()
    :ok
  end

  property "a pool's gateway leases what is open, and is sent only its own token",
    numtests: HalC2.Prop.numtests(25),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            stop = setup()
            {history, state, result} = run_commands(__MODULE__, cmds)
            stop.()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp setup do
    home = HalC2.Prop.scratch_home("simlock")
    root = Path.join([HalC2.Paths.cache_dir(), "tools", "agent-device", "0.21.12"])
    entry = Path.join(root, "node_modules/agent-device/bin/agent-device.mjs")
    File.mkdir_p!(Path.dirname(entry))
    File.cp!(@fake, entry)
    File.write!(Path.join(root, ".install-complete"), "0.21.12\n")

    tokens = Map.new([@machine | @tokens], &{&1, %{"name" => &1, "role" => "agent"}})
    gateways = Map.new([:a, :b], &{&1, FakeSimlock.start(tokens: tokens, unsupervised: true)})
    Process.put(:gateways, gateways)

    HalC2.Prop.put_system_env(
      "AGENT_DEVICE_DAEMON_BASE_URL",
      gateways.a.url <> "/v1/agent-device"
    )

    HalC2.Prop.put_system_env("AGENT_DEVICE_DAEMON_AUTH_TOKEN", @machine)

    # A vault that gives nothing.
    op = Path.join([home, "bin", "op"])
    File.mkdir_p!(Path.dirname(op))
    File.write!(op, "#!/bin/sh\necho locked >&2\nexit 1\n")
    File.chmod!(op, 0o755)
    HalC2.Prop.put_system_env("PATH", Path.dirname(op) <> ":" <> System.get_env("PATH"))

    HalC2.Prop.start_services([
      # Keeps the servers watching the settings while those start again.
      HalC2.Heir,
      Settings,
      HalC2.SecretResolver,
      Devices,
      HalC2.Prop.crashable(Simlock)
    ])

    {:ok, _} =
      write(%{
        "enableDeviceSupport" => true,
        "simlockDeviceHostsEnabled" => true,
        "secretProviders" => @vault
      })

    fn ->
      HalC2.Prop.stop_services()
      for {_, gateway} <- gateways, do: gateway.stop.()
    end
  end

  # --- model ------------------------------------------------------------------

  # pool: nil or its gateway, token (one of `@tokens`, :unreadable or nil) and limit.
  # open: the thread of each leased device. sent: the tokens each gateway may have seen.
  # eas: the EAS host's token as the pool's is, or :no_host.
  def initial_state, do: %{pool: nil, open: [], sent: %{a: [], b: []}, eas: :no_host}

  def command(_state) do
    thread = oneof(@threads)
    token = oneof([:unreadable, nil | @tokens])

    frequency([
      {4, {:call, __MODULE__, :save, [oneof([:a, :b]), token]}},
      {2, {:call, __MODULE__, :save_eas, [token]}},
      {1, {:call, __MODULE__, :remove_eas, []}},
      {4, {:call, __MODULE__, :move, [oneof([:a, :b])]}},
      {2, {:call, __MODULE__, :limit, [oneof([1, 2])]}},
      {8, {:call, __MODULE__, :open, [thread]}},
      {3, {:call, __MODULE__, :close, [thread]}},
      {1, {:call, __MODULE__, :remove, []}},
      {1, {:call, __MODULE__, :restart, []}},
      {2, {:call, __MODULE__, :restart_settings, []}},
      {1, {:call, __MODULE__, :crash, []}}
    ])
  end

  def precondition(state, {:call, _, command, _}) when command in [:move, :limit],
    do: state.pool != nil

  def precondition(_state, _call), do: true

  # A reference sent again with another gateway goes with the gateway it was for.
  def next_state(state, _result, {:call, _, :save, [gateway, token]}) do
    again? = token == :unreadable and match?(%{token: :unreadable}, state.pool)
    token = if again? and state.pool.gateway != gateway, do: nil, else: token
    limit = if state.pool, do: state.pool.limit, else: 2
    state |> at(gateway) |> allowed(%{gateway: gateway, token: token, limit: limit})
  end

  # The token was for the gateway the pool leaves.
  def next_state(state, _result, {:call, _, :move, [gateway]}) do
    if gateway == state.pool.gateway,
      do: state,
      else: state |> at(gateway) |> allowed(%{state.pool | gateway: gateway, token: nil})
  end

  def next_state(state, _result, {:call, _, :limit, [limit]}),
    do: put_in(state.pool.limit, limit)

  def next_state(state, _result, {:call, _, :open, [thread]}),
    do: if(opens?(state), do: %{state | open: [thread | state.open]}, else: state)

  def next_state(state, _result, {:call, _, :close, [thread]}),
    do: %{state | open: Enum.reject(state.open, &(&1 == thread))}

  def next_state(state, _result, {:call, _, :remove, []}), do: %{state | pool: nil, open: []}

  def next_state(state, _result, {:call, _, stop, []}) when stop in [:restart, :crash],
    do: %{state | open: []}

  def next_state(state, _result, {:call, _, :restart_settings, []}), do: state
  def next_state(state, _result, {:call, _, :save_eas, [token]}), do: %{state | eas: token}
  def next_state(state, _result, {:call, _, :remove_eas, []}), do: %{state | eas: :no_host}

  defp at(%{pool: %{gateway: gateway}} = state, gateway), do: state
  defp at(state, _gateway), do: %{state | open: []}

  defp allowed(state, pool) do
    token = usable(pool)
    sent = if token, do: Enum.uniq([token | state.sent[pool.gateway]]), else: nil
    state = %{state | pool: pool}
    if sent, do: put_in(state.sent[pool.gateway], sent), else: state
  end

  # The token the pool leases with, or nil.
  defp usable(%{token: :unreadable}), do: nil
  defp usable(%{token: nil, gateway: :a}), do: @machine
  defp usable(%{token: token}), do: token

  defp opens?(%{pool: nil}), do: false
  defp opens?(%{pool: pool} = state), do: usable(pool) != nil and length(state.open) < pool.limit

  def postcondition(state, {:call, _, _, _} = call, {reply, seen}) do
    after_it = next_state(state, reply, call)
    open = Enum.sort(after_it.open)
    count = length(open)
    gateway = after_it.pool && after_it.pool.gateway

    seen.open == open and
      seen.leased == Map.merge(%{a: 0, b: 0}, if(gateway, do: %{gateway => count}, else: %{})) and
      Enum.all?([:a, :b], &(seen.sent[&1] -- after_it.sent[&1] == [])) and
      seen.eas == after_it.eas and
      seen.files == Enum.count([after_it.eas, after_it.pool[:token]], &(&1 in @tokens)) and
      replied?(state, call, reply)
  end

  defp replied?(state, {:call, _, :open, _}, reply),
    do: reply == if(opens?(state), do: {:ok, usable(state.pool)}, else: :refused)

  defp replied?(_state, _call, reply), do: reply == :ok

  # --- commands ---------------------------------------------------------------

  def save(gateway, token),
    do: pool(%{"label" => "Pool", "gatewayUrl" => url(gateway), "agentToken" => sent(token)})

  def save_eas(token), do: eas(%{"label" => "Cloud", "accessToken" => sent(token)})
  def remove_eas, do: eas(nil)

  defp eas(fields) do
    {:ok, _} = write(%{"easDeviceHosts" => %{"eas" => fields}})
    {:ok, seen()}
  end

  defp sent(nil), do: nil
  defp sent(:unreadable), do: @unreadable
  defp sent(token), do: %{"value" => token}

  # As a client saves it: what it read, with the URL changed.
  def move(gateway) do
    {:ok, %{"settings" => settings}} = Rpc.handle("hal-c2.readSettings", %{})
    pool(%{settings["simlockDeviceHosts"]["pool"] | "gatewayUrl" => url(gateway)})
  end

  def limit(limit), do: pool(%{"maxLeases" => limit})
  def remove, do: pool(nil)

  defp pool(fields) do
    {:ok, _} = write(%{"simlockDeviceHosts" => %{"pool" => fields}})
    {:ok, seen()}
  end

  def open(thread) do
    device = %{
      "threadId" => thread,
      "hostId" => "pool",
      "deviceId" => "simlock:ios:iPhone 17",
      "platform" => "ios"
    }

    reply =
      case Devices.open(device) do
        {:ok, _} -> {:ok, last_token()}
        {:error, _} -> :refused
      end

    {reply, seen()}
  end

  def close(thread) do
    {:ok, _} = Devices.close(%{"threadId" => thread})
    {:ok, seen()}
  end

  def restart do
    :ok = HalC2.Prop.stop_service(Simlock)
    # Stopped, a crashable service is gone from its supervisor.
    {:ok, _} = Supervisor.start_child(HalC2.Prop.Services, HalC2.Prop.crashable(Simlock))
    {:ok, seen()}
  end

  # The pool and its token are read from the disk again.
  def restart_settings do
    HalC2.Prop.restart_service(Settings)
    {:ok, seen()}
  end

  def crash do
    HalC2.Prop.crash_service(Simlock)
    {:ok, seen()}
  end

  # --- what there is ------------------------------------------------------------

  defp write(changes) do
    {:ok, %{"settings" => settings, "version" => version}} =
      Rpc.handle("hal-c2.readSettings", %{})

    write = %{"settings" => Map.merge(settings, changes), "version" => version}
    Rpc.handle("hal-c2.writeSettings", write)
  end

  defp gateways, do: Process.get(:gateways)
  defp url(gateway), do: gateways()[gateway].url

  # Of the gateway asked last, which is the pool's: an open ends with its lease.
  defp last_token do
    host = Settings.settings()["simlockDeviceHosts"]["pool"]["gatewayUrl"]
    gateway = Enum.find_value(gateways(), fn {_, g} -> if g.url == host, do: g end)
    List.last(FakeSimlock.requests(gateway)).token
  end

  # The EAS host's token as the model has it.
  defp eas_token do
    settings = Settings.settings()

    with true <- is_map_key(HostTokens.hosts("easDeviceHosts", settings), "eas"),
         {:ok, token} <- HostTokens.token("easDeviceHosts", "eas", settings) do
      token
    else
      false -> :no_host
      :none -> nil
      {:error, _message} -> :unreadable
    end
  end

  # The server's word on which leases it holds; the gateway says when it has the rest back.
  defp seen do
    held = for {{_, id}, lease} <- :sys.get_state(Simlock).leases, do: {lease.gateway, id}
    {:ok, %{"sessions" => sessions}} = Devices.list(%{"inspectOnly" => true})

    for {_, gateway} <- gateways(),
        id <- FakeSimlock.leases(gateway),
        {gateway.url, id} not in held do
      url = gateway.url

      receive do
        {:simlock, ^url, {:returned, ^id}} -> :ok
      after
        HalC2.Test.Wait.ms() -> :ok
      end
    end

    %{
      eas: eas_token(),
      files:
        length(Path.wildcard(Path.join([HalC2.Paths.data_dir(), "secrets", "device-token-*"]))),
      open: Enum.sort(for s <- sessions, do: s["threadId"]),
      leased: Map.new(gateways(), fn {name, g} -> {name, length(FakeSimlock.leases(g))} end),
      sent:
        Map.new(gateways(), fn {name, g} ->
          {name, g |> FakeSimlock.requests() |> Enum.map(& &1.token) |> Enum.uniq()}
        end)
    }
  end
end
