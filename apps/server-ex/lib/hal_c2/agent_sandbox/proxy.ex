defmodule HalC2.AgentSandbox.Proxy do
  @moduledoc """
  The egress proxy of the agent sandbox: an HTTP `CONNECT` proxy that lets a sandboxed
  agent reach the hosts on its allowlist and nothing else. Each allowlist gets its own
  listener, so what a connection may reach is fixed by where it came in, not by
  anything the agent says.

  On Linux a listener is a Unix socket `s` in a folder of its own, which the sandbox
  binds in (`HalC2.AgentSandbox.Bubblewrap`); on macOS a loopback TCP port. The folder
  keeps the allowlist (`hosts`) and, for a thread's agents, the thread (`thread`): a
  thread's agents go out through a listener of their own, so a connection the allowlist
  turns away is told to that thread (`HalC2.AgentSandbox.Refusals`). A durable agent (`HalC2.Subprocess.Durable`) records
  the folder it goes out through in its own (`used_by/2`), and a new MC listens again
  on the folders those name, so an agent that outlived the MC keeps its way out, and
  removes the rest.

  A listener stays open while something uses it: a process that asked for it
  (`listen/2`, monitored: the turn starting, the runtime that launches a contained
  program, `HalC2.Subprocess`), one that took over a durable program going out through
  it (`adopted/1`), or a durable program's record (`used_by/3`). When the last of them
  ends (the monitor fires, or `HalC2.Subprocess.Durable` removes a program's folder and
  says so, `durable_gone/0`), the listener closes and its folder goes. So a thread
  whose runtime stopped, or whose allowed hosts changed, keeps no listener behind.

  Each listener's acceptor is linked to the proxy, which traps its exit and listens on
  that allowlist again: one listener's failure never takes the others down.

  A listener has at most `@connections` connections at once, as each holds two of the
  MC's file descriptors, which every thread shares: one past that waits, unaccepted,
  until another ends.

  It also keeps which sandbox each thread's provider session was started in
  (`session/1`), which `reseat/3` compares to restart a session whose sandbox changed.
  A durable program keeps the same record in its own folder
  (`HalC2.Subprocess.Durable.sandboxes/0`), which the proxy reads back when it starts,
  so a session that outlived the MC (or the proxy) is not restarted for nothing.
  """

  use GenServer

  require Logger

  @type endpoint :: %{socket: String.t()} | %{port: pos_integer}

  @sessions :hal_c2_agent_sandbox_sessions
  @workers :hal_c2_agent_sandbox_proxy_workers
  @head_limit 8_192
  @head_timeout 10_000
  @connect_timeout 10_000
  # The most connections a listener has at once (`:agent_sandbox_connections` in tests).
  @connections 256
  # How long an acceptor waits when the system is out of file descriptors, or its
  # listener has all the connections it may.
  @accept_backoff 200
  # The file in a durable program's folder naming the listener folder it uses.
  @egress "egress"
  # sockaddr_un holds 108 bytes.
  @max_socket_path 100

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  The listener for `hosts` (patterns `host`, `*.domain`, each with an optional `:port`;
  443 when none), opened if it is not yet. With `thread_id` the listener is that
  thread's own, and the hosts it refuses are shown in the thread. It stays open at
  least until the calling process ends.
  """
  @spec listen([String.t()], String.t() | nil) :: {:ok, endpoint} | {:error, String.t()}
  def listen(hosts, thread_id \\ nil) do
    GenServer.call(__MODULE__, {:listen, hosts |> Enum.uniq() |> Enum.sort(), thread_id})
  catch
    :exit, reason ->
      {:error, "The agent sandbox's egress proxy is not running (#{inspect(reason)})."}
  end

  @doc """
  `listen/2` for a review sandbox's program (`HalC2.ReviewSandbox`): refused once the
  review's lease has closed. The lease is checked in this process, where `close_thread/1`
  runs too, and a close deletes the binding before it closes the listeners, so a
  listener is never opened after the close that should have taken it.
  """
  @spec listen_review([String.t()], String.t()) :: {:ok, endpoint} | {:error, String.t()}
  def listen_review(hosts, thread_id) when is_binary(thread_id) do
    GenServer.call(
      __MODULE__,
      {:listen_review, hosts |> Enum.uniq() |> Enum.sort(), thread_id}
    )
  catch
    :exit, reason ->
      {:error, "The agent sandbox's egress proxy is not running (#{inspect(reason)})."}
  end

  @doc """
  Immediately closes every egress listener owned by `thread_id` and deletes its folder.
  Used when a review sandbox closes (deadline, token budget, or report) so any running
  process loses outbound access at once: when it returns, the listeners and every
  connection through them are gone. It waits for the proxy however busy it is. When the
  proxy is down, or goes down before it answers, the thread's connections are killed
  here: the table that tracks them outlives the proxy (`connections_table/0`).
  """
  @spec close_thread(String.t()) :: :ok
  def close_thread(thread_id) when is_binary(thread_id) do
    GenServer.call(__MODULE__, {:close_thread, thread_id}, :infinity)
  catch
    :exit, _ -> kill_thread_workers(thread_id)
  end

  @doc """
  Makes the table of the connections the proxy tracks, owned by the caller:
  `HalC2.Application.start/2`, so they can still be found and killed after the proxy
  goes down. The sessions' table stays the proxy's, read back from the durable programs
  each time it starts.
  """
  @spec connections_table() :: :ok
  def connections_table do
    if :ets.whereis(@workers) == :undefined,
      do: :ets.new(@workers, [:named_table, :public, :bag, read_concurrency: true])

    :ok
  end

  @doc """
  The calling process takes over the durable program in `durable_dir` (`HalC2.Subprocess.adopt/3`):
  the listener it goes out through stays open at least until the caller ends.
  """
  @spec adopted(String.t()) :: :ok
  # `durable_dir` is a durable program's own folder; the file name is fixed.
  # sobelow_skip ["Traversal.FileModule"]
  def adopted(durable_dir) do
    case File.read(Path.join(durable_dir, @egress)) do
      {:ok, name} -> GenServer.call(__MODULE__, {:hold, String.trim(name)})
      _ -> :ok
    end
  catch
    :exit, _ -> :ok
  end

  @doc "A durable program's folder is gone: the listeners nothing uses any more close."
  @spec durable_gone() :: :ok
  def durable_gone, do: GenServer.cast(__MODULE__, :sweep)

  @doc "The sandbox key `thread_id`'s provider session started in: a key, `:off`, or nil when unknown."
  @spec session(String.t()) :: String.t() | :off | nil
  def session(thread_id) do
    case :ets.lookup(@sessions, thread_id) do
      [{_, key}] -> key
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Records the sandbox key (or `:off`) `thread_id`'s provider session starts in."
  @spec put_session(String.t(), String.t() | :off) :: :ok
  def put_session(thread_id, key) do
    :ets.insert(@sessions, {thread_id, key})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Readies `thread_id`'s provider session for a turn that wants the sandbox `wanted` (a
  key, or `:off`). A session runs in the sandbox it started in, so one that started in
  another (turned on or off, or its allowlist or folders changed) is stopped by
  `release`, and the turn starts it again in the new one. A session nothing recorded
  restarts when the turn wants a sandbox. `release` answers `:ok` once the session is
  gone, or anything else when it is busy and keeps running.
  """
  @spec reseat(String.t(), String.t() | :off, (-> :ok | term)) :: :ok | {:error, String.t()}
  def reseat(thread_id, wanted, release) do
    started = session(thread_id)

    result =
      cond do
        started == wanted or (started == nil and wanted == :off) -> :ok
        release.() == :ok -> :ok
        true -> {:error, "the provider's session is busy"}
      end

    if result == :ok, do: put_session(thread_id, wanted)
    result
  end

  @doc """
  Whether `hosts` lets a connection through to `host` on `port`. A pattern without a
  port means 443; `*.domain` matches the domain's subdomains, not the domain itself.
  """
  @spec allowed?([String.t()], String.t(), non_neg_integer) :: boolean
  def allowed?(hosts, host, port) do
    host = host |> String.downcase() |> String.trim_trailing(".")

    Enum.any?(hosts, fn entry ->
      {pattern, allowed_port} = split_port(String.downcase(entry))

      allowed_port == port and
        case pattern do
          "*." <> domain -> String.ends_with?(host, "." <> domain)
          exact -> host == exact
        end
    end)
  end

  defp split_port(entry) do
    case Regex.run(~r/^(.*):(\d+)$/, entry) do
      [_, pattern, port] -> {pattern, String.to_integer(port)}
      nil -> {entry, 443}
    end
  end

  @doc """
  Records in `durable_dir`, a durable program's folder, that it goes out through the
  listener of `hosts` (`thread_id`'s own, when given), so the next MC listens there
  again for it.
  """
  @spec used_by(String.t(), [String.t()], String.t() | nil) :: :ok | {:error, File.posix()}
  # `durable_dir` is a durable program's own folder; the file name is fixed.
  # sobelow_skip ["Traversal.FileModule"]
  def used_by(durable_dir, hosts, thread_id \\ nil),
    do: File.write(Path.join(durable_dir, @egress), folder(hosts, thread_id))

  # The name of the listener folder of `hosts`, a thread's own apart from the shared one.
  defp folder(hosts, thread_id) do
    list = hosts |> Enum.uniq() |> Enum.sort() |> Enum.join("\n")
    hash(if(thread_id, do: "thread " <> thread_id <> "\n" <> list, else: list), 12)
  end

  @doc "The folder the listeners live in."
  @spec base_dir() :: String.t()
  def base_dir do
    Application.get_env(:hal_c2, :agent_sandbox_socket_dir) ||
      Path.join(
        System.get_env("XDG_RUNTIME_DIR") || System.tmp_dir!(),
        "hal-c2-egress-" <> hash(HalC2.Paths.data_dir(), 8)
      )
  end

  @impl true
  # Only folders under `base_dir/0`, and their fixed `hosts` and `thread` files.
  # sobelow_skip ["Traversal.FileModule"]
  def init(_opts) do
    Process.flag(:trap_exit, true)

    if :ets.whereis(@sessions) == :undefined,
      do: :ets.new(@sessions, [:named_table, :public, :set, read_concurrency: true])

    :ok = connections_table()

    # The connections of a proxy before this one end with it; they are gone before this
    # one answers anything, so a close sent to it holds for them too.
    :ok = kill_entries({:_, :_, :_})

    # The sessions that outlived the MC (or this proxy) keep the sandbox they started in.
    for {thread_id, key} <- HalC2.Subprocess.Durable.sandboxes(),
        do: put_session(thread_id, if(key == "off", do: :off, else: key))

    base = base_dir()
    state = %{base: base, listeners: %{}, holders: %{}}
    used = in_use()

    # Listen again where the MC before this one did, for the agents that outlived it;
    # a folder none of them uses goes, and so does a review's whose lease is not open
    # (none is, on boot: `HalC2.ReviewSandbox` stops the reviews it finds leases of).
    state =
      base
      |> Path.join("*")
      |> Path.wildcard()
      |> Enum.reduce(state, fn dir, state ->
        file = Path.join(dir, "hosts")

        thread_id =
          case File.read(Path.join(dir, "thread")) do
            {:ok, id} when id != "" -> String.trim(id)
            _ -> nil
          end

        with true <- MapSet.member?(used, Path.basename(dir)),
             true <-
               not File.exists?(Path.join(dir, "review")) or
                 HalC2.ReviewSandbox.binding(thread_id) != nil,
             {:ok, text} <- File.read(file),
             {:ok, state, _endpoint} <-
               open(state, String.split(text, "\n", trim: true), thread_id) do
          state
        else
          false ->
            _ = File.rm_rf(dir)
            state

          other ->
            Logger.warning("agent sandbox: no proxy again for #{file}: #{inspect(other)}")
            state
        end
      end)

    {:ok, state}
  end

  # The listener folders the durable programs on this machine go out through.
  # Only the fixed `egress` file of folders under the durable programs' root.
  # sobelow_skip ["Traversal.FileModule"]
  defp in_use do
    HalC2.Subprocess.Durable.root()
    |> Path.join("*/" <> @egress)
    |> Path.wildcard()
    |> Enum.flat_map(fn file ->
      case File.read(file) do
        {:ok, name} -> [String.trim(name)]
        _ -> []
      end
    end)
    |> MapSet.new()
  end

  @impl true
  def handle_call({:listen, hosts}, from, state),
    do: handle_call({:listen, hosts, nil}, from, state)

  def handle_call({:listen, hosts, thread_id}, {pid, _}, state) do
    case open(state, hosts, thread_id) do
      {:ok, state, endpoint} ->
        {:reply, {:ok, endpoint}, hold(state, pid, folder(hosts, thread_id))}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  # A review's listener is marked so a proxy starting again listens there only while
  # its lease is open (`init/1`). The marker goes in the proxy's own hashed folder.
  # sobelow_skip ["Traversal.FileModule"]
  def handle_call({:listen_review, hosts, thread_id}, from, state) do
    if HalC2.ReviewSandbox.binding(thread_id) do
      reply = handle_call({:listen, hosts, thread_id}, from, state)

      if match?({:reply, {:ok, _}, _}, reply),
        do: File.write(Path.join([state.base, folder(hosts, thread_id), "review"]), "")

      reply
    else
      ended = HalC2.ReviewSandbox.ended_text(HalC2.ReviewSandbox.ended(thread_id))
      {:reply, {:error, ended <> " Run the review again."}, state}
    end
  end

  def handle_call({:hold, key}, {pid, _}, state) do
    if Map.has_key?(state.listeners, key),
      do: {:reply, :ok, hold(state, pid, key)},
      else: {:reply, :ok, state}
  end

  def handle_call({:close_thread, thread_id}, _from, state) do
    keys =
      for {key, %{thread: ^thread_id}} <- state.listeners, do: key

    state = Enum.reduce(keys, state, &close_listener(&2, &1))
    {:reply, :ok, state}
  end

  @impl true
  def handle_cast(:sweep, state), do: {:noreply, sweep(state)}

  # An in-place upgrade from a release before the connections table neither runs
  # `HalC2.Application.start/2` again nor restarts this proxy, so the table is made here.
  # The application's master, which lives as long as the MC and ignores the transfer,
  # inherits it, so it still outlives a crash of this proxy.
  @impl true
  def code_change(_old, state, _extra) do
    if :ets.whereis(@workers) == :undefined do
      heir =
        case :application_controller.get_master(:hal_c2) do
          master when is_pid(master) -> {:heir, master, @workers}
          _ -> {:heir, :none}
        end

      :ets.new(@workers, [:named_table, :public, :bag, heir, read_concurrency: true])
    end

    {:ok, state}
  end

  # An acceptor that ended: its allowlist is listened on again, the others untouched.
  @impl true
  def handle_info({:EXIT, pid, reason}, state) do
    case Enum.find(state.listeners, fn {_, listener} -> listener.acceptor == pid end) do
      {key, listener} ->
        Logger.warning("agent sandbox: a proxy listener stopped (#{inspect(reason)}); again")
        state = %{state | listeners: Map.delete(state.listeners, key)}

        case open(state, listener.hosts, Map.get(listener, :thread)) do
          {:ok, state, _endpoint} ->
            {:noreply, state}

          {:error, why} ->
            Logger.warning("agent sandbox: no proxy again: #{why}")
            {:noreply, state}
        end

      nil ->
        {:noreply, state}
    end
  end

  # A process that used listeners ended: those nothing else uses close.
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state),
    do: {:noreply, sweep(%{state | holders: Map.delete(state.holders, pid)})}

  def handle_info(_message, state), do: {:noreply, state}

  # `pid` uses the listener `key`, until it ends.
  defp hold(state, pid, key) do
    holder =
      case state.holders do
        %{^pid => {ref, keys}} -> {ref, MapSet.put(keys, key)}
        _ -> {Process.monitor(pid), MapSet.new([key])}
      end

    put_in(state.holders[pid], holder)
  end

  # Closes the listeners no live process and no durable program uses, and removes their
  # folders. The durable programs' records are read only when some listener has no holder.
  # Only folders under `base_dir/0`.
  # sobelow_skip ["Traversal.FileModule"]
  defp sweep(state) do
    held = for {_pid, {_ref, keys}} <- state.holders, key <- keys, into: MapSet.new(), do: key
    idle = state.listeners |> Map.keys() |> Enum.reject(&MapSet.member?(held, &1))
    used = if idle == [], do: MapSet.new(), else: in_use()

    Enum.reduce(idle, state, fn key, state ->
      if MapSet.member?(used, key), do: state, else: close_listener(state, key)
    end)
  end

  # Only folders under `base_dir/0`.
  # sobelow_skip ["Traversal.FileModule"]
  defp close_listener(state, key) do
    case Map.pop(state.listeners, key) do
      {nil, _} ->
        state

      {%{acceptor: acceptor, socket: socket}, listeners} ->
        # The acceptor is gone before its workers are killed, so none it was handing a
        # connection to outlives the close, and every worker is gone before this returns.
        # A `:kill` cannot be trapped, so each `:DOWN` comes.
        Process.unlink(acceptor)
        kill_and_wait(acceptor)
        kill_workers(key)
        :gen_tcp.close(socket)
        _ = File.rm_rf(Path.join(state.base, key))

        holders =
          Map.new(state.holders, fn {pid, {ref, keys}} ->
            {pid, {ref, MapSet.delete(keys, key)}}
          end)

        %{state | listeners: listeners, holders: holders}
    end
  end

  # The folder is `base_dir/0` joined with a hash of the allowlist.
  # sobelow_skip ["Traversal.FileModule"]
  defp open(state, hosts, thread_id) do
    key = folder(hosts, thread_id)

    case state.listeners do
      # Its acceptor may have ended with its exit not yet seen here.
      %{^key => %{endpoint: endpoint, acceptor: acceptor}} ->
        if Process.alive?(acceptor),
          do: {:ok, state, endpoint},
          else: open(%{state | listeners: Map.delete(state.listeners, key)}, hosts, thread_id)

      _ ->
        dir = Path.join(state.base, key)

        with :ok <- mkdir(dir),
             :ok <- File.write(Path.join(dir, "hosts"), Enum.join(hosts, "\n") <> "\n"),
             :ok <- if(thread_id, do: File.write(Path.join(dir, "thread"), thread_id), else: :ok),
             {:ok, socket, endpoint} <- bind(dir) do
          # A thread's listener refuses on its behalf (`through/4`), and tracks
          # its tunnel workers under `key` so `close_listener/2` kills active tunnels.
          policy = %{hosts: hosts, thread: thread_id, key: key, proxy: self()}
          acceptor = HalC2.Pump.spawn_link(__MODULE__, {:accept, socket, policy})
          :ok = :gen_tcp.controlling_process(socket, acceptor)

          listener = %{
            endpoint: endpoint,
            socket: socket,
            acceptor: acceptor,
            hosts: hosts,
            thread: thread_id
          }

          {:ok, put_in(state.listeners[key], listener), endpoint}
        else
          {:error, reason} when is_binary(reason) ->
            {:error, reason}

          {:error, reason} ->
            {:error, "The agent sandbox's egress proxy could not listen: #{inspect(reason)}"}
        end
    end
  end

  # Linux: a Unix socket the sandbox binds in. Elsewhere: a loopback port, the one the
  # folder recorded when it is free, so an agent that outlived the MC reaches it again.
  defp bind(dir) do
    if Application.get_env(:hal_c2, :os_type, :os.type()) == {:unix, :linux},
      do: bind_socket(Path.join(dir, "s")),
      else: bind_port(Path.join(dir, "port"))
  end

  defp bind_socket(path) when byte_size(path) > @max_socket_path,
    do: {:error, "The agent sandbox's proxy socket path is too long: #{path}"}

  # `path` is the fixed socket name in a listener folder `open/2` named.
  # sobelow_skip ["Traversal.FileModule"]
  defp bind_socket(path) do
    _ = File.rm(path)

    with {:ok, socket} <- :gen_tcp.listen(0, [{:ifaddr, {:local, path}} | listen_opts()]) do
      File.chmod(path, 0o600)
      {:ok, socket, %{socket: path}}
    end
  end

  # `file` is the fixed port file in a listener folder `open/2` named.
  # sobelow_skip ["Traversal.FileModule"]
  defp bind_port(file) do
    previous =
      case File.read(file) do
        {:ok, text} -> String.to_integer(String.trim(text))
        _ -> 0
      end

    opts = [{:ip, {127, 0, 0, 1}} | listen_opts()]

    with {:ok, socket} <-
           (case :gen_tcp.listen(previous, opts) do
              {:ok, socket} -> {:ok, socket}
              {:error, _} -> :gen_tcp.listen(0, opts)
            end),
         {:ok, port} <- :inet.port(socket),
         :ok <- File.write(file, Integer.to_string(port)) do
      {:ok, socket, %{port: port}}
    end
  rescue
    ArgumentError -> bind_port_fresh(file)
  end

  # `file` is the fixed port file in a listener folder `open/2` named.
  # sobelow_skip ["Traversal.FileModule"]
  defp bind_port_fresh(file) do
    _ = File.rm(file)
    bind_port(file)
  end

  defp mkdir(dir) do
    HalC2.Paths.mkdir_private!(dir)
    :ok
  rescue
    error in File.Error -> {:error, Exception.message(error)}
  end

  defp listen_opts, do: [:binary, active: false, packet: :raw, backlog: 128, reuseaddr: true]

  # Every loop here runs on `HalC2.Pump`, which waits for it, so a hot code update
  # never finds a listener or a connection waiting in this module's code. A listener's
  # acceptor (`{:accept, ...}`) hands each connection to a process of its own, which
  # reads the CONNECT head (`{:head, ...}`), connects (`{:connect, ...}`) and relays
  # (`{:relay, ...}`) until either side closes. A connection's socket closes with its
  # process, whichever way that ends. What a listener lets through (`hosts` below) is its
  # allowlist, or `%{hosts: allowlist, thread: thread_id}` for a thread's own listener.
  @doc false
  def step({:accept, listener, hosts}, :start), do: accept(listener, hosts)

  def step({:accept, listener, hosts}, {:called, {:ok, client}}) do
    pid = HalC2.Pump.spawn(__MODULE__, {:serve, hosts})
    register_worker(hosts, pid)

    case :gen_tcp.controlling_process(client, pid) do
      :ok ->
        send(pid, {:client, client})

      _ ->
        unregister_worker(hosts, pid)
        Process.exit(pid, :kill)
        :gen_tcp.close(client)
    end

    accept(listener, hosts)
  end

  def step({:accept, _listener, _hosts}, {:called, {:error, :closed}}), do: {:done, :ok}

  # Out of file descriptors: the listener waits for some rather than end.
  def step({:accept, listener, hosts}, {:called, {:error, reason}})
      when reason in [:emfile, :enfile, :system_limit],
      do: {:receive, %{}, @accept_backoff, {:backoff, listener, hosts}}

  # Anything else ends the acceptor, and the proxy listens on its allowlist again.
  def step({:accept, _listener, _hosts}, {:called, {:error, reason}}),
    do: exit({:accept, reason})

  def step({:backoff, listener, hosts}, :timeout), do: accept(listener, hosts)

  def step({:serve, policy} = state, :start) do
    # A thread's connection ends with the proxy that tracks it: one the proxy no longer
    # knows of could not be closed with its thread's listener.
    if is_map(policy) and Map.has_key?(policy, :key) do
      Process.put(:proxy_listener_key, policy.key)
      Process.monitor(Map.get(policy, :proxy, __MODULE__))
    end

    {:receive, %{client: true}, 5_000, state}
  end

  def step({:serve, hosts}, {:message, {:client, client}}), do: head(client, hosts, "")

  def step({:serve, _hosts}, :timeout) do
    unregister_self()
    {:done, :ok}
  end

  def step({:head, client, hosts, acc}, {:called, {:ok, data}}),
    do: head(client, hosts, acc <> data)

  def step({:head, client, _hosts, _acc}, {:called, _error}), do: close([client])

  # A refusal told to its thread (`HalC2.AgentSandbox.Refusals.record/3`), then to the
  # agent: the thread shows it before the agent can act on the 403, and the notices of
  # an agent's refusals keep the order it asked in.
  def step({:refused, client, message}, {:called, _result}) do
    refuse(client, "403 Forbidden", message)
    close([client])
  end

  # A connection a release upgrade found already refused and closed.
  def step(:refused, {:called, _result}), do: {:done, :ok}

  def step({:connect, client, _host, _port, rest}, {:called, {:ok, upstream}}) do
    :ok = :gen_tcp.send(client, "HTTP/1.1 200 Connection Established\r\n\r\n")
    if rest != "", do: :gen_tcp.send(upstream, rest)
    :ok = :inet.setopts(client, active: :once)
    :ok = :inet.setopts(upstream, active: :once)
    relay(client, upstream)
  end

  def step({:connect, client, host, port, _rest}, {:called, {:error, reason}}) do
    refuse(client, "502 Bad Gateway", "#{host}:#{port} could not be reached: #{inspect(reason)}")
    close([client])
  end

  def step({:relay, client, upstream}, {:message, {:tcp, from, data}}) do
    to = if from == client, do: upstream, else: client

    case :gen_tcp.send(to, data) do
      :ok ->
        :inet.setopts(from, active: :once)
        relay(client, upstream)

      _ ->
        close([client, upstream])
    end
  end

  def step({:relay, client, upstream}, {:message, _closed_or_error}),
    do: close([client, upstream])

  # Takes the next connection, once the listener has room for it.
  defp accept(listener, hosts) do
    if full?(hosts),
      do: {:receive, %{}, @accept_backoff, {:backoff, listener, hosts}},
      else: {:call, {:gen_tcp, :accept, [listener]}, {:accept, listener, hosts}}
  end

  # A connection that crashed left its entry behind: it is dropped here, not counted.
  defp full?(%{key: key}) do
    most = Application.get_env(:hal_c2, :agent_sandbox_connections, @connections)

    case if(:ets.whereis(@workers) != :undefined, do: :ets.lookup(@workers, key), else: []) do
      entries when length(entries) < most ->
        false

      entries ->
        {live, ended} = Enum.split_with(entries, fn {_, pid, _} -> Process.alive?(pid) end)
        Enum.each(ended, &:ets.delete_object(@workers, &1))
        length(live) >= most
    end
  end

  defp full?(_policy), do: false

  # A `:DOWN` is the proxy's (`{:serve, ...}`): the relay closes.
  defp relay(client, upstream),
    do:
      {:receive, %{tcp: true, tcp_closed: true, tcp_error: true, DOWN: true}, :infinity,
       {:relay, client, upstream}}

  # The head read so far is `acc`: once whole, the connection is let through or refused.
  defp head(client, hosts, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, rest] ->
        through(client, hosts, head, rest)

      [_] when byte_size(acc) >= @head_limit ->
        close([client])

      [_] ->
        {:call, {:gen_tcp, :recv, [client, 0, @head_timeout]}, {:head, client, hosts, acc}}
    end
  end

  defp through(client, policy, head, rest) do
    {hosts, thread_id} =
      case policy do
        %{hosts: hosts, thread: thread_id} -> {hosts, thread_id}
        hosts -> {hosts, nil}
      end

    proxy_up =
      case policy do
        %{proxy: proxy} -> Process.alive?(proxy)
        _ -> true
      end

    case target(head) do
      # Registered before it got its client, so a connection whose proxy is still up
      # here is one a close after the proxy's end finds (`close_thread/1`).
      {:ok, _host, _port} when not proxy_up ->
        close([client])

      {:ok, host, port} ->
        if allowed?(hosts, host, port) do
          {:call,
           {:gen_tcp, :connect,
            [String.to_charlist(host), port, [:binary, active: false], @connect_timeout]},
           {:connect, client, host, port, rest}}
        else
          message =
            "HAL-C2's agent sandbox does not allow #{host}:#{port}. Add it to the project's allowed hosts in Settings."

          # Only a refusal by the allowlist is the thread's to see; one that could not be
          # reached is the agent's own error.
          if thread_id do
            {:call, {HalC2.AgentSandbox.Refusals, :record, [thread_id, host, port]},
             {:refused, client, message}}
          else
            refuse(client, "403 Forbidden", message)
            close([client])
          end
        end

      {:error, :not_connect} ->
        refuse(
          client,
          "405 Method Not Allowed",
          "HAL-C2's agent sandbox proxies HTTPS (CONNECT) only."
        )

        close([client])
    end
  end

  defp close(sockets) do
    Enum.each(sockets, &:gen_tcp.close/1)
    unregister_self()
    {:done, :ok}
  end

  defp register_worker(%{key: key} = policy, pid) when is_binary(key) and is_pid(pid) do
    if :ets.whereis(@workers) != :undefined,
      do: :ets.insert(@workers, {key, pid, Map.get(policy, :thread)})

    :ok
  end

  defp register_worker(_policy, _pid), do: :ok

  defp unregister_worker(%{key: key}, pid) when is_binary(key) and is_pid(pid) do
    if :ets.whereis(@workers) != :undefined,
      do: :ets.match_delete(@workers, {key, pid, :_})

    :ok
  end

  defp unregister_worker(_policy, _pid), do: :ok

  defp unregister_self do
    case Process.get(:proxy_listener_key) do
      key when is_binary(key) ->
        if :ets.whereis(@workers) != :undefined,
          do: :ets.match_delete(@workers, {key, self(), :_})

      _ ->
        :ok
    end
  end

  # Each entry goes once its process is gone, so a close cut short leaves the rest found.
  defp kill_workers(key), do: kill_entries({key, :_, :_})
  defp kill_thread_workers(thread_id), do: kill_entries({:_, :_, thread_id})

  defp kill_entries(pattern) do
    if :ets.whereis(@workers) != :undefined do
      for {_key, pid, _thread} = entry <- :ets.match_object(@workers, pattern) do
        kill_and_wait(pid)
        :ets.delete_object(@workers, entry)
      end
    end

    :ok
  end

  # `:kill` cannot be trapped, so the DOWN comes at once. The bound only satisfies HC001;
  # a connection not seen gone by then is an error, never a close that returns.
  defp kill_and_wait(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      5_000 -> exit({:connection_still_open, pid})
    end
  end

  @doc false
  def target(head) do
    case Regex.run(~r/\ACONNECT (\[[^\]]+\]|[^\s:]+):(\d{1,5}) HTTP\/1\.[01]\r?(\n|\z)/, head) do
      [_, host, port | _] ->
        {:ok, String.trim(host, "[") |> String.trim("]"), String.to_integer(port)}

      nil ->
        {:error, :not_connect}
    end
  end

  defp refuse(client, status, message) do
    :gen_tcp.send(
      client,
      "HTTP/1.1 #{status}\r\nContent-Type: text/plain\r\nContent-Length: #{byte_size(message) + 1}\r\nConnection: close\r\n\r\n#{message}\n"
    )
  end

  defp hash(text, size),
    do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower) |> binary_part(0, size)
end
