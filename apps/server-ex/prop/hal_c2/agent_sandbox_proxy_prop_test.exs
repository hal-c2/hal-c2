defmodule HalC2.AgentSandboxProxyPropTest do
  @moduledoc """
  The agent sandbox's egress proxy (`HalC2.AgentSandbox.Proxy`) as a state machine:
  allowlists are listened on, shared or for one thread (whose listener records the
  hosts it refuses in that thread, #1997), by a turn starting (a process that asks and
  ends) or by a runtime (one that asks and lives until it stops). Connections come in
  through the open listeners and ask to reach hosts, the thread sessions' sandboxes are
  recorded, and the MC restarts (the proxy and the runtimes end, the agents that
  outlived it still connected to its sockets). Durable agents start under a runtime,
  are taken over by a runtime after a restart, and end; a listener's acceptor fails.
  Threads run turns that want a sandbox (`Proxy.reseat/3`), each on a real durable
  program that records the sandbox it started in, and those programs end.

  After every step:

  - the open listeners are exactly those a live runtime or a live durable agent uses:
    one whose last user ended is closed and its folder gone, so a thread whose runtime
    stopped, or whose allowlist changed, keeps none behind;
  - one allowlist has one listener per thread, and one shared: listening again on it,
    before or after a restart or a close, gives the same endpoint, so a durable agent
    finds its way out where it left it, and no two of them share an endpoint;
  - an acceptor failing leaves the proxy, its sessions and the other listeners as
    they were, and its own listener lets connections through again;
  - a connection held open through a thread's listener relays until that listener
    closes or the proxy restarts, and is closed by then: by the time a close returns, or
    once the proxy that tracked it is gone. A close of its thread that the proxy never
    answers, because it went down first, still returns only once it is gone. An
    acceptor failing leaves it open;
  - a connection is let through to a host only when its listener's allowlist names it
    on that port (`"*.b.test"` covers `x.b.test`, not `b.test`; `"a.test"` covers port
    443, not SSH's 22, which `"a.test:22"` names), and is refused with a 403
    otherwise; a host let through that cannot be reached is a 502;
  - however many connections come in at once, a listener has at most its share of them
    (`@connections` here), and lets others through again once they end;
  - an SSH connection (git's, through `ssh -o ProxyCommand`) let through is relayed both
    ways, the client's greeting sent along with its CONNECT included (#1995);
  - a thread's session sandbox is the last one recorded; after a restart, the one its
    running program started in, and none for a thread with no program. A refusal on a
    thread's listener, told to the thread before its 403, leaves it as it was;
  - a turn restarts a running session only when the sandbox it wants is not the one
    the session started in, before a restart or after it (hal-c2/hal-c2#1999).

  Linux only: the listeners are Unix sockets there.
  """
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.AgentSandbox.Proxy
  alias HalC2.Subprocess.Durable

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @patterns [:a, :wild, :local, :ssh, :ssh_local, :echo]
  @targets [:a, :sub, :bare, :local, :ssh, :ssh_local]
  @threads ["t1", "t2"]
  # One more than the connections ever held open.
  @connections 4
  @forge_greeting "SSH-2.0-HalC2TestForge\r\n"
  @client_greeting "SSH-2.0-OpenSSH_test\r\n"

  property "the egress proxy lets through only what each listener's allowlist names",
    numtests: HalC2.Prop.numtests(20) do
    trap_exit do
      forall cmds <- commands(__MODULE__) do
        HalC2.Prop.explain(
          fn ->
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
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # -- The model -----------------------------------------------------------------
  #
  # A listener's key is {allowlist (a sorted list of patterns), thread or nil}.
  # `endpoints`: key => the endpoint it was first given; `runtimes`: a runtime's pid =>
  # the keys it listened on; `durables`: a durable agent's folder => the key it goes out
  # through; `sessions`: thread => the key last recorded; `programs`: thread => the
  # sandbox key its running session's program started in; `tunnels`: a held connection's
  # id => the key of the thread listener it came through, while it should be open.

  def initial_state,
    do: %{
      endpoints: %{},
      runtimes: %{},
      durables: %{},
      sessions: %{},
      programs: %{},
      tunnels: %{}
    }

  def command(state) do
    open = open(state) |> MapSet.to_list()
    runtimes = Map.keys(state.runtimes)

    frequency(
      [
        {3, {:call, __MODULE__, :listen, [key()]}},
        {3, {:call, __MODULE__, :start_runtime, [key()]}},
        {2, {:call, __MODULE__, :put_session, [oneof(@threads), oneof(["k1", "k2", :off])]}},
        {3, {:call, __MODULE__, :turn, [oneof(@threads), oneof(["k1", "k2", :off])]}},
        {1, {:call, __MODULE__, :session, [oneof(@threads)]}},
        {1, {:call, __MODULE__, :restart, [runtimes]}}
      ] ++
        if(open == [],
          do: [],
          else: [
            {4, {:call, __MODULE__, :connect, [oneof(open), oneof(@targets)]}},
            {1, {:call, __MODULE__, :flood, [oneof(open)]}},
            {1, {:call, __MODULE__, :fail_acceptor, [oneof(open)]}}
          ]
        ) ++
        if(runtimes == [],
          do: [],
          else: [
            {2, {:call, __MODULE__, :stop_runtime, [oneof(runtimes)]}},
            {2, {:call, __MODULE__, :listen_more, [oneof(runtimes), key()]}},
            {1,
             oneof(
               for {pid, keys} <- state.runtimes,
                   do: {:call, __MODULE__, :launch_durable, [pid, List.last(keys)]}
             )}
          ]
        ) ++
        if(state.durables == %{},
          do: [],
          else: [
            {1, {:call, __MODULE__, :end_durable, [oneof(Map.keys(state.durables))]}},
            {1, {:call, __MODULE__, :adopt, [oneof(Map.keys(state.durables))]}}
          ]
        ) ++
        if(state.programs == %{},
          do: [],
          else: [{1, {:call, __MODULE__, :end_program, [oneof(Map.keys(state.programs))]}}]
        ) ++
        case Enum.filter(open, &holdable?/1) do
          held when held != [] and map_size(state.tunnels) < 3 ->
            [{2, {:call, __MODULE__, :hold, [oneof(held)]}}]

          _ ->
            []
        end ++
        case for({_id, {_allowlist, thread}} <- state.tunnels, uniq: true, do: thread) do
          [] -> []
          threads -> [{1, {:call, __MODULE__, :close_crashing, [runtimes, oneof(threads)]}}]
        end
    )
  end

  # A connection is held open through a thread's listener that lets the echo host through.
  defp holdable?({allowlist, thread}), do: thread != nil and :echo in allowlist

  defp key, do: {allowlist(), oneof([nil | @threads])}

  defp allowlist do
    let patterns <- list(oneof(@patterns)) do
      patterns |> Enum.uniq() |> Enum.sort()
    end
  end

  def precondition(state, {:call, _, call, [key | _]})
      when call in [:connect, :flood, :fail_acceptor],
      do: MapSet.member?(open(state), key)

  def precondition(state, {:call, _, :hold, [key]}),
    do: holdable?(key) and MapSet.member?(open(state), key)

  def precondition(state, {:call, _, :launch_durable, [pid, key]}),
    do: Map.has_key?(state.runtimes, pid) and List.last(state.runtimes[pid]) == key

  def precondition(state, {:call, _, call, [pid | _]}) when call in [:stop_runtime, :listen_more],
    do: Map.has_key?(state.runtimes, pid)

  def precondition(state, {:call, _, call, [dir]}) when call in [:end_durable, :adopt],
    do: Map.has_key?(state.durables, dir)

  def precondition(state, {:call, _, :restart, [runtimes]}),
    do: Enum.sort(runtimes) == Enum.sort(Map.keys(state.runtimes))

  def precondition(state, {:call, _, :close_crashing, [runtimes, thread]}),
    do:
      Enum.sort(runtimes) == Enum.sort(Map.keys(state.runtimes)) and
        Enum.any?(state.tunnels, &match?({_id, {_allowlist, ^thread}}, &1))

  def precondition(state, {:call, _, :end_program, [thread]}),
    do: Map.has_key?(state.programs, thread)

  # Only a turn records the sandbox of a thread whose session is running.
  def precondition(state, {:call, _, :put_session, [thread, _key]}),
    do: not Map.has_key?(state.programs, thread)

  def precondition(_state, _call), do: true

  # A held connection stays open while its listener does, until the proxy restarts.
  def next_state(state, result, call) do
    state = next_model(state, result, call)

    tunnels =
      case call do
        {:call, _, call, _} when call in [:restart, :close_crashing] -> %{}
        {:call, _, :hold, [key]} -> Map.put(state.tunnels, result, key)
        _ -> state.tunnels
      end

    open = open(state)
    %{state | tunnels: Map.filter(tunnels, fn {_id, key} -> MapSet.member?(open, key) end)}
  end

  defp next_model(state, result, {:call, _, :listen, [key]}), do: seen(state, key, result)

  defp next_model(state, result, {:call, _, :start_runtime, [key]}) do
    state = seen(state, key, field(result, :endpoint))
    put_in(state.runtimes[field(result, :pid)], [key])
  end

  defp next_model(state, result, {:call, _, :listen_more, [pid, key]}) do
    state = seen(state, key, result)
    update_in(state.runtimes[pid], &[key | &1])
  end

  defp next_model(state, _result, {:call, _, :stop_runtime, [pid]}),
    do: %{state | runtimes: Map.delete(state.runtimes, pid)}

  defp next_model(state, dir, {:call, _, :launch_durable, [_pid, key]}),
    do: put_in(state.durables[dir], key)

  defp next_model(state, result, {:call, _, :adopt, [dir]}),
    do: put_in(state.runtimes[result], [state.durables[dir]])

  defp next_model(state, _result, {:call, _, :end_durable, [dir]}),
    do: %{state | durables: Map.delete(state.durables, dir)}

  defp next_model(state, _result, {:call, _, call, _}) when call in [:restart, :close_crashing],
    do: %{state | sessions: state.programs, runtimes: %{}}

  defp next_model(state, _result, {:call, _, :turn, [thread, wanted]}),
    do:
      %{state | programs: Map.put(state.programs, thread, wanted)}
      |> put_in([:sessions, thread], wanted)

  defp next_model(state, _result, {:call, _, :end_program, [thread]}),
    do: %{state | programs: Map.delete(state.programs, thread)}

  defp next_model(state, _result, {:call, _, :put_session, [thread, key]}),
    do: put_in(state.sessions[thread], key)

  defp next_model(state, _result, _call), do: state

  # A field of what `start_runtime/1` answered: symbolic while the commands are made.
  defp field(%{} = result, name), do: Map.fetch!(result, name)
  defp field(result, name), do: {:call, __MODULE__, name, [result]}

  defp seen(state, key, endpoint) do
    if Map.has_key?(state.endpoints, key),
      do: state,
      else: put_in(state.endpoints[key], endpoint)
  end

  # The keys a live runtime or a live durable agent uses.
  defp open(state) do
    runtimes = for {_pid, keys} <- state.runtimes, key <- keys, do: key
    MapSet.new(runtimes ++ Map.values(state.durables))
  end

  def postcondition(state, call, result) do
    next = next_state(state, result, call)
    step?(state, call, result) and exactly_open?(next) and tunnels_as_modeled?(state, next)
  end

  # Each connection held before the step, and the one it held, relays while the model
  # keeps it, and is closed otherwise.
  defp tunnels_as_modeled?(state, next) do
    Enum.all?(Enum.uniq(Map.keys(state.tunnels) ++ Map.keys(next.tunnels)), fn id ->
      socket = Map.fetch!(tunnels(), id)
      if Map.has_key?(next.tunnels, id), do: echoes?(socket), else: closed?(socket)
    end)
  end

  defp step?(state, {:call, _, :listen, [key]}, result), do: given?(state, key, result)

  defp step?(state, {:call, _, :listen_more, [_pid, key]}, result),
    do: given?(state, key, result)

  defp step?(state, {:call, _, :start_runtime, [key]}, %{endpoint: result}),
    do: given?(state, key, result)

  defp step?(_state, {:call, _, :connect, [{allowlist, _thread}, target]}, status) do
    cond do
      not allowed?(allowlist, target) -> status == 403
      target == :local -> status == {200, "hello from the test host\n"}
      target == :ssh_local -> status == {200, @forge_greeting <> "heard " <> @client_greeting}
      true -> status == 502
    end
  end

  defp step?(state, {:call, _, :session, [thread]}, key),
    do: key == Map.get(state.sessions, thread)

  defp step?(_state, {:call, _, :fail_acceptor, _}, proxy_survived?),
    do: proxy_survived? == true

  defp step?(_state, {:call, _, :flood, _}, result), do: result == {:waited, 403}

  defp step?(_state, {:call, _, :hold, _}, id), do: is_integer(id)
  defp step?(_state, {:call, _, :close_crashing, _}, gone?), do: gone? == true
  defp step?(_state, {:call, _, :launch_durable, _}, dir), do: File.dir?(dir)
  defp step?(_state, {:call, _, :adopt, _}, pid), do: is_pid(pid)

  # A turn on a thread with no running session starts one: nothing to restart.
  defp step?(state, {:call, _, :turn, [thread, wanted]}, restarted?) do
    case state.programs do
      %{^thread => started} -> restarted? == (started != wanted)
      _ -> is_boolean(restarted?)
    end
  end

  defp step?(_state, _call, result), do: result == :ok

  # The same endpoint as the key had before, or a fresh one no other key has.
  defp given?(state, key, result) do
    case state.endpoints do
      %{^key => endpoint} -> result == endpoint
      _ -> match?({:ok, %{socket: _}}, result) and result not in Map.values(state.endpoints)
    end
  end

  # The proxy has exactly the listeners the model says are open, each with its socket,
  # and the folders of the others are gone.
  defp exactly_open?(state) do
    open = open(state)
    listeners = :sys.get_state(Proxy).listeners

    map_size(listeners) == MapSet.size(open) and
      Enum.all?(state.endpoints, fn {key, {:ok, %{socket: path}}} ->
        if MapSet.member?(open, key),
          do: File.exists?(path),
          else: not File.exists?(Path.dirname(path))
      end)
  end

  # What each pattern covers, written out for the pool: no matching rules here.
  defp allowed?(allowlist, :a), do: :a in allowlist
  defp allowed?(allowlist, :sub), do: :wild in allowlist
  defp allowed?(_allowlist, :bare), do: false
  defp allowed?(allowlist, :local), do: :local in allowlist
  defp allowed?(allowlist, :ssh), do: :ssh in allowlist
  defp allowed?(allowlist, :ssh_local), do: :ssh_local in allowlist
  defp allowed?(allowlist, :echo), do: :echo in allowlist

  # -- The commands -----------------------------------------------------------------

  # A refusal on a thread's listener goes to `HalC2.AgentSandbox.Refusals` before its 403,
  # which with no thread streams running here records nothing: what the listener answers
  # is the same. That the thread shows it first is `HalC2.AgentSandboxRefusalsTest`'s.
  # A turn starting asks for the listener from a process that then ends.
  def listen(key) do
    wanted = wanted(key)
    result = Task.await(Task.async(fn -> ask(wanted) end))
    released()
    result
  end

  defp ask({hosts, thread}), do: Proxy.listen(hosts, thread)

  # The hosts and thread of `key`, made where the test host's port is known.
  defp wanted({allowlist, thread}), do: {Enum.map(allowlist, &pattern/1), thread}

  # A runtime: a process that asks for listeners and lives until it stops.
  def start_runtime(key) do
    pid = spawn(fn -> runtime() end)
    %{pid: pid, endpoint: in_runtime(pid, {:listen, wanted(key)})}
  end

  def endpoint(%{endpoint: endpoint}), do: endpoint
  def pid(%{pid: pid}), do: pid

  def listen_more(pid, key), do: in_runtime(pid, {:listen, wanted(key)})

  # A runtime taking over a durable agent after a restart (`HalC2.Subprocess.adopt/3`).
  def adopt(dir) do
    pid = spawn(fn -> runtime() end)
    :ok = in_runtime(pid, {:adopt, dir})
    pid
  end

  def stop_runtime(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    receive do: ({:DOWN, ^ref, :process, _, _} -> :ok)
    released()
  end

  defp runtime do
    receive do
      {from, {:listen, wanted}} -> send(from, {:did, ask(wanted)})
      {from, {:adopt, dir}} -> send(from, {:did, Proxy.adopted(dir)})
    end

    runtime()
  end

  defp in_runtime(pid, what) do
    send(pid, {self(), what})
    receive do: ({:did, result} -> result)
  end

  # Until the proxy has seen every ended process that used a listener end.
  defp released do
    if Enum.any?(Map.keys(:sys.get_state(Proxy).holders), &(not Process.alive?(&1))),
      do: released(),
      else: :ok
  end

  def put_session(thread, key), do: Proxy.put_session(thread, key)
  def session(thread), do: Proxy.session(thread)

  # A turn of `thread` that wants the sandbox `wanted`, as `HalC2.Orchestration` starts
  # one: its running session restarts if `Proxy.reseat/3` releases it, and a thread with
  # none starts a durable program recording `wanted`. Whether it restarted.
  def turn(thread, wanted) do
    :ok =
      Proxy.reseat(thread, wanted, fn ->
        if Map.has_key?(programs(), thread) do
          end_program(thread)
          Process.put({__MODULE__, :restarted}, true)
        end

        :ok
      end)

    unless Map.has_key?(programs(), thread) do
      {:ok, program} =
        Durable.launch(thread, ["sleep", "300"],
          agent_sandbox: if(wanted == :off, do: "off", else: wanted),
          scope: false
        )

      Process.put({__MODULE__, :programs}, Map.put(programs(), thread, program.dir))
    end

    Process.delete({__MODULE__, :restarted}) == true
  end

  def end_program(thread) do
    {dir, rest} = Map.pop(programs(), thread)
    Durable.kill_dir(dir)
    Process.put({__MODULE__, :programs}, rest)
    :ok
  end

  defp programs, do: Process.get({__MODULE__, :programs}, %{})

  # The MC restarting: its runtimes end with it, the durable agents run on.
  def restart(runtimes) do
    for pid <- runtimes, do: Process.exit(pid, :kill)
    :ok = HalC2.Prop.restart_service(Proxy)
    released()
  end

  # A close of `thread` sent to a proxy that is busy and then goes down with the MC:
  # whether the thread's connections were gone when the close returned, checked before
  # a new proxy starts.
  def close_crashing(runtimes, thread) do
    for pid <- runtimes, do: Process.exit(pid, :kill)

    workers =
      for {_key, pid, ^thread} <- :ets.tab2list(:hal_c2_agent_sandbox_proxy_workers), do: pid

    proxy = Process.whereis(Proxy)
    :ok = :sys.suspend(proxy)
    1 = :erlang.trace(proxy, true, [:receive])
    closing = Task.async(fn -> Proxy.close_thread(thread) end)

    # The close is in the busy proxy's mailbox before the proxy goes.
    receive do
      {:trace, ^proxy, :receive, {:"$gen_call", _, {:close_thread, ^thread}}} -> :ok
    after
      5_000 -> raise "the close never reached the proxy"
    end

    :ok =
      HalC2.Prop.restart_service(Proxy, fn ->
        :ok = Task.await(closing, :infinity)

        Process.put(
          {__MODULE__, :gone?},
          workers != [] and not Enum.any?(workers, &Process.alive?/1)
        )
      end)

    flush_trace(proxy)
    released()
    Process.delete({__MODULE__, :gone?})
  end

  # What the trace of a proxy now gone left here besides the close.
  defp flush_trace(proxy) do
    receive do
      {:trace, ^proxy, _, _} -> flush_trace(proxy)
    after
      0 -> :ok
    end
  end

  # The durable agent a runtime launches in its folder, going out through the first
  # listener the runtime asked for, recorded as a sandboxed launch does.
  def launch_durable(_pid, {allowlist, thread}) do
    dir =
      Path.join(Durable.root(), "d#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    :ok = Proxy.used_by(dir, Enum.map(allowlist, &pattern/1), thread)
    dir
  end

  def end_durable(dir) do
    File.rm_rf!(dir)
    :ok = Proxy.durable_gone()
    released()
  end

  # Ends the acceptor of `key`'s listener as an accept error would: whether the proxy is
  # the same process after.
  def fail_acceptor(key) do
    {:ok, endpoint} = listen(key)
    proxy = Process.whereis(Proxy)

    %{acceptor: acceptor} =
      :sys.get_state(Proxy).listeners |> Map.values() |> Enum.find(&(&1.endpoint == endpoint))

    ref = Process.monitor(acceptor)
    Process.exit(acceptor, {:accept, :econnaborted})
    receive do: ({:DOWN, ^ref, :process, _, _} -> :ok)
    _ = :sys.get_state(Proxy)
    Process.whereis(Proxy) == proxy and Process.alive?(proxy)
  end

  # Asks the listener of `allowlist` for `target`: the status it answers, and with a
  # 200 what the host then says.
  def connect(key, target) do
    {:ok, %{socket: path}} = listen(key)

    {:ok, socket} =
      :gen_tcp.connect({:local, path}, 0, [:binary, active: false, packet: :raw], 5_000)

    try do
      # An SSH client may send its greeting at once, behind the CONNECT.
      greeting = if target in [:ssh, :ssh_local], do: @client_greeting, else: ""

      :ok =
        :gen_tcp.send(socket, "CONNECT #{host(target)} HTTP/1.1\r\nHost: x\r\n\r\n" <> greeting)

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

  # More silent connections to `key`'s listener than it may have, and one behind them
  # that asks for a host no allowlist names: whether that one waited while they were
  # open, and the status it got once they closed.
  def flood(key) do
    {:ok, %{socket: path}} = listen(key)

    open = fn ->
      {:ok, socket} =
        :gen_tcp.connect({:local, path}, 0, [:binary, active: false, packet: :raw], 5_000)

      socket
    end

    silent = for _ <- 1..(@connections + 1), do: open.()
    last = open.()
    :ok = :gen_tcp.send(last, "CONNECT #{host(:bare)} HTTP/1.1\r\nHost: x\r\n\r\n")

    # The wait is for an answer that must not come.
    waited = if :gen_tcp.recv(last, 0, 50) == {:error, :timeout}, do: :waited, else: :answered

    most =
      :hal_c2_agent_sandbox_proxy_workers
      |> :ets.tab2list()
      |> Enum.frequencies_by(&elem(&1, 0))
      |> Map.values()
      |> Enum.max(fn -> 0 end)

    Enum.each(silent, &:gen_tcp.close/1)

    if waited == :waited and most <= @connections do
      {:ok, %{head: "HTTP/1.1 " <> <<status::binary-size(3), _::binary>>}} = read_head(last, "")
      :gen_tcp.close(last)
      {:waited, String.to_integer(status)}
    else
      {waited, most}
    end
  end

  # A connection to the echo host through `key`'s listener, left open: its id.
  def hold(key) do
    {:ok, %{socket: path}} = listen(key)

    {:ok, socket} =
      :gen_tcp.connect({:local, path}, 0, [:binary, active: false, packet: :raw], 5_000)

    :ok = :gen_tcp.send(socket, "CONNECT #{host(:echo)} HTTP/1.1\r\nHost: x\r\n\r\n")
    {:ok, %{head: "HTTP/1.1 200" <> _, rest: ""}} = read_head(socket, "")
    id = System.unique_integer([:positive])
    Process.put({__MODULE__, :tunnels}, Map.put(tunnels(), id, socket))
    id
  end

  defp tunnels, do: Process.get({__MODULE__, :tunnels}, %{})

  defp echoes?(socket),
    do:
      :gen_tcp.send(socket, "ping\n") == :ok and
        :gen_tcp.recv(socket, 5, 5_000) == {:ok, "ping\n"}

  # Waits for the close, which a proxy's end makes its connections see, not at once.
  defp closed?(socket), do: :gen_tcp.recv(socket, 0, 5_000) == {:error, :closed}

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
  defp pattern(:ssh), do: "a.test:22"
  defp pattern(:ssh_local), do: "127.0.0.1:#{Process.get({__MODULE__, :ssh_port})}"
  defp pattern(:echo), do: host(:echo)

  # `.test` never resolves (RFC 6761), so a host let through there is a 502. The names
  # are fully qualified (the trailing dot, which the allowlist ignores) or a resolver's
  # search domain could make them something that does.
  defp host(:a), do: "a.test.:443"
  defp host(:sub), do: "x.b.test.:443"
  defp host(:bare), do: "b.test.:443"
  defp host(:local), do: "127.0.0.1:#{Process.get({__MODULE__, :port})}"
  defp host(:ssh), do: "a.test.:22"
  defp host(:ssh_local), do: "127.0.0.1:#{Process.get({__MODULE__, :ssh_port})}"
  defp host(:echo), do: "127.0.0.1:#{Process.get({__MODULE__, :echo_port})}"

  # -- One case ---------------------------------------------------------------------

  defp begin_case do
    HalC2.Prop.scratch_home("agent-sandbox-proxy")
    # A socket path must fit in 108 bytes, so the listeners go under the temp folder.
    dir = Path.join(System.tmp_dir!(), "p#{rem(System.unique_integer([:positive]), 100_000)}")
    File.rm_rf!(dir)
    Process.put({__MODULE__, :dir}, dir)
    HalC2.Prop.put_env(:agent_sandbox_socket_dir, dir)
    HalC2.Prop.put_env(:agent_sandbox_connections, @connections)

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    {:ok, port} = :inet.port(listener)
    Process.put({__MODULE__, :port}, port)

    Process.put(
      {__MODULE__, :host},
      spawn(fn -> greet(listener) end) |> tap(&:gen_tcp.controlling_process(listener, &1))
    )

    {:ok, forge} =
      :gen_tcp.listen(0, [
        :binary,
        ip: {127, 0, 0, 1},
        active: false,
        reuseaddr: true,
        packet: :line
      ])

    {:ok, ssh_port} = :inet.port(forge)
    Process.put({__MODULE__, :ssh_port}, ssh_port)

    Process.put(
      {__MODULE__, :forge},
      spawn(fn -> forge(forge) end) |> tap(&:gen_tcp.controlling_process(forge, &1))
    )

    {:ok, echo} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    {:ok, echo_port} = :inet.port(echo)
    Process.put({__MODULE__, :echo_port}, echo_port)

    Process.put(
      {__MODULE__, :echo},
      spawn(fn -> echo(echo) end) |> tap(&:gen_tcp.controlling_process(echo, &1))
    )

    HalC2.Prop.start_services([Proxy])
  end

  defp end_case do
    for {_thread, dir} <- Process.delete({__MODULE__, :programs}) || %{},
        do: Durable.kill_dir(dir)

    HalC2.Prop.stop_services()
    if pid = Process.delete({__MODULE__, :host}), do: Process.exit(pid, :kill)
    if pid = Process.delete({__MODULE__, :forge}), do: Process.exit(pid, :kill)
    if pid = Process.delete({__MODULE__, :echo}), do: Process.exit(pid, :kill)
    for {_id, socket} <- Process.delete({__MODULE__, :tunnels}) || %{}, do: :gen_tcp.close(socket)
    if dir = Process.delete({__MODULE__, :dir}), do: File.rm_rf!(dir)
  end

  # An SSH forge: it greets, and answers the client's greeting with what it heard.
  defp forge(listener) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        :gen_tcp.send(socket, @forge_greeting)

        with {:ok, line} <- :gen_tcp.recv(socket, 0, 10_000),
             do: :gen_tcp.send(socket, "heard " <> line)

        :gen_tcp.close(socket)
        forge(listener)

      _ ->
        :ok
    end
  end

  # A host that sends back what each connection sends it, until the connection closes.
  defp echo(listener) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        pid = spawn(fn -> receive do: (:go -> echo_back(socket)) end)
        :ok = :gen_tcp.controlling_process(socket, pid)
        send(pid, :go)
        echo(listener)

      _ ->
        :ok
    end
  end

  defp echo_back(socket) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, data} ->
        :gen_tcp.send(socket, data)
        echo_back(socket)

      _ ->
        :gen_tcp.close(socket)
    end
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
