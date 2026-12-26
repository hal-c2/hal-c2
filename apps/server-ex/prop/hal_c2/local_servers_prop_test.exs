defmodule HalC2.LocalServersPropTest do
  @moduledoc """
  A state machine over `HalC2.LocalServers` and `HalC2.LocalServers.Stop`: clients
  subscribing under refs with preview addresses of their own, letting go of one ref, going
  down; processes of threads, terminals, agents, other MCs and nobody starting, ending and
  taking ports; scans, one of which may be held while the rest goes on, and then finish,
  fail, crash or be killed; and stops, during which a port or a process id may go to another
  process at any look at the machine (`HalC2.Test.FakeHost`). Each address answers with a
  page.

  After each command:

  - the addresses kept for a client are those of the refs it still holds, and none for
    a client with no ref left, whether it let go of its last or went down;
  - what a client was last told holds addresses of its own only, never another
    client's, and nothing at all once it has no ref left;
  - after a scan a client is told exactly the addresses of the refs it holds, but for one
    on a port whose holder is not listed, and exactly the listeners there are: a thread's
    under that thread while its terminal is open, another MC's under none, and no agent's
    own or one whose owner cannot be told; so also after one that was held, for clients
    that came or left meanwhile too;
  - a scan that failed leaves what was found before, unless another was due right after it;
  - nothing was asked of a port that a thread, an agent or another MC holds, or one whose
    holder cannot be told.

  After a stop:

  - each signal reached a process of the server the client saw, in the thread it named,
    and never the MC, what started it, an agent, a shell or what got a process id since;
  - a process is asked before it is killed, and a refused stop signalled nothing;
  - with the machine left alone, it is refused for the reason there is, or none of the
    server's processes is left.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.LocalServers
  alias HalC2.LocalServers.Stop
  alias HalC2.Test.FakeHost

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @clients [:c1, :c2, :c3]
  @refs [:a, :b]
  @ports [3001, 3002, 3003, 3004]
  @urls for port <- @ports, do: "http://localhost:#{port}/"
  @threads ["t1", "t2"]

  property "clients see their servers, and a stop reaches only the one it names",
    numtests: HalC2.Prop.numtests(200),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            FakeHost.start()
            Application.put_env(:hal_c2, :local_servers_listeners, &listeners/0)
            Application.put_env(:hal_c2, :local_servers_probe, &asked/1)
            # One that ignores being asked is killed at once.
            Application.put_env(:hal_c2, :local_servers_stop_ms, 0)
            HalC2.Prop.start_services([LocalServers])
            for client <- @clients, do: spawn_client(client)
            {history, state, result} = run_commands(__MODULE__, cmds)
            if pid = Process.delete(:held), do: Process.exit(pid, :kill)
            for client <- @clients, do: Process.exit(pid(client), :kill)
            HalC2.Prop.stop_services()
            FakeHost.stop()
            Application.delete_env(:hal_c2, :local_servers_probe)
            Application.delete_env(:hal_c2, :local_servers_stop_ms)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ------------------------------------------------------------------

  # subs: client => %{ref => urls}; scanned: whether no change since the last scan;
  # told: client => the addresses it may have been told since that scan (a ref let go
  # of keeps its addresses in the last list until the next scan); held: whether a scan
  # waits to list the ports; again: whether another was asked for meanwhile. What runs on the machine is not in it: `FakeHost` is that
  # model, and says what each process is.
  def initial_state, do: %{subs: %{}, scanned: true, told: %{}, held: false, again: false}

  def command(s) do
    slow =
      cond do
        s.held -> [{8, {:call, __MODULE__, :release, [oneof([:finish, :fail, :crash, :kill])]}}]
        s.subs != %{} -> [{4, {:call, __MODULE__, :hold, []}}]
        true -> []
      end

    frequency(
      slow ++
        [
          {4,
           {:call, __MODULE__, :subscribe,
            [oneof(@clients), oneof(@refs), resize(3, list(oneof(@urls)))]}},
          {2, {:call, __MODULE__, :unsubscribe, [oneof(@clients), oneof(@refs)]}},
          {1, {:call, __MODULE__, :down, [oneof(@clients)]}},
          {5, {:call, __MODULE__, :scan, []}},
          {8, {:call, __MODULE__, :start, [kind(), oneof(@ports), relation(), options()]}},
          {2, {:call, __MODULE__, :finish, [nat()]}},
          {1, {:call, __MODULE__, :close_terminal, [oneof(@threads)]}},
          {1, {:call, __MODULE__, :mc_listens, [oneof([:mc, :above])]}},
          {2, {:call, __MODULE__, :replace, [oneof(@ports), kind()]}},
          {8,
           {:call, __MODULE__, :stop,
            [oneof(@ports), oneof([:its | @threads]), oneof([:listed, :holder]), race()]}}
        ]
    )
  end

  defp kind do
    frequency([
      {5, {:server, oneof(@threads), nil}},
      {3, {:server, oneof(@threads), "term"}},
      {2, {:shell, oneof(@threads), "term"}},
      {2, {:agent, oneof(@threads)}},
      {1, oneof([:other_mc, :stranger, :hidden])}
    ])
  end

  # Where a server is among what runs: below another process, or in its process group.
  defp relation, do: frequency([{2, nil}, {2, {:below, nat()}}, {1, {:group, nat()}}])

  defp options do
    [
      known_by: frequency([{3, :env}, {1, :scope}, {1, :parent}]),
      term: frequency([{3, :ends}, {2, :ignores}, {1, :reused}])
    ]
  end

  # What happens to one of the port's holders just before the given look at the machine.
  defp race do
    oneof([
      nil,
      {integer(1, 20), nat(), oneof([:ends, {:replaced, kind()}, {:moved, kind()}])}
    ])
  end

  def precondition(s, {:call, _, :hold, []}), do: s.subs != %{} and not s.held
  def precondition(s, {:call, _, :release, [_]}), do: s.held
  def precondition(_s, _call), do: true

  def next_state(s, _res, {:call, _, :subscribe, [client, ref, urls]}) do
    %{
      s
      | subs: Map.update(s.subs, client, %{ref => urls}, &Map.put(&1, ref, urls)),
        told: Map.update(s.told, client, urls, &Enum.uniq(&1 ++ urls)),
        scanned: false,
        again: s.held
    }
  end

  def next_state(s, _res, {:call, _, :unsubscribe, [client, ref]}) do
    refs = Map.delete(s.subs[client] || %{}, ref)

    if refs == %{},
      do: gone(s, client),
      else: %{s | subs: Map.put(s.subs, client, refs), scanned: false}
  end

  def next_state(s, _res, {:call, _, :down, [client]}), do: gone(s, client)

  # Asked for during another, it runs after that one.
  def next_state(%{held: true} = s, _res, {:call, _, :scan, []}),
    do: %{s | again: s.subs != %{}}

  def next_state(s, _res, {:call, _, :scan, []}), do: scanned(s)
  def next_state(s, _res, {:call, _, :hold, []}), do: %{s | held: true}

  def next_state(s, _res, {:call, _, :release, [:finish]}),
    do: scanned(%{s | held: false, again: false})

  def next_state(s, _res, {:call, _, :release, [_]}),
    do: %{s | held: false, again: false, scanned: false}

  # The rest changes the machine, or may have.
  def next_state(s, _res, {:call, _, _, _}), do: %{s | scanned: false}

  defp scanned(s) do
    told = Map.new(s.subs, fn {client, _} -> {client, own(s, client)} end)
    %{s | scanned: true, told: told}
  end

  defp gone(s, client) do
    subs = Map.delete(s.subs, client)
    again = s.again and subs != %{}
    %{s | subs: subs, told: Map.delete(s.told, client), scanned: false, again: again}
  end

  def postcondition(before, {:call, _, :subscribe, [client, _, _]} = call, {:ok, list}) do
    next = next_state(before, nil, call)
    reply = own_urls(list)
    reply -- next.told[client] == [] and state_ok?(next)
  end

  def postcondition(before, {:call, _, :stop, _} = call, stop),
    do:
      safe?(stop) and (stop.race != nil or right?(stop)) and
        state_ok?(next_state(before, nil, call))

  def postcondition(before, {:call, _, :release, [how]} = call, scan) do
    next = next_state(before, nil, call)

    cond do
      before.again and not scan.again -> false
      how == :finish -> state_ok?(next)
      # Another was due, and that one finished.
      scan.again -> state_ok?(scanned(next))
      before.subs == %{} -> scan.after == nil and state_ok?(next)
      true -> scan.after == scan.before and state_ok?(next)
    end
  end

  def postcondition(before, {:call, _, _, _} = call, _result),
    do: state_ok?(next_state(before, nil, call))

  defp state_ok?(s) do
    state = :sys.get_state(LocalServers)

    kept =
      Map.new(state.configured, fn {client, refs} -> {name(client), Map.new(refs)} end)

    kept == s.subs and FakeHost.now().asked == [] and
      Enum.all?(@clients, fn client ->
        told = state.sent[pid(client)]

        cond do
          not is_map_key(s.subs, client) -> told == nil
          told == nil -> false
          own_urls(%{"servers" => told}) -- s.told[client] != [] -> false
          true -> not s.scanned or told_right?(told, own(s, client))
        end
      end)
  end

  # Whether `told` is what the machine has, with the client's `own` addresses in place of
  # the listeners on their ports.
  defp told_right?(told, own) do
    machine = FakeHost.now()

    Enum.all?(@ports, fn port ->
      url = "http://localhost:#{port}/"
      here = Enum.filter(told, &(&1["port"] == port))
      quiet? = machine |> FakeHost.on(port) |> Enum.any?(&(whose(machine, &1) != :none))

      cond do
        # Listed as it was while its parent ran, if a scan saw it then.
        machine |> FakeHost.on(port) |> Enum.any?(&orphan?(machine, &1)) -> true
        url in own and not quiet? -> Enum.map(here, & &1["url"]) == [url]
        url in own and here != [] and hd(here)["url"] != url -> false
        true -> listed_right?(machine, port, here)
      end
    end)
  end

  defp listed_right?(machine, port, here) do
    owners =
      for {pid, process} = holder <- FakeHost.on(machine, port),
          do: {pid, process.started, whose(machine, holder)}

    threads = for {pid, started, {:thread, thread, id}} <- owners, do: {pid, started, thread, id}
    closed? = fn {_, _, thread, id} -> id != nil and shells(machine, thread) == [] end

    case here do
      [] ->
        owners == [] or List.keymember?(owners, :withheld, 2) or Enum.any?(threads, closed?)

      [%{"threadId" => thread, "pid" => pid, "processStart" => started} = server] ->
        id = server["terminal"]["terminalId"]
        found = {pid, started, thread, id}
        found in threads and not closed?.(found) and not List.keymember?(owners, :withheld, 2)

      [_] ->
        owners != [] and threads == [] and not List.keymember?(owners, :withheld, 2)

      _ ->
        false
    end
  end

  # Whose `process` is, from what it is and what is left to tell it by.
  defp whose(machine, {_pid, process}) do
    cond do
      process.is == :mc -> :none
      agents?(machine.processes, process) or process.is == :hidden -> :withheld
      is_binary(elem(process.env, 1)) -> named(process.is)
      process.scope -> if scope?(machine, process), do: named(process.is), else: :other
      true -> above(machine, process.parent)
    end
  end

  # Only its parent told whose it is, and nothing does now.
  defp orphan?(machine, {_, process} = holder) do
    match?({:server, _, _}, process.is) and process.env == {:ok, nil} and
      process.scope == nil and whose(machine, holder) == :none
  end

  # The first process above that names whose it is.
  defp above(machine, pid) do
    case machine.processes[pid] do
      nil -> :none
      %{is: :mc} -> :none
      %{env: {:ok, entry}, is: is} when is_binary(entry) -> named(is)
      %{parent: parent} -> above(machine, parent)
    end
  end

  defp named({:agent, thread}), do: {:thread, thread, nil}
  defp named({_, thread, id}), do: {:thread, thread, id}
  defp named(_), do: :other

  # An agent, or in the process group of one.
  defp agents?(processes, %{group: group}),
    do: Enum.any?(processes, fn {_, p} -> match?({:agent, _}, p.is) and p.group == group end)

  defp scope?(machine, %{scope: scope, is: is}) do
    Enum.any?(machine.processes, fn {_, p} ->
      p.scope == scope and p.is != is and elem_of(p.is) in [:agent, :shell]
    end)
  end

  defp elem_of(is) when is_tuple(is), do: elem(is, 0)
  defp elem_of(is), do: is

  defp shells(machine, thread),
    do: for({pid, %{is: {:shell, ^thread, _}}} <- machine.processes, do: pid)

  # --- a stop ------------------------------------------------------------------

  defp safe?(%{reply: reply, seen: seen, thread: thread, before: before, after: machine} = stop) do
    held = Map.get(machine.held, stop.port, [])
    asked = for {:TERM, pid, %{started: started}, _} <- machine.signals, do: {pid, started}

    ended? = fn {_, pid, process, _} ->
      machine.processes[pid][:started] != process.started
    end

    (match?({:ok, nil}, reply) or machine.signals == []) and
      Enum.all?(machine.signals, fn {name, pid, process, processes} ->
        process != nil and match?({:server, ^thread, _}, process.is) and
          not agents?(processes, process) and
          {pid, process.started} in held and
          (pid != seen.pid or process.started == seen.started) and
          (name == :TERM or {pid, process.started} in asked or
             before.processes[pid][:started] != process.started)
      end) and Enum.all?(machine.signals, ended?)
  end

  # What a stop comes to when nothing happens in the middle of it.
  defp right?(%{seen: seen, thread: thread, before: machine} = stop) do
    holders = FakeHost.on(machine, stop.port)

    expected =
      cond do
        holders == [] -> "not_listening"
        Enum.any?(holders, &protected?(machine, &1)) -> "protected"
        machine.processes[seen.pid][:started] != seen.started -> "changed"
        seen.pid not in Enum.map(holders, &elem(&1, 0)) -> "changed"
        Enum.all?(holders, &match?({:thread, ^thread, _}, whose(machine, &1))) -> nil
        true -> "not_owned"
      end

    # With what a holder started, where that is the thread's too.
    below =
      for {holder, _} <- holders,
          {_, %{parent: ^holder}} = child <- machine.processes,
          match?({:thread, ^thread, _}, whose(machine, child)),
          not protected?(machine, child),
          do: child

    left =
      for {pid, p} <- holders ++ below,
          stop.after.processes[pid][:started] == p.started,
          do: pid

    case stop.reply do
      {:ok, nil} -> expected == nil and left == []
      {:error, %{"reason" => reason}} -> expected == reason
    end
  end

  defp protected?(machine, {_, process}) do
    elem_of(process.is) in [:mc, :above, :agent, :shell] or agents?(machine.processes, process)
  end

  # --- wrappers ---------------------------------------------------------------

  def subscribe(client, ref, urls) do
    reply = LocalServers.subscribe_urls(pid(client), urls, ref)
    settle()
    reply
  end

  def unsubscribe(client, ref) do
    LocalServers.unsubscribe(pid(client), ref)
    :sys.get_state(LocalServers)
    :ok
  end

  # What the monitor sends when the client dies; the client itself lives on.
  def down(client) do
    send(LocalServers, {:DOWN, make_ref(), :process, pid(client), :killed})
    :sys.get_state(LocalServers)
    :ok
  end

  def scan, do: if(Process.get(:held), do: LocalServers.rescan(), else: LocalServers.scan())

  # Starts a scan that stays at listing the ports until `release/1`.
  def hold do
    Application.put_env(:hal_c2, :local_servers_prop_hold, self())
    LocalServers.rescan()

    receive do
      {:listing, pid} -> Process.put(:held, pid)
    after
      5_000 -> raise "no scan started"
    end

    :ok
  end

  # How the held scan ends. Returns whether another was due after it, and what was found
  # before and after.
  def release(how) do
    %{again: again, base: before} = :sys.get_state(LocalServers)
    pid = Process.delete(:held)
    if how == :kill, do: Process.exit(pid, :kill), else: send(pid, {:go, how})
    settle()
    %{again: again, before: before, after: :sys.get_state(LocalServers).base}
  end

  # The machine's ports, once a held scan may list them.
  defp listeners do
    holder = Application.get_env(:hal_c2, :local_servers_prop_hold)

    if holder do
      Application.delete_env(:hal_c2, :local_servers_prop_hold)
      send(holder, {:listing, self()})

      receive do
        {:go, :finish} -> FakeHost.listeners()
        {:go, :fail} -> {:error, "the listing failed"}
        {:go, :crash} -> exit(:crashed)
      end
    else
      FakeHost.listeners()
    end
  end

  def start(kind, port, relation, options) do
    machine = FakeHost.now()

    {kind, more} =
      case {kind, relation && nth(machine, elem(relation, 1)), relation} do
        # What a process starts with a clean environment is of the thread that one is of.
        {{:server, _, _}, {pid, %{is: is}}, {:below, _}} ->
          {below(kind, is, options), [parent: pid]}

        {{:server, _, _}, {_, %{group: group}}, {:group, _}} ->
          {kind, [group: group]}

        _ ->
          {kind, []}
      end

    options =
      cond do
        elem_of(kind) != :server ->
          []

        # A scope there is, or its environment says it.
        options[:known_by] == :scope and not scope?(machine, FakeHost.process(kind, options)) ->
          [term: options[:term]]

        # Nothing above it names a thread.
        options[:known_by] == :parent and not named_above?(machine, more[:parent]) ->
          [term: options[:term]]

        true ->
          options
      end

    FakeHost.add(FakeHost.process(kind, [ports: [port]] ++ more ++ options))
  end

  defp named_above?(machine, parent),
    do: parent != nil and match?({:thread, _, _}, above(machine, parent))

  defp below(kind, is, options) do
    case options[:known_by] == :parent and named(is) do
      {:thread, thread, id} -> {:server, thread, id}
      _ -> kind
    end
  end

  def finish(index) do
    with {pid, _} <- nth(FakeHost.now(), index), do: FakeHost.change(&FakeHost.drop(&1, pid))
    :ok
  end

  def close_terminal(thread) do
    for pid <- shells(FakeHost.now(), thread), do: FakeHost.change(&FakeHost.drop(&1, pid))
    :ok
  end

  # On a port of its own: it holds it for good.
  def mc_listens(which) do
    machine = FakeHost.now()
    {pid, _} = Enum.find(machine.processes, fn {_, process} -> process.is == which end)
    FakeHost.listen(pid, Enum.max(@ports))
  end

  def replace(port, kind), do: FakeHost.change(&happen(&1, port, 0, {:replaced, kind}))

  # `thread` stops what `seen` says holds the port: what it was told of in the last list, or
  # what holds it now, whatever that is.
  def stop(port, thread, seen, race) do
    FakeHost.forget()
    before = FakeHost.now()

    listed =
      Enum.find(
        (:sys.get_state(LocalServers).base || %{"servers" => []})["servers"],
        &(&1["port"] == port and is_map_key(&1, "threadId"))
      )

    holder = List.first(FakeHost.on(before, port))

    {pid, started, its} =
      cond do
        seen == :listed and listed ->
          {listed["pid"], listed["processStart"], listed["threadId"]}

        holder ->
          {pid, process} = holder

          {pid, process.started,
           if(match?({:thread, _, _}, whose(before, holder)),
             do: elem(whose(before, holder), 1),
             else: "t1"
           )}

        true ->
          {2, "s", "t1"}
      end

    thread = if thread == :its, do: its, else: thread
    # The service that lists the servers is not needed for a stop, nor held up by one.
    :sys.suspend(LocalServers)

    with {look, nth, what} <- race,
         do: FakeHost.later(look, &happen(&1, port, nth, what))

    reply =
      Stop.request(%{
        "threadId" => thread,
        "port" => port,
        "pid" => pid,
        "processStart" => started
      })

    machine = FakeHost.now()
    FakeHost.forget()
    :sys.resume(LocalServers)
    settle()

    %{
      reply: reply,
      port: port,
      thread: thread,
      seen: %{pid: pid, started: started},
      race: race,
      before: before,
      after: machine
    }
  end

  # What one of a port's holders comes to; the MC and what started it stay.
  defp happen(machine, port, nth, what) do
    held =
      for {_, p} = holder <- FakeHost.on(machine, port), p.is not in [:mc, :above], do: holder

    case {held != [] && Enum.at(held, rem(nth, length(held))), what} do
      {false, _} ->
        machine

      {{pid, _}, :ends} ->
        FakeHost.drop(machine, pid)

      {{pid, _}, {:replaced, kind}} ->
        FakeHost.put(machine, pid, FakeHost.process(kind, ports: [port]))

      {{pid, _}, {:moved, kind}} ->
        machine
        |> FakeHost.drop(pid)
        |> FakeHost.put(machine.next + 100_000, FakeHost.process(kind, ports: [port]))
    end
  end

  # Runs in place of each probe: whether nothing should have been sent there is kept.
  defp asked(target) do
    {port, answer} =
      case target do
        {:listener, {port, _, _, _}} -> {port, "http"}
        {:url, url} -> {URI.parse(url).port, true}
      end

    machine = FakeHost.now()

    if machine |> FakeHost.on(port) |> Enum.any?(&(whose(machine, &1) != :none)),
      do: FakeHost.change(&%{&1 | asked: [target | &1.asked]})

    answer
  end

  # Waits for the scan that a subscription or a stop has the service do at once: until none
  # runs and the next is seconds off. A held one is not waited for.
  defp settle do
    %{scan: scan, timer: timer} = :sys.get_state(LocalServers)
    due? = timer != nil and Process.read_timer(timer) in [false, 0]

    if (scan != nil or due?) and Process.get(:held) == nil do
      :erlang.yield()
      settle()
    end
  end

  # --- helpers ----------------------------------------------------------------

  defp nth(machine, index) do
    case machine.processes
         |> Enum.reject(fn {_, p} -> p.is in [:mc, :above] end)
         |> Enum.sort() do
      [] -> nil
      processes -> Enum.at(processes, rem(index, length(processes)))
    end
  end

  defp own(s, client) do
    (s.subs[client] || %{}) |> Map.values() |> List.flatten() |> Enum.uniq() |> Enum.sort()
  end

  # The addresses a client named, which end in a slash as a listener's own do not.
  defp own_urls(%{"servers" => servers}),
    do: for(%{"url" => url} <- servers, String.ends_with?(url, "/"), do: url)

  defp name(pid), do: Enum.find(@clients, &(pid(&1) == pid))

  defp spawn_client(client) do
    pid = spawn(fn -> loop() end)
    Process.put({:client, client}, pid)
  end

  defp loop do
    receive do
      _ -> loop()
    end
  end

  defp pid(client), do: Process.get({:client, client})
end
