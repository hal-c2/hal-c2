defmodule HalC2.SkillScansPropTest do
  @moduledoc """
  The skill scans composers share (`HalC2.SkillScans`), asked for at any moment and
  ended in any way:

  - at most one scan of a folder runs, and everyone who asks while it does gets what it
    ends with, a crash included;
  - a caller that goes away ends no scan for the others;
  - nothing is kept once a scan ends, so the next caller scans again.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.SkillScans

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @folders ~w(/api /web)

  property "every caller gets the one running scan's answer",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        for folder <- @folders, do: Process.delete({:scanning, folder})
        HalC2.Prop.start_services([SkillScans])
        {history, state, result} = run_commands(__MODULE__, cmds)
        HalC2.Prop.stop_services()

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
      end
    end
  end

  # --- the calls --------------------------------------------------------------------

  # A caller asks from a process of its own and passes its answer on under its number.
  # The scan it brings tells the test it started and waits to be ended.
  def ask(folder, caller) do
    test = self()

    scan = fn ->
      server = Process.monitor(SkillScans)
      send(test, {:scanning, folder, self(), caller})

      receive do
        {:done, result} -> result
        :crash -> raise "crashed"
        {:DOWN, ^server, _, _, _} -> exit(:normal)
      end
    end

    pid =
      spawn(fn ->
        request = :gen_server.send_request(SkillScans, {:run, folder, scan})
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

  # Ends the scan of `folder` as `how` says: whose scan it was and what `callers` got.
  def finish(folder, how, callers) do
    {pid, starter} =
      receive do
        {:scanning, ^folder, pid, starter} -> {pid, starter}
      after
        5_000 -> raise "no scan of #{folder} runs"
      end

    case how do
      :crash -> send(pid, :crash)
      result -> send(pid, {:done, result})
    end

    answers =
      for caller <- callers do
        receive do
          {:answered, ^caller, result} -> result
        after
          5_000 -> :no_answer
        end
      end

    # With every caller gone there is no answer to tell that the server took the end.
    HalC2.Test.StateWait.until(SkillScans, &(not is_map_key(&1, folder)), 5_000)
    {starter, answers, held()}
  end

  def leave(caller) do
    pid = Process.get({:caller, caller})
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    receive(do: ({:DOWN, ^ref, :process, _, _} -> :ok))
    held()
  end

  # The folders the server holds a scan of. A scan tells of itself as it starts, so one
  # more than the folders held would be a second scan of a folder.
  defp held, do: :sys.get_state(SkillScans) |> Map.keys() |> Enum.sort()

  # --- model ------------------------------------------------------------------------

  # scans: folder => {who started it, who waits}; next: the next caller's number.
  def initial_state, do: %{scans: %{}, next: 0, gone: []}

  def command(state) do
    waiting = present(state, Enum.flat_map(state.scans, fn {_, {_, callers}} -> callers end))

    frequency(
      [{5, {:call, __MODULE__, :ask, [elements(@folders), state.next]}}] ++
        for(
          {folder, {_, callers}} <- state.scans,
          do:
            {2,
             {:call, __MODULE__, :finish,
              [
                folder,
                oneof([:ok, {:error, "no"}, :crash]),
                present(state, callers)
              ]}}
        ) ++
        if(waiting == [], do: [], else: [{2, {:call, __MODULE__, :leave, [elements(waiting)]}}])
    )
  end

  def precondition(state, {:call, _, :ask, [_, caller]}), do: caller == state.next

  def precondition(state, {:call, _, :finish, [folder, _, callers]}) do
    case state.scans[folder] do
      {_, all} -> callers == present(state, all)
      nil -> false
    end
  end

  def precondition(state, {:call, _, :leave, [caller]}),
    do:
      caller not in state.gone and
        Enum.any?(state.scans, fn {_, {_, callers}} -> caller in callers end)

  def next_state(state, _result, {:call, _, :ask, [folder, caller]}) do
    scans =
      Map.update(state.scans, folder, {caller, [caller]}, fn {starter, callers} ->
        {starter, callers ++ [caller]}
      end)

    %{state | scans: scans, next: state.next + 1}
  end

  def next_state(state, _result, {:call, _, :finish, [folder, _, _]}),
    do: %{state | scans: Map.delete(state.scans, folder)}

  def next_state(state, _result, {:call, _, :leave, [caller]}),
    do: %{state | gone: [caller | state.gone]}

  def postcondition(state, {:call, _, :finish, [folder, how, callers]} = call, result) do
    {starter, answers, held} = result
    {started_by, _} = state.scans[folder]

    starter == started_by and length(answers) == length(callers) and
      Enum.all?(answers, &answered?(how, &1)) and held == folders(next_state(state, nil, call))
  end

  def postcondition(state, call, held), do: held == folders(next_state(state, nil, call))

  defp answered?(:crash, answer), do: match?({:stopped, "the skill scan stopped:" <> _}, answer)
  defp answered?(result, answer), do: answer == result

  defp folders(state), do: state.scans |> Map.keys() |> Enum.sort()

  defp present(state, callers), do: callers -- state.gone
end
