defmodule HalC2.AcpClientTerminalsPropTest do
  @moduledoc """
  The terminals the MC runs for an ACP agent (`HalC2.Acp.ClientTerminals`), as real shell
  commands: some end by themselves, some run on, some leave a child behind, and some ignore
  a stop. Over creates, outputs, waits, kills and releases by two sessions, the end of a
  turn, the end of the agent's session and a crash of the process that runs them:

  - at most 16 commands run at once and at most 64 terminals are not released, and one that
    would be past either is refused;
  - a terminal of another session, one that was released and one that never was are unknown
    to every call;
  - every wait and every release is answered exactly once: a wait once its command ended,
    with how it ended;
  - after a release, the end of a turn, the end of the session or a crash, nothing that the
    command started runs.

  And what a command printed (`ClientTerminals.Output`) is, however its two streams were cut
  and interleaved, each stream's characters whole and in order, and the newest of them
  within the limit.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Acp.ClientTerminals, as: Terminals
  alias HalC2.Acp.ClientTerminals.Output

  @moduletag timeout: :infinity
  @live 16
  @unreleased 64

  setup do
    HalC2.Prop.put_env(:acp_terminal_kill_ms, 50)
    on_exit(&HalC2.Prop.restore_env/0)
  end

  property "terminals stay within their limits, answer every wait once and leave nothing running",
    numtests: HalC2.Prop.numtests(40),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()

            try do
              {history, state, result} = run_commands(__MODULE__, cmds)
              left = finish(state)

              (result == :ok and left == [])
              |> when_fail(
                IO.puts([HalC2.Prop.report(cmds, history, state, result), inspect(left)])
              )
              |> aggregate(command_names(cmds))
            after
              end_case()
            end
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  property "output keeps each stream's characters whole and in order, up to its limit",
    numtests: HalC2.Prop.numtests(300) do
    forall {out, err, cuts, limit} <-
             {list(oneof(["a", "é", "語", "🌍"])), list(oneof(["b", "ß", "字", "🚀"])),
              list({boolean(), range(1, 9)}), oneof([range(0, 40), 1000])} do
      texts = %{stdout: Enum.join(out), stderr: Enum.join(err)}
      output = texts |> feed(cuts, Output.new(limit)) |> Output.close()
      text = Output.text(output)
      total = byte_size(texts.stdout) + byte_size(texts.stderr)

      kept? =
        for {stream, alphabet} <- [stdout: ~w(a é 語 🌍), stderr: ~w(b ß 字 🚀)] do
          kept = for c <- String.graphemes(text), c in alphabet, into: "", do: c

          if total <= limit,
            do: kept == texts[stream],
            else: String.ends_with?(texts[stream], kept)
        end

      (Enum.all?(kept?) and String.valid?(text) and byte_size(text) <= limit and
         (total <= limit or byte_size(text) > limit - 4) and
         output.total == total and Output.truncated?(output) == total > limit)
      |> when_fail(IO.inspect({texts, limit, text}))
    end
  end

  # Reads of the two streams as `cuts` has them, then what is left of each.
  defp feed(texts, [{out?, size} | cuts], output) do
    stream = if out?, do: :stdout, else: :stderr
    size = min(size, byte_size(texts[stream]))
    <<read::binary-size(^size), rest::binary>> = texts[stream]
    feed(%{texts | stream => rest}, cuts, Output.add(output, stream, read))
  end

  defp feed(texts, [], output),
    do: Enum.reduce(texts, output, fn {stream, rest}, out -> Output.add(out, stream, rest) end)

  # --- model ----------------------------------------------------------------------

  # `terminals` by number, in the order they were made; `waits` are the ones that wait on a
  # command that runs, by number.
  def initial_state, do: %{made: 0, asked: 0, terminals: %{}, waits: %{}}

  def command(state) do
    frequency([
      {5, {:call, __MODULE__, :create, [state.made, session(), kind(), oneof([1, 1, 2, 5, 9])]}},
      {2, {:call, __MODULE__, :output, [session(), terminal(state)]}},
      {4, {:call, __MODULE__, :wait, [state.asked, session(), terminal(state)]}},
      {2, {:call, __MODULE__, :kill, [state.asked, session(), terminal(state)]}},
      {4, {:call, __MODULE__, :release, [state.asked, session(), terminal(state)]}},
      {1, {:call, __MODULE__, :end_turn, []}},
      {1, {:call, __MODULE__, :restart, [oneof([:stop, :crash])]}}
    ])
  end

  defp session, do: frequency([{5, "s-1"}, {1, "s-2"}])
  # Ends with that code, runs on, or runs on with a child or against a stop.
  defp kind, do: frequency([{4, range(0, 9)}, {4, :runs}, {2, :child}, {1, :stubborn}])
  # One that was made, mostly.
  defp terminal(state), do: range(1, max(state.made, 1) + 1)

  def precondition(state, {:call, _, :create, [made | _]}), do: made == state.made

  def precondition(state, {:call, _, op, [asked | _]}) when op in [:wait, :kill, :release],
    do: asked == state.asked

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :create, [_, session, kind, n]}) do
    made =
      for i <- 1..room(state, kind, n)//1, into: %{} do
        exit = if is_integer(kind), do: code(kind)
        {state.made + i, %{session: session, kind: kind, exit: exit, released: false}}
      end

    %{state | made: state.made + map_size(made), terminals: Map.merge(state.terminals, made)}
  end

  def next_state(state, _result, {:call, _, :wait, [ask, session, n]}) do
    state = %{state | asked: ask + 1}

    case known(state, session, n) do
      %{exit: nil} -> put_in(state.waits[ask], n)
      _ -> state
    end
  end

  def next_state(state, _result, {:call, _, op, [ask, session, n]})
      when op in [:kill, :release] do
    state = %{state | asked: ask + 1}

    if known(state, session, n) do
      state = ended(state, [n])
      if op == :release, do: put_in(state.terminals[n].released, true), else: state
    else
      state
    end
  end

  def next_state(state, _result, {:call, _, :end_turn, []}),
    do: ended(state, Map.keys(state.terminals))

  def next_state(state, _result, {:call, _, :restart, [_how]}),
    do: %{state | terminals: %{}, waits: %{}}

  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, _, :create, [_, _, kind, n]}, results) do
    room = room(state, kind, n)
    {made, refused} = Enum.split(results, room)
    unreleased = count(state, &(not &1.released)) + room

    Enum.all?(made, &(&1 == :ok)) and
      Enum.all?(refused, fn {:error, message} ->
        message =~ if(unreleased >= @unreleased, do: "64 unreleased", else: "16 concurrent")
      end)
  end

  def postcondition(state, {:call, _, :output, [session, n]}, result) do
    case known(state, session, n) do
      nil -> result == :unknown
      %{exit: nil} -> match?({:ok, %{"truncated" => false}}, result) and running?(result)
      %{exit: exit} -> match?({:ok, %{"exitStatus" => ^exit}}, result)
    end
  end

  def postcondition(state, {:call, _, :wait, [ask, session, n]}, {result, answers}) do
    case known(state, session, n) do
      nil -> result == :unknown and answers == []
      %{exit: nil} -> result == :ok and answers == []
      %{exit: exit} -> result == :ok and answers == [{ask, exit}]
    end
  end

  def postcondition(state, {:call, _, op, [ask, session, n]}, {result, answers, left})
      when op in [:kill, :release] do
    if known(state, session, n),
      do:
        result == :ok and left == [] and
          Enum.sort(answers) == Enum.sort([own_answer(state, op, ask, n) | waited(state, [n])]),
      else: result == :unknown and answers == []
  end

  def postcondition(state, {:call, _, :end_turn, []}, {answers, left}),
    do: left == [] and Enum.sort(answers) == waited(state, Map.keys(state.terminals))

  # What a crash leaves waiting is the runtime's to answer (`ClientAccess.gone/1`).
  def postcondition(state, {:call, _, :restart, [how]}, {answers, left}) do
    expected = if how == :stop, do: waited(state, Map.keys(state.terminals)), else: []
    left == [] and Enum.sort(answers) == expected
  end

  # Killing, the case waits for the command too, to know when it has ended.
  defp own_answer(state, :kill, ask, n), do: {ask, exit_of(state.terminals[n])}
  defp own_answer(_state, :release, ask, _n), do: {ask, %{}}

  defp waited(state, ended) do
    for {ask, n} <- Enum.sort(state.waits), n in ended, do: {ask, exit_of(state.terminals[n])}
  end

  # How a command that is stopped ends.
  defp exit_of(%{exit: nil, kind: :stubborn}), do: %{"exitCode" => nil, "signal" => "SIGKILL"}
  defp exit_of(%{exit: nil}), do: %{"exitCode" => nil, "signal" => "SIGTERM"}
  defp exit_of(%{exit: exit}), do: exit

  defp code(code), do: %{"exitCode" => code, "signal" => nil}

  defp ended(state, numbers) do
    terminals =
      Map.new(state.terminals, fn {n, terminal} ->
        {n, if(n in numbers, do: %{terminal | exit: exit_of(terminal)}, else: terminal)}
      end)

    waits = Map.reject(state.waits, fn {_, n} -> n in numbers end)
    %{state | terminals: terminals, waits: waits}
  end

  # How many of `n` commands start.
  defp room(state, kind, n) do
    live = @live - count(state, &(&1.exit == nil))
    # Each that ends by itself has ended before the next is made.
    live = if is_integer(kind) and live > 0, do: n, else: live
    Enum.min([n, live, @unreleased - count(state, &(not &1.released))])
  end

  defp count(state, fun), do: Enum.count(state.terminals, fn {_, t} -> fun.(t) end)

  defp known(state, session, n) do
    case state.terminals do
      %{^n => %{session: ^session, released: false} = terminal} -> terminal
      _ -> nil
    end
  end

  defp running?({:ok, answer}), do: not Map.has_key?(answer, "exitStatus")

  # --- commands -------------------------------------------------------------------

  # The case's own state, in the process dictionary: the terminals' process, and by number
  # the id of each terminal and the OS processes it started.
  def create(made, session, kind, n) do
    {results, _} =
      Enum.map_reduce(1..n, made, fn _, made ->
        case Terminals.create(pid(), session, spec(kind)) do
          {:ok, id} ->
            os_pids = started()
            Process.put({:terminal, made + 1}, {id, os_pids})
            if is_integer(kind), do: wait_for(session, id)
            {:ok, made + 1}

          error ->
            {error, made}
        end
      end)

    results
  end

  defp spec(kind) do
    script =
      case kind do
        code when is_integer(code) -> "echo $$ > pids; exit #{code}"
        :runs -> "echo $$ > pids; exec sleep 600"
        :child -> "sleep 600 & echo $$ $! > pids; wait"
        :stubborn -> "trap '' TERM; echo $$ > pids; while :; do sleep 600; done"
      end

    %{command: "sh", args: ["-c", script], cwd: Process.get(:dir), env: []}
  end

  # What the command wrote to the pipe `pids`, which it waits at until this reads it.
  defp started do
    {text, 0} = System.cmd("cat", [Path.join(Process.get(:dir), "pids")])
    text |> String.split() |> Enum.map(&String.to_integer/1)
  end

  defp wait_for(session, id) do
    ref = make_ref()
    :ok = Terminals.wait(pid(), session, id, ref)
    answer(ref)
  end

  defp answer(request) do
    pid = pid()

    receive do
      {:client_terminals, ^pid, {:answer, ^request, result}} -> {request, result}
    after
      10_000 -> raise "#{inspect(request)} was not answered"
    end
  end

  def output(session, n), do: Terminals.output(pid(), session, id(n))

  def wait(ask, session, n) do
    result = Terminals.wait(pid(), session, id(n), ask)
    {result, answers()}
  end

  def kill(ask, session, n) do
    case Terminals.kill(pid(), session, id(n)) do
      :ok ->
        :ok = Terminals.wait(pid(), session, id(n), ask)
        own = answer(ask)
        {:ok, [own | answers()], []}

      result ->
        {result, answers(), []}
    end
  end

  def release(ask, session, n) do
    case Terminals.release(pid(), session, id(n), ask) do
      :ok ->
        own = answer(ask)
        {:ok, [own | answers()], left([n])}

      result ->
        {result, answers(), []}
    end
  end

  def end_turn do
    :ok = Terminals.end_all(pid())
    {answers(), left(made())}
  end

  def restart(how) do
    old = pid()

    if how == :stop do
      :ok = Terminals.stop(old)
    else
      # The guards end the commands once it is gone.
      guards = for {_, %{guard: guard}} <- :sys.get_state(old).terminals, guard != nil, do: guard
      monitors = for guard <- guards, do: Process.monitor(guard)
      Process.unlink(old)
      Process.exit(old, :kill)

      for ref <- monitors do
        receive do
          {:DOWN, ^ref, :process, _, _} -> :ok
        after
          10_000 -> raise "a guard outlived the terminals"
        end
      end
    end

    answers = answers()
    left = left(made())
    for n <- made(), do: Process.delete({:terminal, n})
    start_terminals()
    {answers, left}
  end

  # Answers given so far that no command took, the ones of this process's terminals.
  defp answers do
    # Every answer sent before this call is in the mailbox once it returns.
    if Process.alive?(pid()), do: Terminals.show(pid(), "none")
    drain(pid())
  end

  defp drain(pid) do
    receive do
      {:client_terminals, ^pid, {:answer, request, result}} -> [{request, result} | drain(pid)]
    after
      0 -> []
    end
  end

  defp left(numbers) do
    for n <- numbers,
        {_, os_pids} <- [Process.get({:terminal, n})],
        os_pid <- os_pids,
        Exile.Process.Nif.nif_is_os_pid_alive(os_pid),
        do: {n, os_pid}
  end

  defp made, do: for({{:terminal, n}, _} <- Process.get(), do: n)

  defp id(n) do
    case Process.get({:terminal, n}) do
      {id, _} -> id
      nil -> "none"
    end
  end

  defp pid, do: Process.get(:terminals)

  defp start_case do
    dir = HalC2.Prop.scratch_home("acp-terminals")
    {_, 0} = System.cmd("mkfifo", [Path.join(dir, "pids")])
    Process.put(:dir, dir)
    start_terminals()
  end

  defp start_terminals do
    {:ok, pid} = Terminals.start_link(thread_id: "acp-terminals-prop")
    Process.put(:terminals, pid)
  end

  # The session's end: what is wrong with it, nothing if all is well.
  defp finish(state) do
    {answers, left} = restart(:stop)
    if Enum.sort(answers) == waited(state, Map.keys(state.terminals)), do: left, else: answers
  end

  defp end_case do
    Terminals.stop(pid())
    for n <- made(), do: Process.delete({:terminal, n})
    HalC2.Prop.stop_services()
  end
end
