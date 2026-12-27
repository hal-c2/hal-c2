defmodule HalC2.OpenCodeCliVersionPropTest do
  @moduledoc """
  The version `HalC2.Acp` shows for OpenCode instances whose server is on this machine: the
  installed CLI's, read once for all that run it. Two instances on one CLI are read by
  reloads (a refresh by hand, an update) and periodic checks, and forgotten, in any order.
  Each `--version` is held until the case releases it, to answer or to fail. A reload always
  asks the CLI, and a periodic check only while its version is not known. Whatever order
  they end in, what the CLI said to the read that began last stands, so a read from before
  an update never puts the old version back; and an instance shows what stood when its
  latest read ended.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity

  @instances ["one", "two"]
  @max_reads 3

  # Short cases: a held `--version` has ten seconds.
  property "the read of the CLI that began last stands",
    numtests: HalC2.Prop.numtests(80),
    max_size: 15 do
    {url, _log} = HalC2.Test.FakeHttp.start(%{"/provider" => {200, %{"all" => []}}})

    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case(url)
            {history, state, result} = run_commands(__MODULE__, cmds)
            end_case()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # The CLI connects to the case, says the case's token, and prints the line it is sent.
  defp start_case(url) do
    dir = HalC2.Prop.scratch_home("opencode-cli-version")
    HalC2.Prop.start_services([HalC2.Settings])

    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, packet: :line, active: false, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)
    token = Integer.to_string(System.unique_integer([:positive]))
    cli = Path.join(dir, "opencode")

    File.write!(cli, """
    #!/usr/bin/env python3
    import socket
    case = socket.create_connection(("127.0.0.1", #{port}))
    case.sendall(b"#{token}\\n")
    print(case.makefile().readline(), end="")
    """)

    File.chmod!(cli, 0o755)
    config = %{"binaryPath" => cli, "serverUrl" => url}
    instance = %{"driver" => "opencode", "enabled" => true, "config" => config}
    {_, version} = HalC2.Settings.get()
    instances = Map.new(@instances, &{&1, instance})
    {:ok, _} = HalC2.Settings.put(%{"providerInstances" => instances}, version)

    Enum.each(@instances, &HalC2.Acp.forget/1)
    Process.put(:listen, {listen, token})
    Process.put(:reads, %{})
  end

  defp end_case do
    for n <- Map.keys(Process.get(:reads)), do: release(n, nil)
    Enum.each(@instances, &HalC2.Acp.forget/1)
    {listen, _token} = Process.get(:listen)
    :gen_tcp.close(listen)
    HalC2.Prop.stop_services()
  end

  # --- model ------------------------------------------------------------------

  # reads: those whose CLI is held, by number in the order they began, with their
  # instance. current: each instance's read that nothing overtook, held or not.
  # known: the number of the read that stands and what the CLI said to it.
  # shown: each instance's version.
  def initial_state,
    do: %{reads: %{}, next: 0, current: %{}, known: {-1, nil}, shown: %{}}

  def command(state) do
    held = Map.keys(state.reads)

    starts =
      if length(held) < @max_reads,
        do: [
          {3, {:call, __MODULE__, :reload, [state.next, oneof(@instances)]}},
          {3, {:call, __MODULE__, :periodic, [state.next, oneof(@instances), asks?(state)]}}
        ],
        else: []

    ends =
      if held == [],
        do: [],
        else: [
          {5,
           {:call, __MODULE__, :release,
            [oneof(held), frequency([{3, oneof(["1.14.19", "1.15.0", "2.0.0"])}, {1, nil}])]}}
        ]

    frequency([{1, {:call, __MODULE__, :forget, [oneof(@instances)]}} | starts ++ ends])
  end

  defp asks?(%{known: {_n, version}}), do: version == nil

  def precondition(state, {:call, _, :reload, [n, _id]}), do: starts?(state, n)

  def precondition(state, {:call, _, :periodic, [n, _id, asks]}),
    do: starts?(state, n) and asks == asks?(state)

  def precondition(state, {:call, _, :release, [n, _]}), do: is_map_key(state.reads, n)
  def precondition(_state, _call), do: true

  defp starts?(state, n), do: n == state.next and map_size(state.reads) < @max_reads

  # A reload forgets the instance first; a periodic check leaves it as it was.
  def next_state(state, _result, {:call, _, :reload, [n, id]}),
    do: held(%{state | shown: Map.delete(state.shown, id)}, n, id)

  def next_state(state, _result, {:call, _, :periodic, [n, id, true]}), do: held(state, n, id)

  def next_state(state, _result, {:call, _, :periodic, [n, id, false]}) do
    {_, version} = state.known

    %{
      state
      | next: n + 1,
        current: Map.put(state.current, id, n),
        shown: Map.put(state.shown, id, version)
    }
  end

  def next_state(state, _result, {:call, _, :release, [n, version]}) do
    {id, reads} = Map.pop!(state.reads, n)
    {last, _} = state.known
    known = if n > last, do: {n, version}, else: state.known
    {_, stands} = known

    shown =
      if state.current[id] == n and stands != nil,
        do: Map.put(state.shown, id, stands),
        else: state.shown

    %{state | reads: reads, known: known, shown: shown}
  end

  def next_state(state, _result, {:call, _, :forget, [id]}),
    do: %{state | current: Map.delete(state.current, id), shown: Map.delete(state.shown, id)}

  defp held(state, n, id) do
    %{
      state
      | next: n + 1,
        reads: Map.put(state.reads, n, id),
        current: Map.put(state.current, id, n)
    }
  end

  def postcondition(state, call, result), do: result == next_state(state, result, call).shown

  # --- commands ---------------------------------------------------------------

  def reload(n, id), do: started(n, fn -> HalC2.Acp.reload(id) end)

  def periodic(n, id, true), do: started(n, fn -> [] = HalC2.Acp.periodic_check([id]) end)

  # One that asked the CLI would wait for the case to answer it, which it does not.
  def periodic(_n, id, false) do
    task = Task.async(fn -> HalC2.Acp.periodic_check([id]) end)
    {:ok, []} = Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill)
    shown()
  end

  def release(n, version) do
    {{socket, task}, reads} = Map.pop!(Process.get(:reads), n)
    Process.put(:reads, reads)
    :ok = :gen_tcp.send(socket, "#{version || "no version"}\n")
    Task.await(task, 30_000)
    :gen_tcp.close(socket)
    shown()
  end

  def forget(id) do
    HalC2.Acp.forget(id)
    shown()
  end

  # Read `n` holds its CLI once this returns.
  defp started(n, read) do
    task = Task.async(read)
    socket = accept(Process.get(:listen))
    Process.put(:reads, Map.put(Process.get(:reads), n, {socket, task}))
    shown()
  end

  # Anything on the machine may connect to the port; only the case's CLI says its token.
  defp accept({listen, token} = from) do
    {:ok, socket} = :gen_tcp.accept(listen, 10_000)

    case :gen_tcp.recv(socket, 0, 10_000) do
      {:ok, line} when line == token <> "\n" ->
        socket

      _ ->
        :gen_tcp.close(socket)
        accept(from)
    end
  end

  defp shown,
    do: for(id <- @instances, version = HalC2.Acp.version(id), into: %{}, do: {id, version})
end
