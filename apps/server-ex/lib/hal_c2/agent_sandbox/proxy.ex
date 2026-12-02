defmodule HalC2.AgentSandbox.Proxy do
  @moduledoc """
  The egress proxy of the agent sandbox: an HTTP `CONNECT` proxy that lets a sandboxed
  agent reach the hosts on its allowlist and nothing else. Each allowlist gets its own
  listener, so what a connection may reach is fixed by where it came in, not by
  anything the agent says.

  On Linux a listener is a Unix socket `s` in a folder of its own, which the sandbox
  binds in (`HalC2.AgentSandbox.Bubblewrap`); on macOS a loopback TCP port. The folder
  keeps the allowlist (`hosts`), and a new MC listens again on every folder it finds,
  so an agent that outlived the MC (`HalC2.Subprocess.Durable`) keeps its way out.

  It also keeps which sandbox each thread's provider session was started in
  (`session/1`), which `HalC2.Orchestration` compares to restart a session whose
  sandbox changed.
  """

  use GenServer

  require Logger

  @type endpoint :: %{socket: String.t()} | %{port: pos_integer}

  @sessions :hal_c2_agent_sandbox_sessions
  @head_limit 8_192
  @head_timeout 10_000
  @connect_timeout 10_000
  # sockaddr_un holds 108 bytes.
  @max_socket_path 100

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  The listener for `hosts` (patterns `host`, `*.domain`, each with an optional `:port`;
  443 when none), opened if it is not yet.
  """
  @spec listen([String.t()]) :: {:ok, endpoint} | {:error, String.t()}
  def listen(hosts) do
    GenServer.call(__MODULE__, {:listen, hosts |> Enum.uniq() |> Enum.sort()})
  catch
    :exit, reason ->
      {:error, "The agent sandbox's egress proxy is not running (#{inspect(reason)})."}
  end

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
  def init(_opts) do
    if :ets.whereis(@sessions) == :undefined,
      do: :ets.new(@sessions, [:named_table, :public, :set, read_concurrency: true])

    base = base_dir()
    state = %{base: base, listeners: %{}}

    # Listen again where the MC before this one did, for the agents that outlived it.
    state =
      base
      |> Path.join("*/hosts")
      |> Path.wildcard()
      |> Enum.reduce(state, fn file, state ->
        with {:ok, text} <- File.read(file),
             {:ok, state, _endpoint} <- open(state, String.split(text, "\n", trim: true)) do
          state
        else
          other ->
            Logger.warning("agent sandbox: no proxy again for #{file}: #{inspect(other)}")
            state
        end
      end)

    {:ok, state}
  end

  @impl true
  def handle_call({:listen, hosts}, _from, state) do
    case open(state, hosts) do
      {:ok, state, endpoint} -> {:reply, {:ok, endpoint}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp open(state, hosts) do
    key = hash(Enum.join(hosts, "\n"), 12)

    case state.listeners do
      %{^key => %{endpoint: endpoint}} ->
        {:ok, state, endpoint}

      _ ->
        dir = Path.join(state.base, key)

        with :ok <- mkdir(dir),
             :ok <- File.write(Path.join(dir, "hosts"), Enum.join(hosts, "\n") <> "\n"),
             {:ok, socket, endpoint} <- bind(dir) do
          acceptor = spawn_link(fn -> accept(socket, hosts) end)
          :ok = :gen_tcp.controlling_process(socket, acceptor)
          listener = %{endpoint: endpoint, socket: socket, acceptor: acceptor}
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

  defp bind_socket(path) do
    _ = File.rm(path)

    with {:ok, socket} <- :gen_tcp.listen(0, [{:ifaddr, {:local, path}} | listen_opts()]) do
      File.chmod(path, 0o600)
      {:ok, socket, %{socket: path}}
    end
  end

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

  defp accept(listener, hosts) do
    case :gen_tcp.accept(listener) do
      {:ok, client} ->
        pid = spawn(fn -> serve(hosts) end)

        case :gen_tcp.controlling_process(client, pid) do
          :ok -> send(pid, {:client, client})
          _ -> :gen_tcp.close(client)
        end

        accept(listener, hosts)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        exit({:accept, reason})
    end
  end

  defp serve(hosts) do
    receive do
      {:client, client} ->
        try do
          serve(client, hosts)
        after
          :gen_tcp.close(client)
        end
    after
      5_000 -> :ok
    end
  end

  defp serve(client, hosts) do
    with {:ok, head, rest} <- read_head(client, ""),
         {:ok, host, port} <- target(head) do
      if allowed?(hosts, host, port) do
        tunnel(client, host, port, rest)
      else
        refuse(
          client,
          "403 Forbidden",
          "HAL-C2's agent sandbox does not allow #{host}:#{port}. Add it to the project's allowed hosts in Settings."
        )
      end
    else
      {:error, :not_connect} ->
        refuse(
          client,
          "405 Method Not Allowed",
          "HAL-C2's agent sandbox proxies HTTPS (CONNECT) only."
        )

      {:error, _} ->
        :ok
    end
  end

  defp read_head(client, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, rest] ->
        {:ok, head, rest}

      [_] when byte_size(acc) >= @head_limit ->
        {:error, :too_long}

      [_] ->
        case :gen_tcp.recv(client, 0, @head_timeout) do
          {:ok, data} -> read_head(client, acc <> data)
          error -> error
        end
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

  defp tunnel(client, host, port, rest) do
    case :gen_tcp.connect(
           String.to_charlist(host),
           port,
           [:binary, active: false],
           @connect_timeout
         ) do
      {:ok, upstream} ->
        :ok = :gen_tcp.send(client, "HTTP/1.1 200 Connection Established\r\n\r\n")
        if rest != "", do: :gen_tcp.send(upstream, rest)
        :ok = :inet.setopts(client, active: :once)
        :ok = :inet.setopts(upstream, active: :once)
        relay(client, upstream)

      {:error, reason} ->
        refuse(
          client,
          "502 Bad Gateway",
          "#{host}:#{port} could not be reached: #{inspect(reason)}"
        )
    end
  end

  defp relay(client, upstream) do
    receive do
      {:tcp, ^client, data} ->
        forward(upstream, client, data, client, upstream)

      {:tcp, ^upstream, data} ->
        forward(client, upstream, data, client, upstream)

      {:tcp_closed, _} ->
        :gen_tcp.close(upstream)

      {:tcp_error, _, _} ->
        :gen_tcp.close(upstream)
    end
  end

  defp forward(to, from, data, client, upstream) do
    case :gen_tcp.send(to, data) do
      :ok ->
        :inet.setopts(from, active: :once)
        relay(client, upstream)

      _ ->
        :gen_tcp.close(upstream)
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
