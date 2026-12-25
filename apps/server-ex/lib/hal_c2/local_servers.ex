defmodule HalC2.LocalServers do
  @moduledoc """
  Web servers listening on this host (`subscribeDiscoveredLocalServers`), for the
  preview panel's suggestions. While anyone watches, `lsof` (`netstat -ano` on Windows) lists listening TCP
  ports every few seconds and each new one is asked for a page; those answering
  with HTML are the list. Watchers get `{:hal_c2_local_servers, mc, list}` when it
  changes.

  What a thread's agent or terminal started (`HalC2.LocalServers.Owner`) is listed under
  the thread and never asked anything: it may be a database, or a server whose log or
  first request matters to who started it. A listener whose owner cannot be told is not
  asked either, and not listed. Owners are looked up once per listener, but for an agent's
  own.
  """

  use GenServer

  alias HalC2.LocalServers.Host
  alias HalC2.LocalServers.Owner

  @interval 3_000
  @probe_timeout 1_000
  # A probe's answer, a failed one included, is reused this long.
  @cache_ttl 15_000
  @configured_max 32
  @url_max 2_048
  @local_hosts ["localhost", "127.0.0.1", "[::1]", "::1", "0.0.0.0", "[::]", "::"]

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Watches the list under `ref` (nil for none). The arity every MC has.
  """
  def subscribe(pid, ref \\ nil), do: subscribe_urls(pid, [], ref)

  @doc """
  `subscribe/2` for a client that names its configured preview addresses: the ones on
  this machine are asked for a page as written and join that client's list. A separate
  function so `subscribe(pid, ref)` keeps its meaning for a cluster member that is
  still on the older code.
  """
  def subscribe_urls(pid, urls, ref \\ nil),
    do: GenServer.call(__MODULE__, {:subscribe, pid, List.wrap(urls), ref})

  def unsubscribe(pid, ref \\ nil), do: GenServer.cast(__MODULE__, {:unsubscribe, pid, ref})

  @doc "Looks again now, for whoever watches: a server was stopped."
  def rescan, do: GenServer.cast(__MODULE__, :rescan)

  @doc "The processes that hold `port` now."
  @spec holders(:inet.port_number()) :: [pos_integer]
  def holders(port), do: Enum.uniq(for {^port, pid, _, _} <- listeners(), do: pid)

  @doc "Whether this system can tell which thread started a listener. Windows cannot."
  def owners?, do: not windows?()

  @impl true
  def init(nil) do
    # Its own HTTP client profile, which also reaches servers bound to IPv6 only.
    case :inets.start(:httpc, profile: __MODULE__) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    {:ok, _} = Application.ensure_all_started(:ssl)
    :ok = :httpc.set_options([ipfamily: :inet6fb4], __MODULE__)
    {:ok, fresh()}
  end

  # `configured` is `%{pid => %{ref => urls}}`, `sent` what each watcher was last told,
  # `owners` `{owner, start}` by `{port, pid, name}` for the last scan's listeners, and
  # `unasked` the ports nothing may be sent to.
  defp fresh,
    do: %{
      watchers: %{},
      configured: %{},
      base: nil,
      cache: %{},
      owners: %{},
      unasked: MapSet.new(),
      sent: %{},
      timer: nil
    }

  # Answers from what the last scan found; the addresses it has not asked yet are
  # probed by a scan started at once, whose result reaches the watcher as a change.
  @impl true
  def handle_call({:subscribe, pid, urls, ref}, _from, state) do
    urls = if is_list(urls), do: urls, else: []
    watchers = HalC2.Watchers.add(state.watchers, pid, ref)

    configured =
      Map.update(state.configured, pid, %{ref => urls}, &Map.put(&1, ref, urls))

    state = %{state | watchers: watchers, configured: configured}
    {:reply, {:ok, list_for(state, pid)}, scan_soon(remember(state, pid))}
  end

  @impl true
  def handle_cast({:unsubscribe, pid, ref}, state) do
    watchers = HalC2.Watchers.remove(state.watchers, pid, ref)
    state = %{state | watchers: watchers}

    state =
      case state.configured do
        %{^pid => refs} when is_map_key(watchers, pid) ->
          %{state | configured: Map.put(state.configured, pid, Map.delete(refs, ref))}

        _ ->
          forget(state, pid)
      end

    {:noreply, state}
  end

  def handle_cast(:rescan, state) when state.watchers == %{}, do: {:noreply, state}
  def handle_cast(:rescan, state), do: {:noreply, scan_soon(state)}

  @impl true
  def handle_info(:scan, state) do
    state = %{state | timer: nil}

    if state.watchers == %{} do
      {:noreply, fresh()}
    else
      state = scan(state)

      state =
        Enum.reduce(state.watchers, state, fn {pid, entry}, state ->
          list = list_for(state, pid)

          if list["servers"] != state.sent[pid] do
            HalC2.Watchers.tell(pid, entry, {:hal_c2_local_servers, node(), list})
            remember(state, pid)
          else
            state
          end
        end)

      {:noreply, schedule(state)}
    end
  end

  def handle_info({:DOWN, _ref, :process, pid, _}, state),
    do: {:noreply, forget(%{state | watchers: Map.delete(state.watchers, pid)}, pid)}

  defp forget(state, pid),
    do: %{
      state
      | configured: Map.delete(state.configured, pid),
        sent: Map.delete(state.sent, pid)
    }

  defp remember(state, pid),
    do: %{state | sent: Map.put(state.sent, pid, list_for(state, pid)["servers"])}

  # A scan now, in place of the one a few seconds off.
  defp scan_soon(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: Process.send_after(self(), :scan, 0)}
  end

  defp schedule(%{timer: nil} = state),
    do: %{state | timer: Process.send_after(self(), :scan, @interval)}

  defp schedule(state), do: state

  # What `pid` is told: the listeners found, and the configured addresses of its own
  # that serve a page. A configured address stands for the listener on its port, as it is
  # written and unasked where that listener is a thread's.
  defp list_for(state, pid) do
    base = state.base || %{"servers" => [], "scannedAt" => nil}

    configured =
      for url <- configured_urls(state, pid), server = configured(state, base, url), do: server

    ports = MapSet.new(configured, & &1["port"])

    servers =
      (Enum.reject(base["servers"], &(&1["port"] in ports)) ++ configured)
      |> Enum.uniq_by(& &1["url"])
      |> Enum.sort_by(& &1["port"])

    list = %{"servers" => servers, "scannedAt" => base["scannedAt"]}

    if configured_urls(state, pid) == [],
      do: list,
      else: Map.put(list, "configuredUrlProbing", true)
  end

  defp configured(state, base, url) do
    named = server(url)

    if unasked?(state, url) do
      with %{} = found <- Enum.find(base["servers"], &(&1["port"] == named["port"])),
           do: Map.merge(found, Map.take(named, ["host", "url"]))
    else
      if match?({true, _}, state.cache[{:url, url}]), do: named
    end
  end

  # A process that ran the code before `unasked` has a state without it.
  defp unasked?(state, url),
    do: URI.parse(url).port in Map.get(state, :unasked, MapSet.new())

  # The local web addresses `pid` named, rewritten to be asked, the first 32 of them.
  defp configured_urls(state, pid) do
    state.configured
    |> Map.get(pid, %{})
    |> Map.values()
    |> Enum.flat_map(&Enum.take(&1, @configured_max))
    |> Enum.flat_map(&local_url/1)
    |> Enum.uniq()
    |> Enum.take(@configured_max)
  end

  # `url` as it is asked and suggested: an address on every interface becomes localhost.
  defp local_url(url) when is_binary(url) do
    with {:ok, %URI{scheme: scheme, host: host} = uri} <- URI.new(url),
         true <- scheme in ["http", "https"] and host in @local_hosts do
      rewritten =
        if host in ["0.0.0.0", "[::]", "::"],
          do:
            uri |> Map.put(:host, "localhost") |> Map.update!(:path, &(&1 || "/")) |> to_string(),
          else: url

      if String.length(rewritten) <= @url_max, do: [rewritten], else: []
    else
      _ -> []
    end
  end

  defp local_url(_), do: []

  defp server(url) do
    %URI{host: host, port: port} = URI.parse(url)

    %{
      "host" => host,
      "port" => port,
      "url" => url,
      "processName" => nil,
      "pid" => nil,
      "terminal" => nil
    }
  end

  defp scan(state) do
    # `:local_servers_skew` moves the clock for the cache's sake in tests.
    now =
      System.monotonic_time(:millisecond) + Application.get_env(:hal_c2, :local_servers_skew, 0)

    entries = listeners()
    owners = owners(Map.get(state, :owners, %{}), entries)
    ports = Map.new(Enum.group_by(owners, fn {{port, _, _}, _} -> port end), &port_owner/1)
    {asked, owned} = entries |> by_port() |> Enum.split_with(&(ports[elem(&1, 0)] == :none))
    unasked = for {port, owner} <- ports, owner != :none, into: MapSet.new(), do: port

    state =
      Map.merge(state, %{
        # Looked up again are one that ended as it was looked at, and one in an agent's
        # process group, which may outlive the agent.
        owners: Map.reject(owners, fn {_, {owner, _}} -> owner in [:gone, :agent] end),
        unasked: unasked
      })

    urls =
      state.configured
      |> Map.keys()
      |> Enum.flat_map(&configured_urls(state, &1))
      |> Enum.reject(&unasked?(state, &1))

    # An answer is reused while fresh; the rest is asked at once.
    cache = Map.reject(state.cache, fn {_, {_, at}} -> now - at >= @cache_ttl end)

    targets = Enum.map(asked, &{:listener, &1}) ++ Enum.map(Enum.uniq(urls), &{:url, &1})

    cache =
      targets
      |> Enum.reject(&Map.has_key?(cache, key_of(&1)))
      |> Task.async_stream(fn target -> {key_of(target), ask(target)} end,
        timeout: @probe_timeout * 4,
        on_timeout: :kill_task
      )
      |> Enum.reduce(cache, fn
        {:ok, {key, answer}}, cache -> Map.put(cache, key, {answer, now})
        _, cache -> cache
      end)

    answered =
      for {port, pid, name, _} = key <- asked,
          {scheme, _} when is_binary(scheme) <- [cache[{:listener, key}]],
          do: listener(scheme, port, pid, name)

    servers = Enum.sort_by(answered ++ unprobed(owned, ports), & &1["port"])
    %{state | cache: cache, base: %{"servers" => servers, "scannedAt" => now()}}
  end

  defp listener(scheme, port, pid, name) do
    %{
      "host" => "localhost",
      "port" => port,
      "url" => "#{scheme}://localhost:#{port}",
      "processName" => name,
      "pid" => pid,
      "terminal" => nil
    }
  end

  # The listeners a thread or another MC started, on their word alone. What a terminal
  # left running is no longer listed once the terminal is closed.
  defp unprobed(listeners, ports) do
    terminal? = Enum.any?(ports, &match?({_, {{:thread, _, id}, _, _, _}} when id != nil, &1))
    open = if terminal?, do: MapSet.new(Host.module().shells(), &{&1.thread, &1.terminal})

    Enum.flat_map(listeners, fn {port, pid, name, _} ->
      case ports[port] do
        {{:thread, thread, nil}, start, pid, name} ->
          [owned(listener("http", port, pid, name), thread, start)]

        {{:thread, thread, terminal}, start, pid, name} ->
          at = %{"threadId" => thread, "terminalId" => terminal}

          if {thread, terminal} in open,
            do: [owned(%{listener("http", port, pid, name) | "terminal" => at}, thread, start)],
            else: []

        :other ->
          [listener("http", port, pid, name)]

        :withheld ->
          []
      end
    end)
  end

  # `processStart` is what a stop names the process by, with its pid.
  defp owned(server, thread, start),
    do: Map.merge(server, %{"threadId" => thread, "processStart" => start})

  # Who started each listener, `{owner, start}` by `{port, pid, name}`: as the last scan
  # had it, and all the new ones looked up together.
  defp owners(known, entries) do
    keys = Enum.uniq(for {port, pid, name, _} <- entries, do: {port, pid, name})
    known = Map.take(known, keys)

    case Enum.reject(keys, &is_map_key(known, &1)) do
      [] ->
        known

      new ->
        pids = new |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
        found = if owners?(), do: look_up(pids), else: Map.new(pids, &{&1, {:none, nil}})
        Enum.into(new, known, fn {_, pid, _} = key -> {key, found[pid]} end)
    end
  end

  defp look_up(pids) do
    starts = Host.module().started(pids)

    for {pid, owner} <- Owner.find(pids, Owner.facts()), into: %{} do
      case {owner, starts[pid]} do
        {{:thread, _, _}, nil} -> {pid, {:gone, nil}}
        {_, start} -> {pid, {owner, start}}
      end
    end
  end

  # What a port's listeners come to, several processes holding one often enough: a thread's
  # with `{owner, start, pid, name}` when any is, `:withheld` when any cannot be told or is
  # an agent's own, `:none` when no thread started any.
  defp port_owner({port, listeners}) do
    thread = Enum.find(listeners, &match?({_, {{:thread, _, _}, _}}, &1))
    owners = for {_, {owner, _}} <- listeners, do: owner

    cond do
      Enum.any?(owners, &(&1 in [:agent, :unknown, :gone])) ->
        {port, :withheld}

      thread ->
        {{_, pid, name}, {owner, start}} = thread
        {port, {owner, start, pid, name}}

      :other in owners ->
        {port, :other}

      true ->
        {port, :none}
    end
  end

  defp key_of({:listener, key}), do: {:listener, key}
  defp key_of({:url, url}), do: {:url, url}

  # The scheme a listener answers on, or false; whether a configured address serves a page.
  defp ask(target) do
    case Application.get_env(:hal_c2, :local_servers_probe) do
      nil -> probe(target)
      stub -> stub.(target)
    end
  end

  defp probe({:listener, {port, _, _, ipv6}}), do: probe_listener(port, ipv6)
  defp probe({:url, url}), do: web_page?(url)

  # A listener is asked over plain HTTP, then over HTTPS unless it did not answer at all.
  defp probe_listener(port, ipv6) do
    host = if ipv6, do: "[::1]", else: "127.0.0.1"

    case request("http://#{host}:#{port}/") do
      true -> "http"
      :timeout -> false
      false -> if request("https://#{host}:#{port}/") == true, do: "https", else: false
    end
  end

  defp web_page?(url), do: request(url) == true

  # `{port, pid, command, ipv6?}` for every loopback or wildcard TCP listener, one for
  # each process and address that holds a port.
  defp listeners do
    case Application.get_env(:hal_c2, :local_servers_listeners) do
      nil -> if windows?(), do: netstat_listeners(), else: lsof_listeners()
      stub when is_function(stub, 0) -> stub.()
      stub -> stub
    end
  end

  # `{port, pid, command, ipv6_only}`, one for each port.
  defp by_port(entries) do
    entries
    |> Enum.group_by(&elem(&1, 0))
    # A port bound on both stacks is asked over IPv4.
    |> Enum.map(fn {port, [{_, pid, name, _} | _] = entries} ->
      {port, pid, name, Enum.all?(entries, &elem(&1, 3))}
    end)
  end

  # `config :hal_c2, os_type:` stands in for `:os.type()` in tests.
  defp windows?, do: match?({:win32, _}, Application.get_env(:hal_c2, :os_type, :os.type()))

  # Windows has no `lsof`: `netstat -ano` lists each listening TCP port with its owner's
  # process id. The program's name is not in it, so a Windows suggestion has none.
  # Reviewed: `path` is the `netstat.exe` found on PATH and the arguments are constants.
  # sobelow_skip ["CI.System"]
  defp netstat_listeners do
    with path when is_binary(path) <- System.find_executable("netstat.exe"),
         {out, 0} <- System.cmd(path, ~w(-ano -p TCP), stderr_to_stdout: false) do
      for line <- String.split(out, ["\r\n", "\n"], trim: true),
          [_, address, pid] <- [
            Regex.run(~r/^\s*TCP\s+(\S+)\s+\S+\s+LISTENING\s+(\d+)\s*$/, line)
          ] do
        {address, String.to_integer(pid), nil}
      end
      |> loopback_or_wildcard()
    else
      _ -> []
    end
  rescue
    _ -> []
  end

  defp lsof_listeners do
    with path when is_binary(path) <- System.find_executable("lsof"),
         {out, _} <-
           System.cmd(path, ~w(-iTCP -sTCP:LISTEN -P -n -F pcn), stderr_to_stdout: false) do
      out
      |> String.split("\n", trim: true)
      |> Enum.reduce({nil, nil, []}, fn
        "p" <> pid, {_, _, acc} -> {String.to_integer(pid), nil, acc}
        "c" <> name, {pid, _, acc} -> {pid, name, acc}
        "n" <> address, {pid, name, acc} -> {pid, name, [{address, pid, name} | acc]}
        _, acc -> acc
      end)
      |> elem(2)
      |> loopback_or_wildcard()
    else
      _ -> []
    end
  rescue
    _ -> []
  end

  # `{port, pid, command, ipv6?}` from `{address, pid, command}` entries, the loopback and
  # wildcard ones only.
  defp loopback_or_wildcard(entries) do
    entries
    |> Enum.flat_map(fn {address, pid, name} ->
      case Regex.run(
             ~r/^(\*|0\.0\.0\.0|127\.0\.0\.1|\[::1\]|\[::\]|localhost):(\d+)$/,
             address
           ) do
        [_, _host, port] -> [{String.to_integer(port), pid, name, ipv6?(address)}]
        _ -> []
      end
    end)
    # This MC's own port is not a suggestion.
    |> Enum.reject(fn {port, _, _, _} -> port == Application.get_env(:hal_c2, :port, 3780) end)
  end

  defp ipv6?(address), do: String.starts_with?(address, "[")

  # Whether `url` answers with a page: HTML, or any redirect. `:timeout` when it said
  # nothing within the probe's second.
  # Reviewed: only loopback URLs reach here, probing the user's own dev servers, which often use self-signed certificates; nothing is sent or trusted beyond whether a page answers.
  # sobelow_skip ["Config.TLSVerify"]
  defp request(url) do
    case :httpc.request(
           :get,
           {String.to_charlist(url), []},
           [timeout: @probe_timeout, autoredirect: false, ssl: [verify: :verify_none]],
           [ipv6_host_with_brackets: true],
           __MODULE__
         ) do
      {:ok, {{_, status, _}, headers, _}} when status in 200..399 and status not in [204, 205] ->
        status >= 300 or
          Enum.any?(headers, fn {key, value} ->
            key == ~c"content-type" and String.contains?(to_string(value), "html")
          end)

      {:error, :timeout} ->
        :timeout

      _ ->
        false
    end
  rescue
    _ -> false
  catch
    # A handler crashing on what the listener answered (a TLS alert, say).
    :exit, _ -> false
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
end
