defmodule HalC2.DrivesPropTest do
  @moduledoc """
  `HalC2.Drives` against a model of two threads that watch two drives, while the drives
  fill, recover, are unmounted or stop answering, the threads are archived or deleted, and
  the service or its store restarts. Each look at the drives has one ending for the wakes
  it sends: the engine takes them, refuses all ten tries, takes them as the MC stops, or
  is slow while something else happens. The model checks:

  - a thread is woken once a fall, and again only after the drive was a tenth above the
    limit; no thread is woken for another's watch, and none that is archived;
  - a wake that was dropped, or taken as the MC stopped, is sent at a later look as the
    same message, which the engine takes once;
  - a restart keeps each watch and whether its thread was told;
  - a deleted thread's watches go;
  - `df` is asked only for the drives threads watch, and for one that does not answer
    ever more seldom, while the others are read as always.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Drives
  alias HalC2.Orchestration.Wake
  alias HalC2.Test.FakeDf

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @gb 1_000_000_000
  @total 100
  @threads ["t", "u"]
  @mounts ["/a", "/b"]
  @table __MODULE__

  property "a thread is told once a fall, and the watches outlive all but their thread",
    numtests: HalC2.Prop.numtests(200),
    max_size: 120 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()
            {history, state, result} = run_commands(__MODULE__, cmds)
            end_case()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(Enum.map(cmds, &label/1))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp label({:set, _, {:call, _, :look, [ending]}}) when is_tuple(ending), do: {:look, :slow}
  defp label({:set, _, {:call, _, :look, [ending]}}), do: {:look, ending}
  defp label({:set, _, {:call, _, name, _}}), do: name
  defp label(_), do: :init

  defp start_case do
    home = HalC2.Prop.scratch_home("drives")
    :ets.new(@table, [:named_table, :public, :ordered_set])
    engine(:takes)

    drives = Map.new(@mounts, &{&1, {80 * @gb, @total * @gb}})
    for {key, value} <- FakeDf.start(drives), do: HalC2.Prop.put_env(key, value)
    HalC2.Prop.put_env(:drives_check_ms, false)
    HalC2.Prop.put_env(:wake_hook, {__MODULE__, :engine_takes, []})
    HalC2.Prop.put_env(:wake_pause, {__MODULE__, :no_pause, []})

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      Wake,
      Drives
    ])

    # The third is never deleted: an empty sidebar is one that has not been read.
    for id <- ["other" | @threads], do: commit(id, %{"id" => id})
  end

  defp end_case do
    HalC2.Prop.stop_services()
    :ets.delete(@table)
    :ets.delete(FakeDf)
  end

  # --- model ------------------------------------------------------------------

  # drives: GB free, or `:unmounted | :hung`. watches: `{thread, mount} => %{limit, told,
  # wake}`, `wake` whether a message for this fall has been made. rest: mounts that did not
  # answer, with how often in a row and how many looks they are left out of.
  def initial_state,
    do: %{
      drives: Map.new(@mounts, &{&1, 80}),
      watches: %{},
      rest: %{},
      away: [],
      deleted: []
    }

  def command(state) do
    frequency([
      {4, {:call, __MODULE__, :watch, [oneof(@threads), mount(), limit()]}},
      {1, {:call, __MODULE__, :unwatch, [oneof(@threads), mount()]}},
      {8, let(m <- mount(state), do: {:call, __MODULE__, :drive, [m, space(state, m)]})},
      {12, {:call, __MODULE__, :look, [ending()]}},
      {1, {:call, __MODULE__, :archive, [oneof(@threads)]}},
      {if(state.away == [], do: 1, else: 8), {:call, __MODULE__, :unarchive, [oneof(@threads)]}},
      {1, {:call, __MODULE__, :delete, ["u"]}},
      {1, {:call, __MODULE__, :restart, [oneof([Drives, HalC2.Store])]}}
    ])
  end

  # Mostly one, so that what happens to it adds up.
  defp mount, do: frequency([{3, "/a"}, {1, "/b"}])

  # Mostly one that is read, as nothing is told of another.
  defp mount(state) do
    read = for {{thread, mount}, _} <- state.watches, here?(state, thread), do: {6, mount}
    frequency([{1, mount()} | read])
  end

  # A tenth above 92 is more than the drive holds. All are even: an odd number of GB is
  # not a whole number of the blocks `df` counts in.
  defp limit, do: frequency([{2, 20}, {4, 40}, {2, 80}, {1, 92}])

  # Below a limit watched there, at it, just short of recovered, and recovered. One that
  # hangs or is gone mostly goes on to the other of the two.
  defp space(state, mount) do
    limits = for {{_, ^mount}, watch} <- state.watches, uniq: true, do: watch.limit

    now = state.drives[mount]
    turns = fn to -> if(is_integer(now), do: 1, else: if(now == to, do: 0, else: 12)) end

    frequency([
      {9,
       let limit <- oneof(if(limits == [], do: [40], else: limits)) do
         recovered = div(limit * 11, 10)
         oneof([10, limit - 2, limit, recovered - 2, recovered, recovered, 96])
       end},
      {turns.(:unmounted), :unmounted},
      {2 * turns.(:hung), :hung}
    ])
  end

  defp ending do
    frequency([
      {5, :taken},
      {2, :refused},
      {2, :stopped},
      {1, {:look, []}},
      {1, {:watch, [oneof(@threads), mount(), limit()]}},
      {1, {:unwatch, [oneof(@threads), mount()]}}
    ])
  end

  def precondition(state, {:call, _, :archive, [thread]}), do: here?(state, thread)

  def precondition(state, {:call, _, :unarchive, [thread]}),
    do: thread in state.away and thread not in state.deleted

  def precondition(state, {:call, _, :delete, [thread]}), do: thread not in state.deleted

  # Only a thread at work can ask: the tool sees to it.
  def precondition(state, {:call, _, :watch, [thread, _, _]}), do: here?(state, thread)

  def precondition(state, {:call, _, :look, [{:watch, [thread, _, _]}]}),
    do: here?(state, thread)

  def precondition(_state, _call), do: true

  defp here?(state, thread), do: thread not in state.away and thread not in state.deleted

  def next_state(state, _result, {:call, _, name, args}), do: changed(state, name, args)

  defp changed(state, :drive, [mount, space]), do: put_in(state.drives[mount], space)
  defp changed(state, :archive, [thread]), do: %{state | away: [thread | state.away]}
  defp changed(state, :unarchive, [thread]), do: %{state | away: List.delete(state.away, thread)}
  defp changed(state, :delete, [thread]), do: %{state | deleted: [thread | state.deleted]}
  # What a mount owes is not kept: after a restart each is asked again.
  defp changed(state, :restart, [Drives]), do: %{state | rest: %{}}
  defp changed(state, :restart, [HalC2.Store]), do: state

  defp changed(state, :watch, [thread, mount, limit]) do
    if watched?(state, mount, limit) do
      watch = %{limit: limit, told: state.drives[mount] < limit, wake: false}
      put_in(state.watches[{thread, mount}], watch)
    else
      state
    end
  end

  # By its mount, whether or not it answers.
  defp changed(state, :unwatch, [thread, mount]),
    do: %{state | watches: Map.delete(state.watches, {thread, mount})}

  defp changed(state, :look, [ending]) do
    {_asked, sent, looked} = looked(state)

    case ending do
      :taken -> told(looked, sent)
      :refused -> looked
      :stopped -> %{looked | rest: %{}}
      # A look while the wakes are on their way sends none of them again. Those of a watch
      # that was taken back or made anew meanwhile are nobody's.
      {:look, []} -> looked |> looked() |> elem(2) |> told(sent)
      {name, args} -> looked |> changed(name, args) |> told(sent)
    end
  end

  defp watched?(state, mount, limit),
    do: is_integer(state.drives[mount]) and limit * 11 <= @total * 10

  defp told(state, sent) do
    Enum.reduce(sent, state, fn {key, _, _}, state ->
      case state.watches[key] do
        %{wake: true} -> put_in(state.watches[key].told, true)
        _ -> state
      end
    end)
  end

  # `{the mounts df is asked for, the wakes sent as {watch, free, limit}, the state}`.
  defp looked(state) do
    mine = for {{thread, mount}, _} <- state.watches, here?(state, thread), uniq: true, do: mount
    rest = Map.take(state.rest, mine)
    {resting, asked} = Enum.split_with(mine, &match?({_, left} when left > 0, rest[&1]))
    rest = Enum.reduce(resting, rest, &Map.update!(&2, &1, fn {times, n} -> {times, n - 1} end))

    rest =
      for mount <- asked, reduce: rest do
        rest ->
          if state.drives[mount] == :hung do
            {times, _} = rest[mount] || {0, 0}
            Map.put(rest, mount, {times + 1, Enum.at([0, 1, 3, 7, 15, 31], times, 59)})
          else
            Map.delete(rest, mount)
          end
      end

    watches = Map.reject(state.watches, fn {{thread, _}, _} -> thread in state.deleted end)

    {watches, sent} =
      Enum.map_reduce(watches, [], fn {{thread, mount} = key, watch}, sent ->
        free = state.drives[mount]

        cond do
          not (is_integer(free) and mount in asked and here?(state, thread)) ->
            {{key, watch}, sent}

          free * 10 >= watch.limit * 11 ->
            {{key, %{watch | told: false, wake: false}}, sent}

          watch.told or free >= watch.limit ->
            {{key, watch}, sent}

          true ->
            {{key, %{watch | wake: true}}, [{key, free, watch.limit} | sent]}
        end
      end)

    {Enum.sort(asked), Enum.sort(sent), %{state | watches: Map.new(watches), rest: rest}}
  end

  def postcondition(state, {:call, _, :watch, [_, mount, limit]}, result),
    do: match?({:ok, _}, result) == watched?(state, mount, limit)

  def postcondition(state, {:call, _, :look, [ending]}, seen) do
    {asked, sent, looked} = looked(state)
    # The second look of `{:look, []}` reads the drives too.
    asked =
      if ending == {:look, []}, do: Enum.sort(asked ++ elem(looked(looked), 0)), else: asked

    # What a dropped wake or a stop left is the fall's own message, and no fall has two.
    before = for {key, %{wake: true}} <- state.watches, do: key

    seen.asked == asked and seen.wakes == sent and
      Enum.sort(seen.again) == Enum.filter(Enum.map(sent, &elem(&1, 0)), &(&1 in before)) and
      seen.tries == if(ending == :refused, do: List.duplicate(10, length(sent)), else: once(sent)) and
      seen.limits == limits(changed(state, :look, [ending]))
  end

  def postcondition(_state, _call, result), do: result == :ok

  defp once(sent), do: List.duplicate(1, length(sent))

  # A thread that is away keeps its watches, and a deleted one loses them.
  defp limits(state) do
    for {{thread, mount}, watch} <- state.watches, into: %{}, do: {{thread, mount}, watch.limit}
  end

  # --- commands ---------------------------------------------------------------

  def watch(thread, mount, limit), do: Drives.watch(thread, mount <> "/in", limit * @gb)

  def unwatch(thread, mount) do
    if Drives.limits(thread)[mount], do: {:ok, ^mount} = Drives.unwatch(thread, mount)
    :ok
  end

  def drive(mount, space) do
    space = if is_integer(space), do: {space * @gb, @total * @gb}, else: space
    true = FakeDf.put(mount, space)
    :ok
  end

  def archive(thread), do: commit(thread, %{"archivedAt" => "2026-01-01T00:00:00.000Z"})
  def unarchive(thread), do: commit(thread, %{"archivedAt" => nil})
  def delete(thread), do: commit(thread, %{"deletedAt" => "2026-01-01T00:00:00.000Z"})
  def restart(service), do: HalC2.Prop.restart_service(service)

  # What one look asked for and sent, with `ending` for its wakes, and the watches after.
  def look(ending) do
    FakeDf.runs()
    :ets.match_delete(@table, {{:try, :_}, :_})

    engine(%{taken: :takes, refused: :refuses}[ending] || :holds)
    :ok = Drives.check()
    if ending == {:look, []}, do: :ok = Drives.check()
    asked = FakeDf.runs() |> List.flatten() |> Enum.sort()

    case ending do
      :stopped -> HalC2.Prop.restart_service(Drives, &go_on/0)
      {name, args} when name != :look -> apply(__MODULE__, name, args)
      _ -> :ok
    end

    go_on()
    # A wake says it was sent in a message, which a stop in the next step would lose.
    _ = :sys.get_state(Drives)
    Map.put(seen(), :asked, asked)
  end

  defp seen do
    tries =
      for {{:try, _}, {thread, message, text}} <- :ets.tab2list(@table),
          do: {thread, message, text}

    grouped = tries |> Enum.frequencies() |> Enum.sort()

    wakes =
      for {{thread, message, text}, count} <- grouped, do: {read(thread, text), message, count}

    again =
      for {{key, _, _}, message, _} <- wakes,
          :ets.member(@table, {:message, message}),
          do: key

    for {_, message, _} <- wakes, do: :ets.insert(@table, {{:message, message}, true})

    %{
      wakes: wakes |> Enum.map(&elem(&1, 0)) |> Enum.sort(),
      tries: Enum.map(wakes, &elem(&1, 2)),
      again: again,
      limits:
        for(
          thread <- @threads,
          {mount, limit} <- Drives.limits(thread),
          into: %{},
          do: {{thread, mount}, div(limit, @gb)}
        )
    }
  end

  # What a wake's text tells its thread, as the model has it.
  defp read(thread, text) do
    [_, mount, free, limit] =
      Regex.run(
        ~r/^The drive at (\S+) has (\d+) GB free of 100 GB, below the limit of (\d+) GB/,
        text
      )

    {{thread, mount}, String.to_integer(free), String.to_integer(limit)}
  end

  # --- the engine ---------------------------------------------------------------

  defp engine(does), do: :ets.insert(@table, {:engine, does})

  # Lets the wakes held on their way be taken, and returns once all have ended.
  defp go_on do
    if :ets.lookup(@table, :engine) == [engine: :holds] do
      engine(:takes)
      for pid <- Task.Supervisor.children(Wake), do: send(pid, :go_on)
    end

    :ok = Wake.drain()
    :ok
  end

  @doc false
  def no_pause(_attempt), do: 0

  @doc false
  def engine_takes(command) do
    try = {command["threadId"], command["messageId"], command["text"]}
    :ets.insert(@table, {{:try, System.unique_integer([:monotonic])}, try})

    case :ets.lookup(@table, :engine) do
      [engine: :takes] ->
        {:ok, :sent}

      [engine: :refuses] ->
        {:error, "not now"}

      [engine: :holds] ->
        receive do
          :go_on -> {:ok, :sent}
        after
          30_000 -> raise "nobody let the wake go on"
        end
    end
  end

  # The flushed row is the receipt that the sidebar has it.
  defp commit(id, fields) do
    {:ok, _} = HalC2.Streams.commit(id, :thread, [{"thread", id, %{"s" => fields}}])
    :ok = HalC2.Streams.flush_shell(id)
    GenServer.call(HalC2.Shell, :sync)
  end
end
