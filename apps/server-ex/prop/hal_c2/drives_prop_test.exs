defmodule HalC2.DrivesPropTest do
  @moduledoc """
  `HalC2.Drives` against a model of two threads that watch two drives, while the drives
  fill, recover, are unmounted or stop answering, the threads are archived or deleted, and
  the service or its store restarts. Looks are a minute apart, and each has one ending for
  the wakes it sends: the engine takes them, refuses all ten tries, takes them as the MC
  stops, or has them, or has refused them once, while something else happens: another look,
  a drive that changes before one, a watch made anew or stopped. The model checks:

  - a thread is woken once a fall, and again only after the drive was a tenth above the
    limit; no thread is woken for another's watch, and none that is archived;
  - a wake that was dropped, or taken as the MC stopped, is sent at a later look as the
    same message, which the engine takes once;
  - one that was refused is not tried again once its watch is gone or made anew, or its
    drive has recovered, and one the engine has stays sent;
  - a recovery counts while the wake is on its way too, and the next fall is told;
  - a watch made while a look reads its drive is not judged by what that look read;
  - a restart keeps each watch and whether its thread was told;
  - a deleted thread's watches go;
  - a look asks `df` only for the drives threads watch, and for one that does not answer
    ever more seldom, whether a look, a watch or a list asks, while the others are read as
    always;
  - clients are told of the drives below a limit when one falls below it or recovers, and
    after a restart, but not of each look, and what they then read is what was last read.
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
  @drive_bytes 100_000_000_000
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

  defp label({:set, _, {:call, _, :look, [{how, {name, _}}]}}), do: {:look, how, name}
  defp label({:set, _, {:call, _, :look, [ending]}}), do: {:look, ending}
  defp label({:set, _, {:call, _, name, _}}), do: name
  defp label(_), do: :init

  defp start_case do
    home = HalC2.Prop.scratch_home("drives")
    :ets.new(@table, [:named_table, :public, :ordered_set])
    engine(:takes)
    :ets.insert(@table, {:runner, self()})

    drives = Map.new(@mounts, &{&1, {80 * @gb, @total * @gb}})
    for {key, value} <- FakeDf.start(drives), do: HalC2.Prop.put_env(key, value)
    HalC2.Prop.put_env(:drives_df, {__MODULE__, :df, []})
    HalC2.Prop.put_env(:drives_check_ms, false)
    HalC2.Prop.put_env(:wake_hook, {__MODULE__, :engine_takes, []})
    HalC2.Prop.put_env(:wake_pause, {__MODULE__, :pause, []})

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Settings,
      Wake,
      Drives
    ])

    HalC2.Settings.watch(self())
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
  # wake}`, `wake` whether a message for this fall has been made. now: minutes. rest: mounts
  # that did not answer, with how often in a row and when they may be asked again. read: GB
  # free by mount as last read, low: what clients read, `{mount, free, limit}`, known: which
  # were low when they were last told, heard: whether that was since they last looked.
  def initial_state,
    do: %{
      drives: Map.new(@mounts, &{&1, 80}),
      watches: %{},
      now: 0,
      rest: %{},
      away: [],
      deleted: [],
      read: %{},
      low: [],
      known: nil,
      heard: false
    }

  def command(state) do
    frequency([
      {4, {:call, __MODULE__, :watch, [oneof(@threads), mount(), limit()]}},
      {1, {:call, __MODULE__, :unwatch, [oneof(@threads), mount()]}},
      {8, let(m <- mount(state), do: {:call, __MODULE__, :drive, [m, space(state, m)]})},
      {2, {:call, __MODULE__, :list, [oneof(@threads)]}},
      {8, {:call, __MODULE__, :clients, []}},
      {12, let(e <- ending(state), do: {:call, __MODULE__, :look, [e]})},
      {3,
       let m <- mount(state) do
         {:call, __MODULE__, :look_during, [m, space(state, m), oneof(@threads), limit()]}
       end},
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

  defp ending(state) do
    frequency([
      {5, :taken},
      {2, :refused},
      {2, :stopped},
      {4, {oneof([:held, :retry]), meanwhile(state)}}
    ])
  end

  defp meanwhile(state) do
    oneof([
      {:look, []},
      {:watch, [oneof(@threads), mount(state), limit()]},
      {:unwatch, [oneof(@threads), mount(state)]},
      let(m <- mount(state), do: {:drive, [m, oneof([96, space(state, m)])]})
    ])
  end

  def precondition(state, {:call, _, :archive, [thread]}), do: here?(state, thread)

  def precondition(state, {:call, _, :unarchive, [thread]}),
    do: thread in state.away and thread not in state.deleted

  def precondition(state, {:call, _, :delete, [thread]}), do: thread not in state.deleted

  # Only a thread at work can ask: the tool sees to it.
  def precondition(state, {:call, _, :watch, [thread, _, _]}), do: here?(state, thread)

  def precondition(state, {:call, _, :look, [{_, {:watch, [thread, _, _]}}]}),
    do: here?(state, thread)

  # The look reads the drive, and the watch finds one there.
  def precondition(state, {:call, _, :look_during, [mount, space, thread, _]}),
    do:
      here?(state, thread) and is_integer(space) and is_integer(state.drives[mount]) and
        mount in elem(looked(later(state)), 0)

  def precondition(_state, _call), do: true

  defp here?(state, thread), do: thread not in state.away and thread not in state.deleted

  def next_state(state, _result, {:call, _, name, args}), do: changed(state, name, args)

  defp changed(state, :drive, [mount, space]), do: put_in(state.drives[mount], space)
  defp changed(state, :archive, [thread]), do: %{state | away: [thread | state.away]}
  defp changed(state, :unarchive, [thread]), do: %{state | away: List.delete(state.away, thread)}
  defp changed(state, :delete, [thread]), do: %{state | deleted: [thread | state.deleted]}
  # What a mount owes is not kept: after a restart each is asked again.
  defp changed(state, :restart, [Drives]), do: restarted(state)
  defp changed(state, :restart, [HalC2.Store]), do: state

  defp changed(state, :watch, [thread, mount, limit]) do
    if watched?(state, mount, limit) do
      watch = %{limit: limit, told: state.drives[mount] < limit, wake: false}
      state = put_in(state.read[mount], state.drives[mount])
      put_in(state.watches[{thread, mount}], watch) |> asked([mount]) |> hear()
    else
      asked(state, [mount])
    end
  end

  # By its mount, whether or not it answers.
  defp changed(state, :unwatch, [thread, mount]) do
    if is_map_key(state.watches, {thread, mount}),
      do: hear(%{state | watches: Map.delete(state.watches, {thread, mount})}),
      else: state
  end

  defp changed(state, :clients, []), do: %{state | heard: false}

  defp changed(state, :list, [thread]), do: asked(state, watched(state, thread))
  defp changed(state, :look, [ending]), do: state |> look_model(ending) |> elem(3)
  defp changed(state, :look_during, args), do: state |> during_model(args) |> elem(1)

  defp restarted(state), do: %{state | rest: %{}, read: %{}, low: [], known: nil}

  # What clients read after a look or a change of the watches, and whether they are told.
  defp hear(state) do
    limits =
      for {{thread, mount}, watch} <- state.watches,
          watch.told or watch.wake,
          here?(state, thread) and is_map_key(state.read, mount),
          reduce: %{},
          do: (limits -> Map.update(limits, mount, watch.limit, &max(&1, watch.limit)))

    low = for {mount, limit} <- Enum.sort(limits), do: {mount, state.read[mount], limit}
    known = Enum.sort(limits)
    %{state | low: low, known: known, heard: state.heard or known != state.known}
  end

  # A look with its ending: `{the mounts df is asked for, the wakes sent, how often each is
  # tried, the state}`.
  defp look_model(state, ending) do
    {asked, sent, looked} = looked(later(state))

    case ending do
      :taken ->
        {asked, sent, tries(sent, 1), told(looked, sent)}

      :refused ->
        {asked, sent, tries(sent, 10), looked}

      :stopped ->
        {asked, sent, tries(sent, 1), restarted(looked)}

      {how, change} ->
        {more, new, changed} = meanwhile_model(looked, change, sent)
        sent = Enum.sort(sent ++ new)
        # One refused goes again only while it is its watch's own.
        again = &if(how == :retry and standing?(changed, &1), do: 2, else: 1)
        {Enum.sort(asked ++ more), sent, Enum.map(sent, again), told(changed, sent)}
    end
  end

  defp meanwhile_model(state, {:look, []}, sent), do: looked(later(state), sent)

  defp meanwhile_model(state, {:drive, args}, sent),
    do: state |> changed(:drive, args) |> later() |> looked(sent)

  defp meanwhile_model(state, {name, args}, _sent), do: {[], [], changed(state, name, args)}

  # The look read the drive before it changed, and judges no watch made since.
  defp during_model(state, [mount, space, thread, limit]) do
    now = put_in(later(state).drives[mount], space)
    key = if watched?(now, mount, limit), do: {thread, mount}
    {_asked, sent, looked} = looked(later(state), [], key)

    after_look =
      looked
      |> told(sent)
      |> changed(:drive, [mount, space])
      |> changed(:watch, [thread, mount, limit])

    # Clients hear of the watch first, and of the look after it.
    first = changed(now, :watch, [thread, mount, limit])
    {sent, hear(%{after_look | known: first.known, heard: first.heard})}
  end

  defp tries(sent, times), do: List.duplicate(times, length(sent))
  defp later(state), do: %{state | now: state.now + 1}

  defp watched?(state, mount, limit),
    do:
      is_integer(state.drives[mount]) and not resting?(state, mount) and
        limit * 11 <= @total * 10

  defp watched(state, thread), do: for({{^thread, mount}, _} <- state.watches, do: mount)

  defp resting?(state, mount), do: match?({_, until} when until > state.now, state.rest[mount])

  # After those of `mounts` that are not resting were asked for.
  defp asked(state, mounts) do
    rest =
      for mount <- mounts, not resting?(state, mount), reduce: state.rest do
        rest ->
          if state.drives[mount] == :hung do
            {times, _} = rest[mount] || {0, 0}
            wait = Enum.at([1, 2, 4, 8, 16, 32], times, 60)
            Map.put(rest, mount, {times + 1, state.now + wait})
          else
            Map.delete(rest, mount)
          end
      end

    %{state | rest: rest}
  end

  defp standing?(state, {key, _, _, _}), do: match?(%{wake: true}, state.watches[key])

  # The wake of a watch that is gone, made anew or recovered is nobody's.
  defp told(state, sent) do
    for {key, _, _, _} = wake <- sent, standing?(state, wake), reduce: state do
      state -> put_in(state.watches[key].told, true)
    end
  end

  # `{the mounts df is asked for, the wakes sent, the state}`, with the wakes `on_way` still
  # on theirs and the watch `fresh` not judged. A wake is `{watch, free, limit, again}`,
  # `again` whether it is one a dropped wake or a stop left, sent as the same message.
  defp looked(state, on_way \\ [], fresh \\ nil) do
    mine = for {{thread, mount}, _} <- state.watches, here?(state, thread), uniq: true, do: mount
    mine = Enum.reject(mine, &resting?(state, &1))
    on_way = Enum.map(on_way, &elem(&1, 0))
    watches = Map.reject(state.watches, fn {{thread, _}, _} -> thread in state.deleted end)

    {watches, sent} =
      Enum.map_reduce(watches, [], fn {{thread, mount} = key, watch}, sent ->
        free = state.drives[mount]

        cond do
          key == fresh or not (is_integer(free) and mount in mine and here?(state, thread)) ->
            {{key, watch}, sent}

          free * 10 >= watch.limit * 11 ->
            {{key, %{watch | told: false, wake: false}}, sent}

          watch.told or free >= watch.limit or key in on_way ->
            {{key, watch}, sent}

          true ->
            {{key, %{watch | wake: true}}, [{key, free, watch.limit, watch.wake} | sent]}
        end
      end)

    read = for mount <- mine, is_integer(state.drives[mount]), do: {mount, state.drives[mount]}
    state = asked(%{state | watches: Map.new(watches), read: Map.new(read)}, mine)
    {Enum.sort(mine), Enum.sort(sent), hear(state)}
  end

  def postcondition(state, {:call, _, :watch, [_, mount, limit]}, result),
    do: result == {watched?(state, mount, limit), not resting?(state, mount)}

  def postcondition(state, {:call, _, :list, [thread]}, {drives, silent, asked}) do
    mounts = Enum.sort(watched(state, thread))
    {resting, read} = Enum.split_with(mounts, &resting?(state, &1))
    {there, not_there} = Enum.split_with(read, &is_integer(state.drives[&1]))

    asked == read and drives == Enum.map(there, &{&1, state.drives[&1]}) and
      silent == Enum.sort(resting ++ not_there)
  end

  def postcondition(state, {:call, _, :look, [ending]}, seen) do
    {asked, sent, tries, after_look} = look_model(state, ending)
    seen.asked == asked and seen.tries == tries and told?(seen, sent, after_look)
  end

  def postcondition(state, {:call, _, :look_during, args}, seen) do
    {sent, after_look} = during_model(state, args)
    seen.tries == tries(sent, 1) and told?(seen, sent, after_look)
  end

  def postcondition(state, {:call, _, :clients, []}, result),
    do: result == {state.low, state.heard}

  def postcondition(_state, _call, result), do: result == :ok

  defp told?(seen, sent, after_look),
    do: seen.wakes == sent and seen.limits == limits(after_look)

  # A thread that is away keeps its watches, and a deleted one loses them.
  defp limits(state) do
    for {{thread, mount}, watch} <- state.watches, into: %{}, do: {{thread, mount}, watch.limit}
  end

  # --- commands ---------------------------------------------------------------

  # Whether it is watched now, and whether `df` was asked.
  def watch(thread, mount, limit) do
    FakeDf.runs()
    watched = match?({:ok, _}, Drives.watch(thread, mount <> "/in", limit * @gb))
    {watched, FakeDf.runs() != []}
  end

  # The drives there, the mounts that did not answer, and those `df` was asked for.
  def list(thread) do
    FakeDf.runs()
    {drives, silent, _limits} = Drives.list(thread)

    {for(drive <- drives, do: {drive.mount, div(drive.free, @gb)}), silent,
     Enum.filter(asked(), &(&1 in @mounts))}
  end

  # The low drives as clients read them, and whether they were told to since they last did.
  def clients do
    :sys.get_state(HalC2.Settings)

    low =
      for %{"mount" => mount, "totalBytes" => @drive_bytes} = drive <- Drives.low(),
          do: {mount, div(drive["freeBytes"], @gb), div(drive["limitBytes"], @gb)}

    {low, told?(false)}
  end

  defp told?(told) do
    receive do
      {:hal_c2_discovered, _mc} -> told?(true)
    after
      0 -> told
    end
  end

  defp asked, do: FakeDf.runs() |> List.flatten() |> Enum.sort()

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
    begin()
    engine(does(ending))
    check()
    held = held([])
    asked = asked()

    case ending do
      {_, {:look, []}} ->
        check()

      {_, {:drive, args}} ->
        apply(__MODULE__, :drive, args)
        check()

      {_, {name, args}} ->
        apply(__MODULE__, name, args)
        # What a watch asks for is not the look's.
        FakeDf.runs()

      :stopped ->
        HalC2.Prop.restart_service(Drives, fn -> go_on(held) end)

      _ ->
        :ok
    end

    more = asked()
    go_on(held(held))
    Map.put(seen(), :asked, Enum.sort(asked ++ more))
  end

  defp does(:taken), do: :takes
  defp does(:refused), do: :refuses
  defp does({:retry, _}), do: :refuses_once
  defp does(_), do: :holds

  # A look that has read the drive at `mount` as it changes and `thread` watches it.
  def look_during(mount, space, thread, limit) do
    begin()
    :ets.insert(@table, {:hold_df, mount})
    looking = Task.async(&check/0)

    df =
      receive do
        {:read, df} -> df
      after
        30_000 -> raise "the drive was not read"
      end

    drive(mount, space)
    watch(thread, mount, limit)
    send(df, :go_on)
    :ok = Task.await(looking, 30_000)
    go_on([])
    seen()
  end

  defp begin do
    FakeDf.runs()
    :ets.match_delete(@table, {{:try, :_}, :_})
    engine(:takes)
  end

  defp check do
    FakeDf.pass(1)
    :ok = Drives.check()
  end

  defp seen do
    tries =
      for {{:try, _}, {thread, message, text}} <- :ets.tab2list(@table),
          do: {thread, message, text}

    grouped = tries |> Enum.frequencies() |> Enum.sort()

    wakes =
      for {{thread, message, text}, count} <- grouped do
        {key, free, limit} = read(thread, text)
        # It is new to the table the first time only.
        {{key, free, limit, not :ets.insert_new(@table, {{:message, message}, true})}, count}
      end

    {wakes, tries} = wakes |> Enum.sort() |> Enum.unzip()

    %{
      wakes: wakes,
      tries: tries,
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

  # The wakes on their way once each is held, `held` those that were before. None is while
  # the engine takes or refuses all.
  defp held(held) do
    if :ets.lookup_element(@table, :engine, 2) in [:holds, :refuses_once] do
      for pid <- Task.Supervisor.children(Wake), pid not in held do
        receive do
          {:held, ^pid} -> pid
        after
          30_000 -> raise "a wake was not tried"
        end
      end ++ held
    else
      []
    end
  end

  # Lets the wakes `held` be taken, and returns once all have ended and `Drives` has heard.
  defp go_on(held) do
    if held != [], do: engine(:takes)
    for pid <- held, do: send(pid, :go_on)
    :ok = Wake.drain()
    # A wake says it was sent in a message, which a stop in the next step would lose.
    if Process.whereis(Drives), do: :sys.get_state(Drives)
    :ok
  end

  defp hold(as) do
    send(:ets.lookup_element(@table, :runner, 2), {as, self()})

    receive do
      :go_on -> :ok
    after
      30_000 -> raise "nobody let it go on"
    end
  end

  @doc false
  def df(["-Pk", "--" | paths] = args, options) do
    read = FakeDf.run(args, options)

    with [{:hold_df, mount}] when [mount] == paths <- :ets.lookup(@table, :hold_df),
         [_] <- :ets.take(@table, :hold_df),
         do: hold(:read)

    read
  end

  @doc false
  def pause(_attempt) do
    if :ets.lookup_element(@table, :engine, 2) == :refuses_once, do: hold(:held)
    0
  end

  @doc false
  def engine_takes(command) do
    try = {command["threadId"], command["messageId"], command["text"]}
    :ets.insert(@table, {{:try, System.unique_integer([:monotonic])}, try})

    case :ets.lookup_element(@table, :engine, 2) do
      :takes ->
        {:ok, :sent}

      :holds ->
        hold(:held)
        {:ok, :sent}

      refuses when refuses in [:refuses, :refuses_once] ->
        {:error, "not now"}
    end
  end

  # The flushed row is the receipt that the sidebar has it.
  defp commit(id, fields) do
    {:ok, _} = HalC2.Streams.commit(id, :thread, [{"thread", id, %{"s" => fields}}])
    :ok = HalC2.Streams.flush_shell(id)
    GenServer.call(HalC2.Shell, :sync)
  end
end
