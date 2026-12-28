defmodule HalC2.DirectorySizesPropTest do
  @moduledoc """
  `HalC2.DirectorySizes` against a model of clients that ask for what three threads keep on
  disk, two of them in one worktree, while directories are measured, fail to be, or hang,
  time passes and the service restarts. What measures a directory is a stand-in that waits
  for the case to answer. The model checks:

  - an answer never waits: it has the sizes found by then, and says whether any it leaves
    out or found long ago is being measured;
  - directories are measured one at a time, in the order they were asked for, once however
    many ask, and again only after five minutes or ten times what it took;
  - one that could not be measured has no size, and the total is there only when all are
    known;
  - the time limit of a measurement that has ended does not end the one after it.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.DirectorySizes

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @minute 60_000
  @threads %{"t" => ["a"], "u" => ["a", "u-tmp"], "v" => ["b"]}
  @table __MODULE__

  property "what threads keep is measured once for all who ask, and nobody waits for it",
    numtests: HalC2.Prop.numtests(150),
    max_size: 60 do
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
    home = HalC2.Prop.scratch_home("directory-sizes")
    :ets.new(@table, [:named_table, :public])
    :ets.insert(@table, [{:now, 0}, {:home, home}])
    HalC2.Prop.put_env(:directory_clock, {:ets, :lookup_element, [@table, :now, 2]})
    HalC2.Prop.put_env(:directory_measure, {__MODULE__, :measure, [self()]})

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Settings,
      DirectorySizes
    ])

    listen()

    for {id, [worktree | _]} <- @threads do
      File.mkdir_p!(path(worktree))
      fields = %{"id" => id, "worktreePath" => path(worktree)}
      {:ok, _} = HalC2.Streams.commit(id, :thread, [{"thread", id, %{"s" => fields}}])
      :ok = HalC2.Streams.flush_shell(id)
    end

    File.mkdir_p!(path("u-tmp"))
    :ok = GenServer.call(HalC2.Shell, :sync)
  end

  defp end_case do
    HalC2.Prop.stop_services()
    :ets.delete(@table)
    flush()
  end

  defp path("u-tmp"), do: HalC2.Scratch.thread_dir("u")
  defp path(name), do: Path.join([:ets.lookup_element(@table, :home, 2), "trees", name])

  # --- model ------------------------------------------------------------------

  # now: ms. known: by directory `{bytes | nil, when, how long it took}`. queue: directories
  # to measure. looking: the one being measured, and since when.
  def initial_state, do: %{now: 0, known: %{}, queue: [], looking: nil}

  def command(state) do
    frequency([
      {6, {:call, __MODULE__, :read, [oneof(Map.keys(@threads))]}},
      {if(state.looking, do: 5, else: 0), {:call, __MODULE__, :measured, [answer()]}},
      {if(state.looking, do: 1, else: 0), {:call, __MODULE__, :give_up, []}},
      {1, {:call, __MODULE__, :late_give_up, []}},
      {4, {:call, __MODULE__, :pass, [oneof([1, 2, 4, 5, 10, 40, 400])]}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  defp answer, do: frequency([{5, integer(0, 9)}, {1, nil}, {1, :crash}])

  def precondition(state, {:call, _, name, _}) when name in [:measured, :give_up],
    do: state.looking != nil

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :read, [thread]}), do: asked(state, thread)

  def next_state(state, _result, {:call, _, :measured, [answer]}),
    do: found(state, if(is_integer(answer), do: answer))

  def next_state(state, _result, {:call, _, :give_up, []}), do: found(state, nil)

  def next_state(state, _result, {:call, _, :pass, [minutes]}),
    do: %{state | now: state.now + minutes * @minute}

  def next_state(state, _result, {:call, _, :restart, []}),
    do: %{initial_state() | now: state.now}

  def next_state(state, _result, _call), do: state

  defp asked(state, thread) do
    due = Enum.filter(@threads[thread], &(not under_way?(state, &1) and due?(state, &1)))
    next(%{state | queue: state.queue ++ due})
  end

  defp due?(state, directory) do
    case state.known[directory] do
      nil -> true
      {_, at, took} -> state.now - at >= max(5 * @minute, 10 * took)
    end
  end

  defp under_way?(state, directory),
    do: directory in state.queue or match?({^directory, _}, state.looking)

  defp found(%{looking: {directory, began}} = state, bytes) do
    known = Map.reject(state.known, fn {_, {_, at, _}} -> state.now - at > 360 * @minute end)
    known = Map.put(known, directory, {bytes, state.now, state.now - began})
    next(%{state | known: known, looking: nil})
  end

  defp next(%{looking: nil, queue: [directory | queue]} = state),
    do: %{state | looking: {directory, state.now}, queue: queue}

  defp next(state), do: state

  def postcondition(state, {:call, _, :read, [thread]}, answer) do
    state = asked(state, thread)
    known = for directory <- @threads[thread], do: state.known[directory]
    sizes = for found <- known, do: found && elem(found, 0)

    answer == %{
      directories: Enum.zip([@threads[thread], Enum.map(known, &(&1 != nil)), sizes]),
      measuring: Enum.any?(@threads[thread], &under_way?(state, &1)),
      total: if(nil not in sizes, do: Enum.sum(sizes))
    }
  end

  def postcondition(state, {:call, _, name, _}, measured) when name in [:measured, :give_up],
    do: measured == elem(state.looking, 0)

  def postcondition(_state, _call, result), do: result == :ok

  # --- commands ---------------------------------------------------------------

  def read(thread) do
    {:ok, answer} = DirectorySizes.read(%{"threadId" => thread})
    names = Map.new(["a", "b", "u-tmp"], &{path(&1), &1})

    %{
      directories:
        for(
          entry <- answer["directories"],
          do: {names[entry["path"]], is_map_key(entry, "measuredAt"), entry["sizeBytes"]}
        ),
      measuring: answer["measuring"],
      total: answer["totalBytes"]
    }
  end

  # The directory being measured, which is found to hold `answer`.
  def measured(answer) do
    {pid, name} = measuring()
    send(pid, {:answer, answer})

    receive do
      :ended -> :sys.get_state(DirectorySizes)
    after
      30_000 -> raise "the service did not hear of the end of a measurement"
    end

    name
  end

  # What its timer says of one that hangs.
  def give_up do
    {_pid, name} = measuring()
    %{looking: %{ref: ref}} = :sys.get_state(DirectorySizes)
    :ets.insert(@table, {{:ended, ref}})
    send(DirectorySizes, {:give_up, ref})
    :sys.get_state(DirectorySizes)
    name
  end

  # The timers of all that have ended.
  def late_give_up do
    for [ref] <- :ets.match(@table, {{:ended, :"$1"}}),
        do: send(DirectorySizes, {:give_up, ref})

    :sys.get_state(DirectorySizes)
    :ok
  end

  def pass(minutes) do
    :ets.update_counter(@table, :now, minutes * @minute)
    :ok
  end

  def restart do
    HalC2.Prop.restart_service(DirectorySizes)
    flush()
    listen()
  end

  @doc false
  def measure(runner, {_kind, _id, path}, _deadline) do
    send(runner, {:measuring, self(), path})

    receive do
      {:answer, :crash} -> exit(:crashed)
      {:answer, bytes} -> {bytes, nil}
    end
  end

  defp measuring do
    receive do
      {:measuring, pid, path} ->
        {pid, Enum.find(["a", "b", "u-tmp"], &(path(&1) == path))}
    after
      30_000 -> raise "nothing is being measured"
    end
  end

  # Tells the case when the service hears that a measurement ended.
  defp listen do
    runner = self()

    :sys.install(
      DirectorySizes,
      {fn
         told, {:in, {ref, _}}, _ when is_reference(ref) -> ended(told, runner, ref)
         told, {:in, {:DOWN, ref, _, _, _}}, _ -> ended(told, runner, ref)
         told, _event, _ -> told
       end, nil}
    )
  end

  defp ended(told, runner, ref) do
    :ets.insert(@table, {{:ended, ref}})
    send(runner, :ended)
    told
  end

  defp flush do
    receive do
      {:measuring, _, _} -> flush()
      :ended -> flush()
    after
      0 -> :ok
    end
  end
end
