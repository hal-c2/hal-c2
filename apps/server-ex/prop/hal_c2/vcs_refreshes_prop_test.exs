defmodule HalC2.VcsRefreshesPropTest do
  @moduledoc """
  The reads of `vcs.refreshStatus` (`HalC2.Vcs.Refreshes`), asked for at any moment and
  ended in any way:

  - every caller still there is answered once, by a read that began after it asked, with
    what that read ended with, a crash or a kill included;
  - at most one read of a checkout runs and at most one waits behind it, however many
    ask, and another checkout's reads never wait;
  - a caller that goes away ends no read for the others;
  - nothing is held for a checkout no read runs for.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Vcs.Refreshes

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @checkouts ~w(/shop /shop-worktree /notes)

  property "a refresh is answered by a read that began after it, one running and one waiting",
    numtests: HalC2.Prop.numtests(200),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            for name <- @checkouts, do: Process.delete({:reading, name})
            test = self()
            HalC2.Prop.start_services([{Refreshes, read: read(test)}])
            # The receipt that the server saw a read end, whoever was left to answer.
            :ok = :sys.install(Refreshes, {:ends, &__MODULE__.ended/3, test})
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # A read tells the test it started, and runs until the test ends it (or the server is
  # gone, at the end of a case).
  defp read(test) do
    fn cwd ->
      server = Process.monitor(Refreshes)
      send(test, {:reading, cwd, self()})

      receive do
        {:done, result} -> result
        :crash -> raise "crashed"
        {:DOWN, ^server, _, _, _} -> exit(:normal)
      after
        600_000 -> :never_finished
      end
    end
  end

  def ended(test, {:in, {:DOWN, _, :process, _, _}}, _name) do
    send(test, :read_ended)
    test
  end

  def ended(test, _event, _name), do: test

  # --- the calls --------------------------------------------------------------------

  # A caller asks from a process of its own, and passes its answer on under its name.
  def ask(cwd, caller) do
    test = self()

    pid =
      spawn(fn ->
        request = :gen_server.send_request(Refreshes, {:read, cwd})
        send(test, {:asked, caller})

        case :gen_server.receive_response(request, 600_000) do
          {:reply, result} -> send(test, {:answered, caller, result})
          _gone -> :ok
        end
      end)

    Process.put({:caller, caller}, pid)
    receive(do: ({:asked, ^caller} -> :ok))
    held()
  end

  # Ends the running read of `cwd` as `how` says; the answers its `callers` got.
  def finish(cwd, how, callers) do
    reading = reading(cwd)

    case how do
      :crash -> send(reading, :crash)
      :kill -> Process.exit(reading, :kill)
      result -> send(reading, {:done, result})
    end

    answers =
      for caller <- callers do
        receive do
          {:answered, ^caller, result} -> result
        after
          5_000 -> :no_answer
        end
      end

    receive(do: (:read_ended -> :ok))
    {answers, held()}
  end

  def leave(caller) do
    pid = Process.get({:caller, caller})
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    receive(do: ({:DOWN, ^ref, :process, _, _} -> :ok))
    held()
  end

  defp reading(cwd) do
    receive do
      {:reading, ^cwd, pid} -> pid
    after
      5_000 -> raise "no read of #{cwd} runs"
    end
  end

  # What the server holds, by checkout, the callers answered that no `finish/3` ended the
  # read of, and the checkouts a second read began of while one ran.
  defp held do
    held = :sys.get_state(Refreshes).reads |> Map.keys() |> Enum.sort()
    {:messages, messages} = Process.info(self(), :messages)
    answered = for {:answered, caller, _} <- messages, do: caller
    begun = for {:reading, cwd, _} <- messages, do: cwd
    {held, answered, begun -- Enum.uniq(begun)}
  end

  # --- model ------------------------------------------------------------------------

  # reads: checkout => {callers of the running read, callers of the next, whether a next
  # was asked for}; next: the next caller's number; gone: callers that left.
  def initial_state, do: %{reads: %{}, next: 0, gone: []}

  def command(state) do
    running = Map.keys(state.reads)

    waiting =
      present(state, Enum.flat_map(state.reads, fn {_, {now, next, _}} -> now ++ next end))

    frequency(
      [{6, {:call, __MODULE__, :ask, [elements(@checkouts), state.next]}}] ++
        for(
          cwd <- running,
          {now, _, _} = state.reads[cwd],
          do:
            {2,
             {:call, __MODULE__, :finish,
              [
                cwd,
                oneof([{:ok, state.next}, {:error, "no"}, :crash, :kill]),
                present(state, now)
              ]}}
        ) ++
        if(waiting == [], do: [], else: [{2, {:call, __MODULE__, :leave, [elements(waiting)]}}])
    )
  end

  def precondition(state, {:call, _, :ask, [_, caller]}), do: caller == state.next

  def precondition(state, {:call, _, :finish, [cwd, _, callers]}) do
    case state.reads[cwd] do
      {now, _, _} -> callers == present(state, now)
      nil -> false
    end
  end

  def precondition(state, {:call, _, :leave, [caller]}),
    do:
      caller not in state.gone and
        Enum.any?(state.reads, fn {_, {now, next, _}} -> caller in (now ++ next) end)

  # The read that answers a caller is settled as it asks: the one it starts, or the one
  # after the read that runs, which began before.
  def next_state(state, _result, {:call, _, :ask, [cwd, caller]}) do
    reads =
      Map.update(state.reads, cwd, {[caller], [], false}, fn {now, next, _} ->
        {now, next ++ [caller], true}
      end)

    %{state | reads: reads, next: state.next + 1}
  end

  def next_state(state, _result, {:call, _, :finish, [cwd, _, _]}) do
    case state.reads[cwd] do
      {_now, next, true} -> %{state | reads: Map.put(state.reads, cwd, {next, [], false})}
      {_now, [], false} -> %{state | reads: Map.delete(state.reads, cwd)}
    end
  end

  def next_state(state, _result, {:call, _, :leave, [caller]}),
    do: %{state | gone: [caller | state.gone]}

  def postcondition(state, {:call, _, :finish, [_, how, callers]} = call, {answers, held}) do
    Enum.all?(answers, &answered?(how, &1)) and length(answers) == length(callers) and
      held?(next_state(state, nil, call), held)
  end

  def postcondition(state, call, held), do: held?(next_state(state, nil, call), held)

  defp answered?(:crash, answer), do: answer == {:stopped, "the status read failed: crashed"}
  defp answered?(:kill, answer), do: answer == {:stopped, "the status read stopped: :killed"}
  defp answered?(result, answer), do: answer == result

  # Held exactly while a read runs, and nobody else answered (by a read begun before).
  defp held?(state, {held, answered, twice}),
    do: held == Enum.sort(Map.keys(state.reads)) and answered == [] and twice == []

  defp present(state, callers), do: callers -- state.gone
end
