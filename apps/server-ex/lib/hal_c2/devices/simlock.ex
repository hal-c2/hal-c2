defmodule HalC2.Devices.Simlock do
  @moduledoc """
  Devices leased from the Simlock gateways the user runs: the pools in the
  `simlockDeviceHosts` setting (`HalC2.Devices.HostTokens`), served while
  `simlockDeviceHostsEnabled` and device support are on.

  A pool lists a device per model it offers. Opening one leases it through the gateway's
  agent-device front, with an agent-device session of its own that the thread's agent then
  drives, and lists the leased device beside the models. The lease is renewed while a thread
  has the device open and returned when none has, when the pool is removed, turned off or
  given another gateway, and at the pool's age limit.

  A lease is a folder: the gateway, token and session it was opened with, which is all that
  returning it takes (`give_back/1`). So returning one never waits on a secret provider,
  the token is in no process state, and what an MC that crashed left is returned by the
  next. The server decides; the gateway and CLI are talked to in the caller or in the
  server's tasks. What it lists, `HalC2.Devices` publishes with its own.

  A pool's token goes to its own gateway only. The machine's own agent-device token
  (`AGENT_DEVICE_DAEMON_BASE_URL` and `_AUTH_TOKEN`) stands in for a pool with none, and
  for that one gateway.
  """

  use GenServer, shutdown: 15_000

  require Logger

  alias HalC2.Devices.HostTokens
  alias HalC2.SourceControl.Http

  @kind "simlockDeviceHosts"
  @front "/v1/agent-device"
  @catalog_ttl 60_000
  @renew_interval 120_000
  @request_timeout 15_000
  # Within the server's shutdown.
  @return_timeout 10_000
  # The gateway queues a lease for up to five minutes while every device is busy.
  @open_timeout 420_000
  @command_timeout 120_000
  @own_env ~w(BASE_URL AUTH_TOKEN)
           |> Enum.map(&"AGENT_DEVICE_DAEMON_#{&1}")
           |> Enum.concat(~w(AGENT_DEVICE_CONFIG AGENT_DEVICE_STATE_DIR AGENT_DEVICE_SESSION))

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Whether `host` is one of the pools served now."
  def pool?(host), do: is_map_key(pools(HalC2.Settings.settings()), host)

  defp pools(settings) do
    if settings["simlockDeviceHostsEnabled"] == true and HalC2.Devices.enabled?(settings),
      do: HostTokens.hosts(@kind, settings),
      else: %{}
  end

  @doc """
  Lists the devices of the pools, or of `only` one, whose list is not a fresh one. With
  `:fresh` a token that could not be read is read again.
  """
  def refresh(only \\ nil, read \\ :held) do
    if GenServer.whereis(__MODULE__) do
      settings = HalC2.Settings.settings()

      __MODULE__
      |> GenServer.call({:stale, only, pools(settings)})
      |> Task.async_stream(
        fn {id, pool} ->
          answer = catalog(id, pool, settings, read)
          GenServer.call(__MODULE__, {:listed, id, pool, answer})
        end,
        timeout: :infinity,
        max_concurrency: 8
      )
      |> Stream.run()
    end

    :ok
  end

  @doc """
  Opens a pool's device in a thread: leases one of the model named, or shares the leased
  one named. Returns the thread's session.
  """
  def open(%{"threadId" => thread, "hostId" => host, "deviceId" => device}) do
    refresh(host, :fresh)
    GenServer.call(__MODULE__, {:open, thread, host, device}, :infinity)
  end

  @doc "Closes a thread's session; the lease goes back when it was the last."
  def close(session), do: GenServer.call(__MODULE__, {:close, session})

  @doc "The agent-device flags that drive a leased device."
  def agent_args(host, device) do
    case GenServer.call(__MODULE__, {:lease, host, device}) do
      nil -> unavailable(host, "This Simlock device is no longer leased. Open it again.")
      lease -> {:ok, ["--config", config(lease.dir), "--session", lease.session]}
    end
  end

  @doc """
  `device.simlockIdentity`: whom a gateway says a token is, for the pool's editor. The token
  is `agentToken`, which the user has typed, else the one the pool would use there.
  """
  def identity(input) do
    settings = HalC2.Settings.settings()
    id = input["hostId"]
    saved = is_binary(id) && HostTokens.hosts(@kind, settings)[id]
    asked = input["gatewayUrl"] || (saved && saved["gatewayUrl"])
    gateway = if asked, do: HostTokens.gateway(asked), else: elem(machine(), 0)

    with {:ok, gateway} <- editor_gateway(asked, gateway),
         {:ok, source, read} <- editor_token(input["agentToken"], id, saved, gateway, settings),
         owner = if(source == "env", do: "this machine", else: "this environment"),
         {:ok, %{"name" => name, "role" => role}} <- who(gateway, read, owner),
         :ok <- agent_role(role) do
      {:ok, %{"gatewayUrl" => gateway, "signedInAs" => name, "tokenSource" => source}}
    else
      {:error, reason} ->
        {:error,
         %{"_tag" => "DeviceSimlockIdentityError", "reason" => reason, "message" => reason}}
    end
  end

  defp editor_gateway(_asked, gateway) when gateway != nil, do: {:ok, gateway}

  defp editor_gateway(nil, nil),
    do: {:error, "This machine's agent-device does not point at a Simlock gateway."}

  defp editor_gateway(_asked, nil),
    do: {:error, "The gateway URL is not one like https://pool.example."}

  defp editor_token(typed, id, saved, gateway, settings) do
    typed = if is_binary(typed), do: String.trim(typed), else: ""
    same? = saved && HostTokens.gateway(saved["gatewayUrl"]) == gateway
    read = if same?, do: &HostTokens.token(@kind, id, settings, &1), else: fn _ -> :none end

    cond do
      typed != "" ->
        {:ok, "entered", fn _ -> {:ok, typed} end}

      same? && saved["agentToken"] ->
        {:ok, "settings", read}

      match?({^gateway, _}, machine()) ->
        {:ok, "env", fn _ -> {:ok, elem(machine(), 1)} end}

      saved && saved["agentToken"] ->
        {:error, "The saved token is for another gateway. Enter one for this gateway."}

      true ->
        {:error, "No agent token for this gateway on this machine."}
    end
  end

  defp agent_role("agent"), do: :ok

  defp agent_role(role) do
    # The gateway's word, which could be anything.
    kind = if role in ~w(admin worker viewer), do: "a #{role} token", else: "not an agent token"
    {:error, "That is #{kind}. Create one with --role agent."}
  end

  # --- tokens -------------------------------------------------------------------------------

  # The gateway this machine's agent-device is set to use, and its token.
  defp machine do
    url = String.trim(System.get_env("AGENT_DEVICE_DAEMON_BASE_URL", ""))
    token = String.trim(System.get_env("AGENT_DEVICE_DAEMON_AUTH_TOKEN", ""))
    front? = url |> String.trim_trailing("/") |> String.ends_with?(@front)

    if front? and token =~ ~r/\A[\x21-\x7e]+\z/ and HostTokens.gateway(url),
      do: {HostTokens.gateway(url), token},
      else: {nil, nil}
  end

  # Only a pool with no token has the machine's: one that cannot be read is an error.
  defp pool_token(id, pool, settings) do
    gateway = HostTokens.gateway(pool["gatewayUrl"])

    fn read ->
      with :none <- HostTokens.token(@kind, id, settings, read) do
        case machine() do
          {^gateway, token} -> {:ok, token}
          _ -> {:error, "Add an agent token for #{pool["label"]} in Settings."}
        end
      end
    end
  end

  # Asks the gateway with the token held, and once more with the token read again when the
  # gateway refuses it (one rotated in its vault) or, for `:fresh`, when none could be read.
  defp ask(gateway, token, owner, read, request) do
    case token.(:held) do
      {:ok, held} ->
        with {:error, {:status, status}} when status in [401, 403] <- request.(held),
             {:ok, again} when again != held <- token.(:fresh) do
          again |> request.() |> asked(again, gateway, owner)
        else
          {:error, message} when is_binary(message) -> {:error, message}
          {:ok, ^held} -> {:error, failure({:status, 401}, gateway, owner)}
          answer -> asked(answer, held, gateway, owner)
        end

      {:error, _} when read == :fresh ->
        with {:ok, again} <- token.(:fresh),
             do: again |> request.() |> asked(again, gateway, owner)

      {:error, message} ->
        {:error, message}
    end
  end

  defp asked({:ok, answer}, token, _gateway, _owner), do: {:ok, answer, token}

  defp asked({:error, error}, _token, gateway, owner),
    do: {:error, failure(error, gateway, owner)}

  defp who(gateway, token, owner) do
    with {:ok, identity, _token} <-
           ask(gateway, token, owner, :fresh, &request(:get, gateway, "/v1/identity", &1)) do
      case identity do
        %{"name" => name, "role" => role} when is_binary(name) and is_binary(role) ->
          {:ok, identity}

        _ ->
          {:error, failure(:unreadable, gateway, owner)}
      end
    end
  end

  # --- the gateway ----------------------------------------------------------------------------

  # Never a redirect: the token is for this gateway.
  defp request(method, gateway, path, token, opts \\ []) do
    opts = Keyword.put_new(opts, :timeout, @request_timeout)

    case Http.request(method, gateway <> path, [{"authorization", "Bearer " <> token}], opts) do
      {:ok, status, _headers, body} when status in 200..299 ->
        case JSON.decode(body) do
          {:ok, answer} -> {:ok, answer}
          _ when method == :get -> {:error, :unreadable}
          _ -> {:ok, nil}
        end

      {:ok, status, _headers, _body} ->
        {:error, {:status, status}}

      {:error, :too_large} ->
        {:error, :unreadable}

      {:error, _} ->
        {:error, :unreachable}
    end
  end

  # What went wrong, without the gateway's own words.
  defp failure({:status, status}, _gateway, owner) when status in [401, 403],
    do: "The Simlock gateway refused the agent token for #{owner}."

  defp failure({:status, status}, gateway, _owner),
    do: "The Simlock gateway at #{gateway} answered HTTP #{status}."

  defp failure(:unreachable, gateway, _owner),
    do: "The Simlock gateway at #{gateway} could not be reached."

  defp failure(:unreadable, gateway, _owner),
    do: "The Simlock gateway at #{gateway} sent an answer HAL-C2 could not read."

  # `{:ok, devices, complete?}`. A platform with no devices has its workers reconnecting most
  # often, so such a list is not kept.
  defp catalog(id, pool, settings, read) do
    gateway = HostTokens.gateway(pool["gatewayUrl"])

    with {:ok, answer, _token} <-
           ask(
             gateway,
             pool_token(id, pool, settings),
             pool["label"],
             read,
             &request(:get, gateway, "/v1/catalog", &1)
           ) do
      platforms =
        for %{"platform" => p} = entry when p in ~w(ios android) <- entries(answer), do: entry

      listed = Enum.map(platforms, &models(id, &1))
      {:ok, Enum.concat(listed), listed != [] and [] not in listed}
    end
  end

  defp entries(%{"platforms" => entries}) when is_list(entries), do: entries
  defp entries(_answer), do: []

  defp models(id, %{"platform" => platform} = entry) do
    classes = map(entry["modelClasses"])
    workers = map(entry["modelWorkers"])

    for {model, [_ | _] = runtimes} <- Enum.sort(map(entry["modelRuntimes"])),
        workers[model] != [],
        classes[model] in [nil, "phone", "tablet"] do
      system = if platform == "ios", do: "iOS", else: "Android"

      %{
        "hostId" => id,
        "id" => "simlock:#{platform}:#{model}",
        "platform" => platform,
        "name" => model,
        "version" => "#{system} #{List.last(runtimes)}",
        "booted" => false,
        "physical" => false
      }
    end
  end

  defp map(%{} = value), do: value
  defp map(_value), do: %{}

  # --- leasing --------------------------------------------------------------------------------

  # In a task of the server's: `{:ok, lease}`, or `{:error, reason}` with nothing leased.
  defp lease(id, pool, device) do
    gateway = HostTokens.gateway(pool["gatewayUrl"])
    token = pool_token(id, pool, HalC2.Settings.settings())
    ask = &request(:get, gateway, "/v1/identity", &1)

    with {:ok, _identity, token} <- ask(gateway, token, pool["label"], :fresh, ask),
         {:ok, cli} <- cli() do
      dir = Path.join(root(), random())
      session = "hal-c2-" <> random()
      write_config(dir, gateway, token)

      lease = %{
        host: id,
        gateway: gateway,
        dir: dir,
        session: session,
        device: %{device | "booted" => true}
      }

      with {:ok, _} <-
             agent_device(cli, lease, ["connect", "proxy", "--daemon-base-url", gateway <> @front]),
           {:ok, _} <-
             agent_device(
               cli,
               lease,
               ["open", "--platform", device["platform"], "--device", device["name"]],
               @open_timeout
             ),
           {:recorded, lease_id} when lease_id != nil <- {:recorded, lease_id(dir)} do
        {:ok, put_in(lease.device["id"], lease_id)}
      else
        failed ->
          # A lease the CLI recorded nowhere is ended by its session.
          if lease_id(dir) == nil, do: agent_device(cli, lease, ["close"])
          give_back(dir)

          case failed do
            {:error, reason} -> {:error, reason}
            {:recorded, nil} -> {:error, "agent-device recorded no Simlock lease."}
          end
      end
    end
  end

  defp cli do
    case HalC2.Devices.agent_cli() do
      {:ok, cli} -> {:ok, cli}
      {:error, %{"reason" => reason}} -> {:error, reason}
    end
  end

  # What the machine's own agent-device is set to is taken out: it is another gateway's.
  defp agent_device(%{"node" => node, "entry" => entry}, lease, args, timeout \\ @command_timeout) do
    unset = Enum.flat_map(@own_env, &["-u", &1])
    set = ~w(AGENT_DEVICE_NO_UPDATE_NOTIFIER=1 NO_COLOR=1 FORCE_COLOR=0)
    own = ["--session", lease.session, "--config", config(lease.dir), "--json"]

    case HalC2.Devices.run("env", unset ++ set ++ [node, entry | args] ++ own, timeout: timeout) do
      %{code: 0} ->
        {:ok, nil}

      %{code: 124} ->
        {:error, "agent-device #{hd(args)} did not finish in time."}

      %{code: code, stdout: out} ->
        case JSON.decode(out) do
          {:ok, %{"error" => %{"message" => message} = error}} when is_binary(message) ->
            said = Enum.filter([message, error["hint"]], &is_binary/1)
            {:error, said |> Enum.join(" ") |> HalC2.Redact.text() |> String.slice(0, 2_000)}

          _ ->
            {:error, "agent-device #{hd(args)} failed (exit code #{code})."}
        end
    end
  end

  defp root, do: Path.join([HalC2.Paths.data_dir(), "device", "simlock"])
  defp config(dir), do: Path.join(dir, "agent-device.json")
  defp random, do: 12 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

  # A folder of the lease's own, that only this user can read.
  # sobelow_skip ["Traversal.FileModule"]
  defp write_config(dir, gateway, token) do
    HalC2.Paths.mkdir_private!(dir)
    HalC2.Paths.create_private!(config(dir))

    File.write!(
      config(dir),
      JSON.encode!(%{
        "daemonBaseUrl" => gateway <> @front,
        "daemonAuthToken" => token,
        "stateDir" => dir
      })
    )
  end

  # agent-device writes down the lease its session holds.
  # sobelow_skip ["Traversal.FileModule"]
  defp lease_id(dir) do
    Enum.find_value(Path.wildcard(Path.join([dir, "remote-connections", "*.json"])), fn file ->
      with {:ok, text} <- File.read(file),
           {:ok, %{"leaseId" => id}} when is_binary(id) and id != "" <- JSON.decode(text),
           do: id,
           else: (_ -> nil)
    end)
  end

  # Returns the lease in `dir` to its pool, wiped there, and removes the folder. One the
  # gateway does not take back ends by itself, once it is not renewed.
  defp give_back(dir) do
    with id when id != nil <- lease_id(dir),
         {:error, error} when error != {:status, 404} <-
           lease_request(:delete, dir, id, "", timeout: @return_timeout) do
      Logger.warning("Simlock lease #{id} was not returned to its pool: #{inspect(error)}")
    end

    HalC2.Paths.remove_tree(dir)
    :ok
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp lease_request(method, dir, id, path, opts) do
    with {:ok, text} <- File.read(config(dir)),
         {:ok, %{"daemonBaseUrl" => url, "daemonAuthToken" => token}} <- JSON.decode(text) do
      path = "/v1/leases/" <> URI.encode(id, &URI.char_unreserved?/1) <> path
      request(method, String.replace_suffix(url, @front, ""), path, token, opts)
    else
      _ -> {:error, :no_config}
    end
  end

  defp unavailable(host, reason, label \\ nil),
    do:
      {:error,
       %{
         "_tag" => "DeviceHostUnavailableError",
         "hostId" => host,
         "reason" => reason,
         "message" => "Device host #{label || host} is unavailable: #{reason}"
       }}

  # --- server ---------------------------------------------------------------------------------

  @impl true
  def init(nil) do
    # So an MC that stops returns its leases.
    Process.flag(:trap_exit, true)
    HalC2.Settings.watch(self())

    state = %{
      pools: pools(HalC2.Settings.settings()),
      # By pool: its devices, why there are none, and until when the list is a fresh one.
      catalogs: %{},
      # By pool and lease id, with the sessions of the threads that have the device open.
      leases: %{},
      # The server's tasks by monitor, each with what it is for:
      # `{:open, from, thread, pool id, pool, device}`, `{:renew, lease}` or `:return`.
      jobs: %{}
    }

    {:ok, state, {:continue, :left_over}}
  end

  @impl true
  def handle_continue(:left_over, state),
    do: {:noreply, left_over() |> Enum.reduce(state, &return/2) |> publish()}

  defp left_over, do: Path.wildcard(Path.join(root(), "*"))

  @impl true
  def handle_call({:stale, only, pools}, _from, state) do
    stale =
      for {id, pool} <- pools,
          only in [nil, id],
          not fresh?(state.catalogs[id]),
          do: {id, pool}

    {:reply, stale, state}
  end

  def handle_call({:listed, id, pool, answer}, _from, state) do
    # A pool that changed meanwhile is another one.
    if state.pools[id] == pool do
      catalog =
        case answer do
          {:ok, devices, true} -> %{devices: devices, error: nil, until: now() + @catalog_ttl}
          {:ok, devices, false} -> %{devices: devices, error: nil, until: nil}
          {:error, reason} -> %{devices: [], error: reason, until: nil}
        end

      {:reply, :ok, publish(put_in(state.catalogs[id], catalog))}
    else
      {:reply, :ok, state}
    end
  end

  def handle_call({:open, thread, host, device_id}, from, state) do
    pool = state.pools[host]
    lease = state.leases[{host, device_id}]
    device = pool && Enum.find(devices_of(state, host), &(&1["id"] == device_id))

    cond do
      pool == nil ->
        {:reply, unavailable(host, "Unknown host."), state}

      lease != nil ->
        {session, state} = record(state, thread, lease)
        {:reply, {:ok, session}, publish(state)}

      reason = state.catalogs[host][:error] ->
        {:reply, unavailable(host, reason, pool["label"]), state}

      device == nil ->
        {:reply,
         unavailable(
           host,
           "The pool does not list the device #{String.slice(device_id, 0, 200)} now. List its devices again.",
           pool["label"]
         ), state}

      in_use(state, host) >= pool["maxLeases"] ->
        reason =
          "The pool's device limit is reached: #{pool["label"]} is limited to " <>
            "#{pool["maxLeases"]} at once. Close one of its devices first."

        {:reply, unavailable(host, reason, pool["label"]), state}

      true ->
        job = {:open, from, thread, host, pool, device}
        {:noreply, state |> start(job, fn -> lease(host, pool, device) end) |> publish()}
    end
  end

  def handle_call({:close, session}, _from, state) do
    key = {session["hostId"], session["deviceId"]}

    case state.leases[key] do
      nil ->
        {:reply, :ok, state}

      lease ->
        lease = %{lease | sessions: List.delete(lease.sessions, session)}

        state =
          if lease.sessions == [],
            do: end_lease(state, key),
            else: put_in(state.leases[key], lease)

        {:reply, :ok, publish(state)}
    end
  end

  def handle_call({:lease, host, device}, _from, state),
    do: {:reply, state.leases[{host, device}], state}

  @impl true
  def handle_cast(:publish, state), do: {:noreply, publish(state)}

  @impl true
  def handle_info({:hal_c2_settings, _mc, settings}, state) do
    pools = pools(settings)

    if pools == state.pools do
      {:noreply, state}
    else
      state = %{
        state
        | pools: pools,
          catalogs: Map.filter(state.catalogs, fn {id, _} -> pools[id] == state.pools[id] end)
      }

      gone =
        for {key, lease} <- state.leases, not serves?(state, lease.host, lease.gateway), do: key

      {:noreply, gone |> Enum.reduce(state, &end_lease(&2, &1)) |> publish()}
    end
  end

  def handle_info({:renew, key}, state) when is_map_key(state.leases, key) do
    lease = state.leases[key]

    if now() >= ends_at(state, lease) do
      {:noreply, state |> end_lease(key) |> publish()}
    else
      renew = fn -> lease_request(:post, lease.dir, elem(key, 1), "/renew", body: %{}) end
      {:noreply, state |> start({:renew, key}, renew) |> renew_later(key)}
    end
  end

  def handle_info({ref, result}, state) when is_map_key(state.jobs, ref) do
    Process.demonitor(ref, [:flush])
    {{_task, job}, state} = pop_in(state.jobs[ref])
    {:noreply, finish(state, job, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state.jobs, ref) do
    {{_task, job}, state} = pop_in(state.jobs[ref])
    {:noreply, finish(state, job, {:error, "Opening the device failed unexpectedly."})}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  # What a task had begun is returned here too, once it can lease nothing more.
  def terminate(_reason, state) do
    for {_ref, {task, _job}} <- state.jobs, do: Task.shutdown(task, :brutal_kill)

    left_over()
    |> Task.async_stream(&give_back/1, timeout: :infinity, max_concurrency: 20)
    |> Stream.run()
  end

  defp finish(state, {:open, from, thread, host, pool, _device}, {:ok, lease}) do
    if serves?(state, host, lease.gateway) do
      key = {host, lease.device["id"]}
      lease = Map.merge(lease, %{sessions: [], opened: now()})
      {session, state} = record(put_in(state.leases[key], lease), thread, lease)
      state = state |> renew_later(key) |> publish()
      # Once it is published: the caller finds the device where `HalC2.Devices` lists it.
      GenServer.reply(from, {:ok, session})
      state
    else
      reason = "The pool was turned off or changed while the device was opening."
      GenServer.reply(from, unavailable(host, reason, pool["label"]))
      publish(return(lease.dir, state))
    end
  end

  defp finish(state, {:open, from, _thread, host, pool, _device}, {:error, reason}) do
    GenServer.reply(from, unavailable(host, reason, pool["label"]))
    publish(state)
  end

  # The gateway ended it.
  defp finish(state, {:renew, key}, {:error, {:status, 404}})
       when is_map_key(state.leases, key),
       do: state |> end_lease(key) |> publish()

  defp finish(state, {:renew, {_host, id}}, {:error, error}) do
    Logger.warning("Simlock lease #{id} was not renewed: #{inspect(error)}")
    state
  end

  defp finish(state, _job, _result), do: state

  defp fresh?(catalog), do: catalog[:until] != nil and catalog.until > now()

  defp serves?(state, host, gateway),
    do: HostTokens.gateway(state.pools[host]["gatewayUrl"]) == gateway

  defp devices_of(state, host), do: state.catalogs[host][:devices] || []

  defp in_use(state, host) do
    Enum.count(state.leases, fn {_, lease} -> lease.host == host end) +
      Enum.count(state.jobs, &match?({_, {_, {:open, _, _, ^host, _, _}}}, &1))
  end

  defp record(state, thread, lease) do
    id = lease.device["id"]

    session = %{
      "threadId" => thread,
      "hostId" => lease.host,
      "deviceId" => id,
      "platform" => lease.device["platform"],
      "openedAt" => HalC2.Devices.now()
    }

    others = Enum.reject(lease.sessions, &(&1["threadId"] == thread))
    {session, put_in(state.leases[{lease.host, id}].sessions, others ++ [session])}
  end

  defp ends_at(state, lease),
    do: lease.opened + state.pools[lease.host]["maxLeaseMinutes"] * 60_000

  defp renew_later(state, key) do
    interval = Application.get_env(:hal_c2, :simlock_renew_interval, @renew_interval)
    left = ends_at(state, state.leases[key]) - now()
    Process.send_after(self(), {:renew, key}, left |> min(interval) |> max(0))
    state
  end

  defp end_lease(state, key) do
    {lease, state} = pop_in(state.leases[key])
    return(lease.dir, state)
  end

  defp return(dir, state) do
    start(state, :return, fn -> give_back(dir) end)
  end

  defp start(state, job, fun) do
    task = Task.async(fun)
    put_in(state.jobs[task.ref], {task, job})
  end

  # `HalC2.Devices` never calls this server from its own, so this cannot wait on itself.
  defp publish(state) do
    if GenServer.whereis(HalC2.Devices), do: GenServer.call(HalC2.Devices, {:pools, view(state)})
    state
  end

  defp view(state) do
    leases = Map.values(state.leases)

    %{
      "supports" => true,
      "hosts" => for({id, pool} <- Enum.sort(state.pools), do: summary(state, id, pool)),
      "statuses" => Map.new(state.pools, fn {id, _} -> {id, status(state.catalogs[id])} end),
      "devices" =>
        Enum.map(leases, & &1.device) ++
          Enum.flat_map(Map.keys(state.pools), &devices_of(state, &1)),
      "sessions" => Enum.flat_map(leases, & &1.sessions),
      "booting" =>
        for(
          {_, {_, {:open, _, thread, _, _, device}}} <- state.jobs,
          do: Map.put(device, "threadId", thread)
        )
    }
  end

  defp summary(state, id, pool) do
    %{
      "id" => id,
      "kind" => "simlock",
      "label" => pool["label"],
      "platforms" => platforms(state.catalogs[id]),
      "hubInstalled" => true,
      "agentDeviceInstalled" => true
    }
  end

  # Nothing until the gateway has answered.
  defp platforms(nil), do: []

  defp platforms(%{devices: devices, error: error}) do
    for {platform, name} <- [{"ios", "iOS"}, {"android", "Android"}] do
      if Enum.any?(devices, &(&1["platform"] == platform)),
        do: %{"platform" => platform, "available" => true},
        else: %{
          "platform" => platform,
          "available" => false,
          "reason" => error || "The pool has no #{name} devices."
        }
    end
  end

  defp status(nil), do: %{"status" => "idle"}
  defp status(%{error: nil}), do: %{"status" => "ready"}
  defp status(%{error: reason}), do: %{"status" => "failed", "detail" => reason}

  # Milliseconds, only to be compared.
  defp now,
    do:
      Application.get_env(:hal_c2, :simlock_clock, fn -> System.monotonic_time(:millisecond) end).()
end
