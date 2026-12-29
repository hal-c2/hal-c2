defmodule HalC2.PiRefreshPropTest do
  @moduledoc """
  A client's refresh of Pi (`HalC2.Acp.refresh/1`) against its other reads. Pi's first
  read can take long, so a refresh while it runs leaves it to finish and returns at
  once; any other refresh reads Pi again, as `reload/1` always does, and what a reload
  asked for stands whatever order the reads finish in. A Pi switched off is not read:
  a refresh or a reload then forgets the read under way, which publishes nothing.

  Each read's Pi is held until the case releases it, to answer with a model or to fail,
  which keeps the models the last read that answered found.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity

  @max_reads 3

  property "a refresh leaves Pi's first read to finish, and nothing overtaken is shown",
    numtests: HalC2.Prop.numtests(40),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()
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

  defp start_case do
    dir = HalC2.Prop.scratch_home("pi-refresh")
    HalC2.Prop.start_services([HalC2.Settings])
    :ok = HalC2.Settings.watch(self())

    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, packet: :line, active: false, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)
    case_pid = self()
    token = Integer.to_string(System.unique_integer([:positive]))
    acceptor = spawn_link(fn -> accept(listen, case_pid, token) end)
    Process.put(:acceptor, {acceptor, listen})
    Process.put(:reads, %{})

    pi = Path.join(dir, "pi")
    File.write!(pi, pi(port, token))
    File.chmod!(pi, 0o755)
    HalC2.Acp.forget("pi")
    configure(%{"binaryPath" => pi, "enabled" => true})
  end

  # Held Pis are let go so their reads end before the next case.
  defp end_case do
    for n <- Map.keys(Process.get(:reads)), do: release(n, :answers)
    close_strays()
    HalC2.Acp.forget("pi")
    {acceptor, listen} = Process.get(:acceptor)
    Process.unlink(acceptor)
    Process.exit(acceptor, :kill)
    :gen_tcp.close(listen)
    HalC2.Prop.stop_services()
  end

  # Ends when the case closes the listening socket. Only a connection that says this
  # case's token is one of its Pis: anything on the machine may connect to the port.
  defp accept(listen, case_pid, token) do
    with {:ok, socket} <- :gen_tcp.accept(listen) do
      with {:ok, line} <- :gen_tcp.recv(socket, 0, 10_000),
           [^token, cwd] <- String.split(String.trim(line), " ", parts: 2),
           :ok <- :gen_tcp.controlling_process(socket, case_pid) do
        send(case_pid, {:probe, socket, cwd})
      else
        _ -> :gen_tcp.close(socket)
      end

      accept(listen, case_pid, token)
    end
  end

  # The Pi a read asks for its models says where it runs, and waits for the label it
  # answers as its model. The one asked what it writes text with has none.
  defp pi(port, token) do
    """
    #!/usr/bin/env python3
    import json, os, socket, sys
    if "--version" in sys.argv:
        print("0.84.4")
        sys.exit(0)
    if "--no-tools" in sys.argv:
        sys.exit(0)
    label = outcome = None
    for line in sys.stdin:
        request = json.loads(line)
        if label is None:
            case = socket.create_connection(("127.0.0.1", #{port}))
            case.sendall(("#{token} " + os.getcwd() + "\\n").encode())
            label, outcome = case.makefile().readline().split()
        kind = request["type"]
        answer = {"type": "response", "command": kind, "id": request.get("id")}
        if outcome == "fails":
            answer.update(success=False, error=label + " failed")
        else:
            model = {"provider": "fake", "id": label, "name": label}
            answer.update(success=True, data={
                "get_state": {"model": model},
                "get_available_models": {"models": [model]},
                "get_commands": {"commands": []}}.get(kind, {}))
        print(json.dumps(answer), flush=True)
    """
  end

  # --- model ------------------------------------------------------------------

  # reads: those under way, oldest first, `current` while nothing overtook them. shown:
  # the models Pi is shown with, nil while none are known. last: those the last read
  # that answered found.
  def initial_state,
    do: %{reads: [], next: 0, shown: nil, last: ["default"], loading: false, enabled: true}

  def command(state) do
    releases =
      for read <- state.reads,
          do:
            {3, {:call, __MODULE__, :release, [read.n, frequency([{3, :answers}, {1, :fails}])]}}

    asks =
      for {weight, ask} <- [{4, :refresh}, {2, :reload}, {3, :list}],
          does = does(state, ask),
          does != :reads or length(state.reads) < @max_reads,
          do: {weight, {:call, __MODULE__, ask, [state.next, does]}}

    frequency(releases ++ asks ++ [{2, {:call, __MODULE__, :switch, [not state.enabled]}}])
  end

  # What asking does: starts a read, forgets the one under way, or leaves all as it is.
  defp does(%{enabled: true, loading: false, shown: nil}, :list), do: :reads
  defp does(_state, :list), do: :nothing
  defp does(%{enabled: false}, _ask), do: :forgets
  defp does(%{loading: true, shown: nil}, :refresh), do: :nothing
  defp does(_state, _ask), do: :reads

  def precondition(state, {:call, _, :release, [n, _outcome]}),
    do: Enum.any?(state.reads, &(&1.n == n))

  def precondition(state, {:call, _, :switch, [enabled]}), do: enabled != state.enabled

  def precondition(state, {:call, _, ask, [n, does]}),
    do:
      n == state.next and does == does(state, ask) and
        (does != :reads or length(state.reads) < @max_reads)

  def next_state(state, _result, {:call, _, :switch, [enabled]}), do: %{state | enabled: enabled}

  def next_state(state, _result, {:call, _, :release, [n, outcome]}) do
    {[read], rest} = Enum.split_with(state.reads, &(&1.n == n))
    state = %{state | reads: rest}
    found = ["default", "fake/#{label(n)}"]

    case {read.current, outcome} do
      {false, _} -> state
      {true, :answers} -> %{state | shown: found, last: found}
      {true, :fails} -> %{state | shown: state.last}
    end
  end

  def next_state(state, _result, {:call, _, _ask, [_n, :nothing]}), do: state
  def next_state(state, _result, {:call, _, _ask, [_n, :forgets]}), do: forgotten(state)

  def next_state(state, _result, {:call, _, _ask, [n, :reads]}) do
    state = forgotten(state)
    %{state | reads: state.reads ++ [%{n: n, current: true}], next: n + 1, loading: true}
  end

  defp forgotten(state) do
    reads = Enum.map(state.reads, &%{&1 | current: false})
    %{state | reads: reads, shown: nil, loading: false}
  end

  def postcondition(state, call, result), do: result == next_state(state, nil, call).shown

  defp label(n), do: "r#{n}"

  # --- commands: each answers the models Pi is shown with -----------------------

  def refresh(n, does), do: ask(n, does, fn -> HalC2.Acp.refresh("pi") end)
  def reload(n, does), do: ask(n, does, fn -> HalC2.Acp.reload("pi") end)

  # A listing never waits for the read it starts.
  def list(n, does) do
    drain_strays()
    HalC2.Acp.entry("pi")
    if does == :reads, do: started(n, nil)
    shown()
  end

  defp ask(n, does, fun) do
    drain_strays()
    task = Task.async(fun)
    if does == :reads, do: started(n, task), else: :ok = Task.await(task, 10_000)
    shown()
  end

  def switch(enabled) do
    configure(%{"enabled" => enabled})
    shown()
  end

  # Lets read `n`'s Pi go on, and returns once the read is done.
  def release(n, outcome) do
    {{socket, dir, task}, reads} = Map.pop(Process.get(:reads), n)
    Process.put(:reads, reads)
    :ok = :gen_tcp.send(socket, "#{label(n)} #{outcome}\n")
    :ok = if task, do: Task.await(task, 30_000), else: read_done(dir)
    :gen_tcp.close(socket)
    shown()
  end

  defp shown do
    models = :persistent_term.get({HalC2.Acp, "pi", :models}, nil)
    models && Enum.map(models, & &1["slug"])
  end

  defp configure(fields) do
    {:ok, _} =
      HalC2.Settings.update(fn settings ->
        pi = Map.merge(settings["providers"]["pi"] || %{}, fields)
        put_in(settings, [Access.key("providers", %{}), "pi"], pi)
      end)

    :ok
  end

  defp started(n, task) do
    receive do
      {:probe, socket, dir} ->
        Process.put(:reads, Map.put(Process.get(:reads), n, {socket, dir, task}))
    after
      10_000 -> raise "read #{n} started no Pi"
    end
  end

  # A Pi no read the model knows of started.
  defp drain_strays do
    receive do
      {:probe, socket, _dir} ->
        :gen_tcp.close(socket)
        raise "a Pi started that no read asked for"
    after
      0 -> :ok
    end
  end

  defp close_strays do
    receive do
      {:probe, socket, _dir} ->
        :gen_tcp.close(socket)
        close_strays()
    after
      0 -> :ok
    end
  end

  # A read's last broadcast follows the removal of its directory, which follows its
  # publication.
  defp read_done(dir) do
    receive do
      {:hal_c2_providers_changed, _} -> if File.exists?(dir), do: read_done(dir), else: :ok
    after
      30_000 -> raise "read in #{dir} did not finish"
    end
  end
end
