defmodule HalC2.AgentSandboxProxyPropTest do
  @moduledoc """
  The agent sandbox's egress proxy (`HalC2.AgentSandbox.Proxy`) as a state machine:
  allowlists are listened on, connections come in through their listeners and ask to
  reach hosts, the thread sessions' sandboxes are recorded, and the proxy restarts (as
  it does when the MC does, with the agents that outlived it still connected to its
  sockets).

  After every step:

  - one allowlist has one listener: listening again on it, before or after a restart,
    gives the same endpoint, so a durable agent finds its way out where it left it;
  - every allowlist listened on since the case began is listened on still, a restart
    included;
  - a connection is let through to a host only when its listener's allowlist names it
    (`"*.b.test"` covers `x.b.test`, not `b.test`), and is refused with a 403
    otherwise; a host let through that cannot be reached is a 502;
  - a thread's session sandbox is the last one recorded, and none after a restart.

  Linux only: the listeners are Unix sockets there.
  """
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.AgentSandbox.Proxy

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @patterns [:a, :wild, :local]
  @targets [:a, :sub, :bare, :local]
  @threads ["t1", "t2"]

  property "the egress proxy lets through only what each listener's allowlist names",
    numtests: HalC2.Prop.numtests(20) do
    trap_exit do
      forall cmds <- commands(__MODULE__) do
        {history, state, result} =
          try do
            begin_case()
            run_commands(__MODULE__, cmds)
          after
            end_case()
          end

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
      end
    end
  end

  # -- The model -----------------------------------------------------------------
  #
  # `listeners`: allowlist (a sorted list of patterns) => the endpoint it was first
  # given; `sessions`: thread => the key last recorded.

  def initial_state, do: %{listeners: %{}, sessions: %{}}

  def command(state) do
    known = Map.keys(state.listeners)

    frequency(
      [
        {4, {:call, __MODULE__, :listen, [allowlist()]}},
        {2, {:call, __MODULE__, :put_session, [oneof(@threads), oneof(["k1", "k2", :off])]}},
        {2, {:call, __MODULE__, :session, [oneof(@threads)]}},
        {1, {:call, __MODULE__, :restart, []}}
      ] ++
        if(known == [],
          do: [],
          else: [{4, {:call, __MODULE__, :connect, [oneof(known), oneof(@targets)]}}]
        )
    )
  end

  defp allowlist do
    let patterns <- list(oneof(@patterns)) do
      patterns |> Enum.uniq() |> Enum.sort()
    end
  end

  def precondition(state, {:call, _, :connect, [allowlist, _]}),
    do: Map.has_key?(state.listeners, allowlist)

  def precondition(_state, _call), do: true

  def next_state(state, result, {:call, _, :listen, [allowlist]}) do
    if Map.has_key?(state.listeners, allowlist),
      do: state,
      else: put_in(state.listeners[allowlist], result)
  end

  def next_state(state, _result, {:call, _, :put_session, [thread, key]}),
    do: put_in(state.sessions[thread], key)

  def next_state(state, _result, {:call, _, :restart, []}), do: %{state | sessions: %{}}
  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, _, :listen, [allowlist]}, result) do
    case state.listeners do
      %{^allowlist => endpoint} -> result == endpoint
      _ -> match?({:ok, %{socket: _}}, result)
    end
  end

  def postcondition(state, {:call, _, :connect, [allowlist, target]}, status) do
    allowed? = allowed?(allowlist, target)

    cond do
      not allowed? -> status == 403
      target == :local -> status == {200, "hello from the test host\n"}
      true -> status == 502
    end and listening?(state)
  end

  def postcondition(state, {:call, _, :session, [thread]}, key),
    do: key == Map.get(state.sessions, thread)

  def postcondition(state, {:call, _, :restart, []}, :ok), do: listening?(state)
  def postcondition(_state, _call, result), do: result == :ok

  # What each pattern covers, written out for the pool: no matching rules here.
  defp allowed?(allowlist, :a), do: :a in allowlist
  defp allowed?(allowlist, :sub), do: :wild in allowlist
  defp allowed?(_allowlist, :bare), do: false
  defp allowed?(allowlist, :local), do: :local in allowlist

  # Every listener the model knows still has its socket.
  defp listening?(state) do
    Enum.all?(state.listeners, fn {_, {:ok, %{socket: path}}} -> File.exists?(path) end)
  end

  # -- The commands -----------------------------------------------------------------

  def listen(allowlist), do: Proxy.listen(Enum.map(allowlist, &pattern/1))

  def put_session(thread, key), do: Proxy.put_session(thread, key)
  def session(thread), do: Proxy.session(thread)
  def restart, do: HalC2.Prop.restart_service(Proxy)

  # Asks the listener of `allowlist` for `target`: the status it answers, and with a
  # 200 what the host then says.
  def connect(allowlist, target) do
    {:ok, %{socket: path}} = Proxy.listen(Enum.map(allowlist, &pattern/1))

    {:ok, socket} =
      :gen_tcp.connect({:local, path}, 0, [:binary, active: false, packet: :raw], 5_000)

    try do
      :ok = :gen_tcp.send(socket, "CONNECT #{host(target)} HTTP/1.1\r\nHost: x\r\n\r\n")
      {:ok, reply} = read_head(socket, "")
      [status_line | _] = String.split(reply.head, "\r\n")
      [_, code | _] = String.split(status_line, " ")

      case String.to_integer(code) do
        200 -> {200, read_all(socket, reply.rest)}
        code -> code
      end
    after
      :gen_tcp.close(socket)
    end
  end

  defp read_head(socket, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, rest] ->
        {:ok, %{head: head, rest: rest}}

      [_] ->
        {:ok, data} = :gen_tcp.recv(socket, 0, 10_000)
        read_head(socket, acc <> data)
    end
  end

  defp read_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 10_000) do
      {:ok, data} -> read_all(socket, acc <> data)
      {:error, :closed} -> acc
    end
  end

  defp pattern(:a), do: "a.test"
  defp pattern(:wild), do: "*.b.test"
  defp pattern(:local), do: "127.0.0.1:#{Process.get({__MODULE__, :port})}"

  # `.test` never resolves (RFC 6761), so a host let through there is a 502. The names
  # are fully qualified (the trailing dot, which the allowlist ignores) or a resolver's
  # search domain could make them something that does.
  defp host(:a), do: "a.test.:443"
  defp host(:sub), do: "x.b.test.:443"
  defp host(:bare), do: "b.test.:443"
  defp host(:local), do: "127.0.0.1:#{Process.get({__MODULE__, :port})}"

  # -- One case ---------------------------------------------------------------------

  defp begin_case do
    HalC2.Prop.scratch_home("agent-sandbox-proxy")
    # A socket path must fit in 108 bytes, so the listeners go under the temp folder.
    dir = Path.join(System.tmp_dir!(), "p#{rem(System.unique_integer([:positive]), 100_000)}")
    File.rm_rf!(dir)
    Process.put({__MODULE__, :dir}, dir)
    HalC2.Prop.put_env(:agent_sandbox_socket_dir, dir)

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    {:ok, port} = :inet.port(listener)
    Process.put({__MODULE__, :port}, port)

    Process.put(
      {__MODULE__, :host},
      spawn(fn -> greet(listener) end) |> tap(&:gen_tcp.controlling_process(listener, &1))
    )

    HalC2.Prop.start_services([Proxy])
  end

  defp end_case do
    HalC2.Prop.stop_services()
    if pid = Process.delete({__MODULE__, :host}), do: Process.exit(pid, :kill)
    if dir = Process.delete({__MODULE__, :dir}), do: File.rm_rf!(dir)
  end

  defp greet(listener) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        :gen_tcp.send(socket, "hello from the test host\n")
        :gen_tcp.close(socket)
        greet(listener)

      _ ->
        :ok
    end
  end
end
