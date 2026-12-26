defmodule HalC2.ThreadMovePropTest do
  @moduledoc """
  `HalC2.ThreadMove` across three MCs against a model of where each thread lives.

  Threads are created on any machine, renamed, and moved between the machines, back
  included. A move can also be held at a stage (the source about to send it, the
  destination having copied it or taking it, the source told it arrived or letting go
  of it) while other
  things happen: the process that started the move dies, `HalC2.ThreadMove` or the store
  restarts on either side, the thread is renamed, its queue resumed or it is moved
  again, other threads move. Once the destination has it, the destination may move it
  on or back, and the source settle the move before its mover lets go.
  The held move then goes on, or ends where it was held, as a lost connection or a
  crashed machine ends it.

  Some threads are started by a plugin (`HalC2.Plugins.Host.launch_thread/4`), which
  each machine has installed and a case turns on and off (or whose manager restarts).
  Some of those are kept on the machine: by the mark the plugin put on them (`"stays"`, of
  a plugin that may since have been removed), or by the manifest of an installed plugin
  that was never run, on a thread from before the mark (`HalC2.Plugins.threads_stay?/1`).
  That plugin also starts threads, which take the mark from its manifest, and a case
  breaks its manifest (a reload that fails, leaving the version before it loaded) or
  moves it aside as an install does between its two renames, or has the next install cut
  off while it copies: none lets a thread it keeps go, nor one it starts then leave
  without the mark. The plugin host may also start
  again while the manifest is broken, loading no version of it: a package that is there
  with a manifest that cannot be read is taken to keep its threads (#1432), so the ones
  from before the mark still stay, and so do the ones it starts then. A case may also
  remove the package from a machine, which then lets the threads from before the mark go,
  as an MC from before plugins kept their threads does: a machine that has the package
  refuses such a thread when it arrives, and it stays where it was. A thread file in the
  earlier install's format (version 1), which carries the thread as events and the mark
  in one of them, is refused alike and leaves no copy anywhere.

  The promises checked after every step: once a move settles, a thread lives on exactly
  one machine (the model's) with all its history and its attachment intact, the machines
  it left keep only a forwarding record, and no machine keeps a partial copy nor offers
  a file to be read (`HalC2.ThreadMove.read/3`) once the move sending it ended or its
  mover died. A move
  refused, failing in the destination's store, or cut off before the destination took
  the thread leaves it where it was, and one cut off after that completes. A plugin's
  thread is refused while its plugin runs on the machine it lives on, and once moved it
  is an ordinary thread, its plugin's mark left behind; one its plugin keeps is refused
  and offered no destination for good, whether the plugin runs or not.

  The agents of the threads also delegate tasks, which end, and tell the thread so, at any
  step: while the thread or another moves, and between a move's checks and its mark. A
  task's end is told where the task was started, so a thread with one that goes on, or
  whose result it has not heard, does not move (hal-c2/hal-c2#3758), one that moves takes
  on none, and each result is in the messages of the thread wherever it then lives. The
  threads that work on those tasks move too, but never away from the machine the thread
  that hears them is on (hal-c2/hal-c2#3160): they follow it once it left.

  The machines are peers started once for the property (`HalC2.Prop.ThreadMoveCluster`);
  each case uses threads of its own.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Prop.ThreadMoveCluster, as: Cluster

  @moduletag timeout: :infinity

  @mcs [:a, :b, :c]
  @threads ["t1", "t2", "t3"]
  # How long a move cut off may take to settle; it settles on its own, so a case that
  # waits this long has found a move that never does.
  @settle 15_000
  # How `HalC2.Plugins.Host` marks the threads the plugin starts, and those it keeps on
  # the machine (`"stays"`); and the mark, with no `"stays"`, of a thread started before
  # the plugin declared its threads stay.
  @mark %{"id" => "prop-mover", "kind" => "review", "listed" => false}
  @stays_mark Map.put(@mark, "stays", true)
  @legacy_mark %{"id" => "prop-keeper", "kind" => "review", "listed" => false}
  # How `HalC2.Plugins.Host` marks the threads that plugin starts.
  @kept_mark Map.put(@legacy_mark, "stays", true)
  # Stages at which the destination has the thread: the move completes from there.
  @taken [:accepted, :letting_go]

  setup_all do
    machines = Cluster.start(Enum.map(@mcs, &Atom.to_string/1))

    :persistent_term.put(
      {__MODULE__, :mcs},
      Map.new(machines, fn {l, m} -> {String.to_atom(l), m.mc} end)
    )

    on_exit(fn -> Cluster.stop(machines) end)
    :ok
  end

  property "a thread lives on exactly one machine, whole, however its moves end or break off",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            Process.put(:case, "p#{System.unique_integer([:positive])}")
            {history, state, result} = run_commands(__MODULE__, cmds)
            cleanup(state)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ------------------------------------------------------------------------

  # threads: name => %{at: mc, title: title, made: title it was created with,
  #   plugin: whether it still has the mark of the plugin that started it (false, true,
  #   :stays for a thread marked as kept on the machine, :legacy for one kept by its
  #   plugin's manifest alone, or :kept for one the keeper started),
  #   tasks: each task it delegated, by its number: :going, :untold or :told}
  # held: nil or %{t, from, to, stage, ids, killed, source_restarted, at, let_go}, where
  #   at is where the thread lives once the destination has it (it may move on from
  #   there), and let_go whether the source has let go of it already
  # running: the machines the plugin runs on
  # children: where the thread that works on each task lives, by `{t, number}`
  # keeper: the machines whose keeper package `Cluster.keeper/1` left :broken,
  #   :replacing, :cut_off or :removed; the others have it installed
  def initial_state, do: %{threads: %{}, children: %{}, held: nil, running: [], keeper: %{}}

  def command(state) do
    made = Map.keys(state.threads)
    fresh = @threads -- made
    free = Enum.reject(made, &moving?(state, &1))
    # A move refused at once is never held: `move/3` covers it.
    holdable =
      Enum.reject(free, &(pinned?(state, &1, state.threads[&1].at) or owes?(state, &1)))

    frequency(
      # The plugin host starting again with the manifest broken (#1432): it loads no
      # version of the package, so only the disk speaks for it.
      # A thread from before the mark, on a machine that removed its package: the
      # machine it would reach decides.
      [
        {1,
         {:call, __MODULE__, :restart, [oneof(@mcs), oneof([:thread_move, :store, :plugins])]}},
        {2, {:call, __MODULE__, :plugin, [oneof(@mcs), boolean()]}},
        {2,
         {:call, __MODULE__, :keeper,
          [oneof(@mcs), oneof([:installed, :broken, :replacing, :cut_off, :removed])]}}
      ] ++
        for(
          {mc, :broken} <- state.keeper,
          do: {4, {:call, __MODULE__, :restart, [mc, :plugins]}}
        ) ++
        if(fresh != [],
          do: [{2, {:call, __MODULE__, :create_kept, [oneof(fresh), oneof(@mcs)]}}],
          else: []
        ) ++
        if(fresh != [] and state.running != [],
          do: [{2, {:call, __MODULE__, :create_staying, [oneof(fresh), oneof(state.running)]}}],
          else: []
        ) ++
        if(fresh != [],
          do: [{2, {:call, __MODULE__, :create_legacy, [oneof(fresh), oneof(@mcs)]}}],
          else: []
        ) ++
        if(fresh != [],
          do: [
            {1,
             {:call, __MODULE__, :import_v1,
              [oneof(fresh), oneof(@mcs), oneof([:stays, :legacy])]}}
          ],
          else: []
        ) ++
        for(
          t <- staying(state),
          do: {1, {:call, __MODULE__, :destinations, [t, state.threads[t].at]}}
        ) ++
        for(
          t <- free,
          state.threads[t].plugin == :legacy,
          state.keeper[state.threads[t].at] == :removed,
          do: {3, {:call, __MODULE__, :move, [t, state.threads[t].at, oneof(@mcs)]}}
        ) ++
        if(fresh != [],
          do: [{3, {:call, __MODULE__, :create, [oneof(fresh), oneof(@mcs)]}}],
          else: []
        ) ++
        if(fresh != [] and state.running != [],
          do: [{3, {:call, __MODULE__, :create_plugin, [oneof(fresh), oneof(state.running)]}}],
          else: []
        ) ++
        if(free != [],
          do: [
            {4,
             let t <- oneof(free) do
               {:call, __MODULE__, :move, [t, state.threads[t].at, oneof(@mcs)]}
             end},
            {1,
             let t <- oneof(free) do
               {:call, __MODULE__, :move, [t, oneof(@mcs -- [state.threads[t].at]), oneof(@mcs)]}
             end},
            {2,
             let t <- oneof(free) do
               {:call, __MODULE__, :rename, [t, state.threads[t].at, title()]}
             end},
            {1,
             let t <- oneof(free) do
               {:call, __MODULE__, :resume_queue, [t, state.threads[t].at]}
             end}
          ],
          else: []
        ) ++
        if(made != [],
          do: [
            {3,
             let t <- oneof(made) do
               {:call, __MODULE__, :start_task,
                [t, oneof([home(state, t), state.threads[t].at]), task_number()]}
             end}
          ],
          else: []
        ) ++
        if(state.children != %{},
          do: [
            {3,
             let {{t, n}, at} <- oneof(Map.to_list(state.children)) do
               {:call, __MODULE__, :move_child, [t, n, at, oneof(@mcs -- [at])]}
             end}
          ],
          else: []
        ) ++
        for(
          {t, n, :going} <- owed(state),
          do: {3, {:call, __MODULE__, :end_task, [t, home(state, t), n, oneof([:told, :untold])]}}
        ) ++
        for(
          {t, _n, :untold} <- owed(state),
          do: {2, {:call, __MODULE__, :tell_tasks, [t, home(state, t)]}}
        ) ++
        if(holdable != [],
          do: [
            {3,
             let t <- oneof(holdable) do
               {:call, __MODULE__, :move_while,
                [
                  t,
                  state.threads[t].at,
                  oneof(@mcs -- [state.threads[t].at]),
                  task_number(),
                  oneof([:going, :untold, :told])
                ]}
             end},
            {2,
             let t <- oneof(holdable) do
               {:call, __MODULE__, :move_refused,
                [t, state.threads[t].at, oneof(@mcs -- [state.threads[t].at])]}
             end}
          ],
          else: []
        ) ++
        if(holdable != [] and state.held == nil,
          do: [
            {4,
             let t <- oneof(holdable) do
               {:call, __MODULE__, :hold,
                [
                  t,
                  state.threads[t].at,
                  oneof(@mcs -- [state.threads[t].at]),
                  frequency([
                    {1, :sending},
                    {1, :staged},
                    {1, :taking},
                    {3, :accepted},
                    {2, :letting_go}
                  ])
                ]}
             end}
          ],
          else: []
        ) ++
        if(state.held,
          # Not a mover letting go: its lock goes once `:global` sees it die, which a
          # settle may ask for first or not.
          do:
            [
              {3, {:call, __MODULE__, :release, [state.held, :go]}},
              {2, {:call, __MODULE__, :release, [state.held, :crash]}},
              {1, {:call, __MODULE__, :rename, [state.held.t, state.held.from, title()]}},
              {1, {:call, __MODULE__, :resume_queue, [state.held.t, state.held.from]}},
              {1, {:call, __MODULE__, :move, [state.held.t, state.held.from, oneof(@mcs)]}}
            ] ++
              if(state.held.stage in [:staged, :taking, :accepted] and not state.held.killed,
                do: [{4, {:call, __MODULE__, :kill_mover, [state.held]}}],
                else: []
              ) ++
              if(state.held.stage in @taken,
                do: [
                  {4,
                   {:call, __MODULE__, :move, [state.held.t, state.held.at, onward(state.held)]}},
                  {4, {:call, __MODULE__, :settle, [state.held, oneof([:back, :removed])]}}
                ],
                else: []
              ),
          else: []
        )
    )
  end

  defp title, do: let(n <- integer(1, 99), do: "title #{n}")
  defp task_number, do: integer(1, 99)

  # Where the destination of a held move moves the thread on to: back to the source
  # most often once it let go, as its mover may let go after.
  defp onward(%{let_go: true, from: from}), do: frequency([{2, from}, {1, oneof(@mcs)}])
  defp onward(_held), do: oneof(@mcs)

  def precondition(state, {:call, _, :create, [t, _]}), do: not is_map_key(state.threads, t)

  # A plugin starts threads only where it runs.
  def precondition(state, {:call, _, :create_plugin, [t, mc]}),
    do: not is_map_key(state.threads, t) and mc in state.running

  def precondition(state, {:call, _, :create_staying, [t, mc]}),
    do: not is_map_key(state.threads, t) and mc in state.running

  def precondition(state, {:call, _, :create_legacy, [t, _]}),
    do: not is_map_key(state.threads, t)

  # Only a file the machine keeps the thread out of: one it takes in is an ordinary
  # import, with history of its own.
  def precondition(state, {:call, _, :import_v1, [t, mc, mark]}),
    do: not is_map_key(state.threads, t) and (mark == :stays or state.keeper[mc] != :removed)

  def precondition(state, {:call, _, :create_kept, [t, mc]}),
    do: not is_map_key(state.threads, t) and state.keeper[mc] != :removed

  # A manifest breaks or goes aside from an installed package, or the package is removed:
  # a manifest broken while aside has no version loaded to speak for it. Not while a
  # thread from before the mark moves, which the package on either machine decides.
  def precondition(state, {:call, _, :keeper, [mc, how]}),
    do:
      (how == :installed or not is_map_key(state.keeper, mc)) and
        not (state.held != nil and state.threads[state.held.t].plugin == :legacy)

  def precondition(state, {:call, _, :destinations, [t, at]}),
    do: t in staying(state) and state.threads[t].at == at

  def precondition(state, {:call, _, :hold, [t, from, to, _]}),
    do:
      state.held == nil and is_map_key(state.threads, t) and state.threads[t].at == from and
        from != to and not pinned?(state, t, from) and not kept_on?(state, t, to) and
        not owes?(state, t)

  # The held move as the model has it (but for its ids, symbolic until run), so shrinking
  # drops a release of a hold it dropped.
  def precondition(state, {:call, _, fun, [held | _]})
      when fun in [:release, :kill_mover, :settle],
      do: state.held != nil and Map.delete(held, :ids) == Map.delete(state.held, :ids)

  def precondition(state, {:call, _, :rename, [t, at, _]}),
    do: is_map_key(state.threads, t) and state.threads[t].at == at

  def precondition(state, {:call, _, :resume_queue, [t, at]}),
    do: is_map_key(state.threads, t) and state.threads[t].at == at

  def precondition(state, {:call, _, :move, [t, _from, _to]}), do: is_map_key(state.threads, t)

  def precondition(state, {:call, _, :start_task, [t, at, n]}),
    do:
      is_map_key(state.threads, t) and at in [home(state, t), state.threads[t].at] and
        not is_map_key(state.threads[t].tasks, n)

  def precondition(state, {:call, _, :end_task, [t, at, n, _]}),
    do: {t, n, :going} in owed(state) and home(state, t) == at

  def precondition(state, {:call, _, :tell_tasks, [t, at]}),
    do: Enum.any?(owed(state), &match?({^t, _, :untold}, &1)) and home(state, t) == at

  # A move that would go ahead, but for the task.
  def precondition(state, {:call, _, :move_while, [t, from, to, n, _]}),
    do:
      is_map_key(state.threads, t) and (state.held == nil or state.held.t != t) and
        moves?(state, t, from, to) and not refused_there?(state, t, from, to) and
        not is_map_key(state.threads[t].tasks, n)

  def precondition(state, {:call, _, :move_child, [t, n, from, to]}),
    do: state.children[{t, n}] == from and from != to

  def precondition(state, {:call, _, :move_refused, [t, from, to]}),
    do: is_map_key(state.threads, t) and moves?(state, t, from, to)

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :create, [t, mc]}),
    do: put_in(state.threads[t], %{at: mc, title: t, made: t, plugin: false, tasks: %{}})

  def next_state(state, _result, {:call, _, :create_plugin, [t, mc]}),
    do: put_in(state.threads[t], %{at: mc, title: t, made: t, plugin: true, tasks: %{}})

  def next_state(state, _result, {:call, _, :create_staying, [t, mc]}),
    do: put_in(state.threads[t], %{at: mc, title: t, made: t, plugin: :stays, tasks: %{}})

  def next_state(state, _result, {:call, _, :create_legacy, [t, mc]}),
    do: put_in(state.threads[t], %{at: mc, title: t, made: t, plugin: :legacy, tasks: %{}})

  def next_state(state, _result, {:call, _, :create_kept, [t, mc]}),
    do: put_in(state.threads[t], %{at: mc, title: t, made: t, plugin: :kept, tasks: %{}})

  def next_state(state, _result, {:call, _, :import_v1, _}), do: state

  def next_state(state, _result, {:call, _, :keeper, [mc, :installed]}),
    do: %{state | keeper: Map.delete(state.keeper, mc)}

  def next_state(state, _result, {:call, _, :keeper, [mc, how]}),
    do: put_in(state.keeper[mc], how)

  def next_state(state, _result, {:call, _, :destinations, _}), do: state

  def next_state(state, _result, {:call, _, :plugin, [mc, running]}),
    do: %{state | running: if(running, do: [mc], else: []) ++ (state.running -- [mc])}

  def next_state(state, _result, {:call, _, :move, [t, from, to]}) do
    cond do
      not moves?(state, t, from, to) -> state
      refused_there?(state, t, from, to) -> state
      moving?(state, t) -> put_in(state.held.at, to)
      true -> arrive(state, t, to)
    end
  end

  def next_state(state, _result, {:call, _, :start_task, [t, at, n]}),
    do: if(writable?(state, t, at), do: take_on(state, t, at, n, :going), else: state)

  def next_state(state, _result, {:call, _, :move_child, [t, n, from, to]}),
    do: if(hears?(state, t, from), do: state, else: put_in(state.children[{t, n}], to))

  # The turn that hears one result tells the thread the others as it ends.
  def next_state(state, _result, {:call, _, :end_task, [t, _at, n, :told]}),
    do: update_in(state.threads[t].tasks, &told(Map.put(&1, n, :told)))

  def next_state(state, _result, {:call, _, :end_task, [t, _at, n, how]}),
    do: put_in(state.threads[t].tasks[n], how)

  def next_state(state, _result, {:call, _, :tell_tasks, [t, _at]}),
    do: update_in(state.threads[t].tasks, &told/1)

  # The task the thread took on before the mark keeps it, unless it was told already.
  def next_state(state, _result, {:call, _, :move_while, [t, from, to, n, how]}) do
    state = take_on(state, t, from, n, how)
    if how == :told, do: arrive(state, t, to), else: state
  end

  def next_state(state, _result, {:call, _, :rename, [t, at, title]}) do
    if writable?(state, t, at), do: put_in(state.threads[t].title, title), else: state
  end

  def next_state(state, result, {:call, _, :hold, [t, from, to, stage]}) do
    held = %{
      t: t,
      from: from,
      to: to,
      stage: stage,
      ids: {:call, Kernel, :elem, [result, 0]},
      killed: false,
      source_restarted: false,
      at: to,
      let_go: false
    }

    %{state | held: held}
  end

  def next_state(state, _result, {:call, _, :release, [held, how]}) do
    cond do
      released?(state.held) -> %{state | held: nil}
      arrives?(state.held, how) -> %{arrive(state, held.t, state.held.at) | held: nil}
      true -> %{state | held: nil}
    end
  end

  # Once the destination has the thread, the source settling the move lets go of it:
  # its mover died, it restarted, or it was told to.
  def next_state(state, _result, {:call, _, :kill_mover, [_]}),
    do: update_in(state.held, &%{&1 | killed: true, let_go: let_go?(&1)})

  # Not while the mover lets go: one lets go at a time, and the mover is.
  def next_state(state, _result, {:call, _, :settle, [_, _]}),
    do: update_in(state.held, &%{&1 | let_go: let_go?(&1)})

  def next_state(%{held: %{from: mc}} = state, _result, {:call, _, :restart, [mc, :thread_move]}),
    do: update_in(state.held, &%{&1 | source_restarted: true, let_go: let_go?(&1)})

  def next_state(state, _result, _call), do: state

  defp take_on(state, t, at, n, how) do
    state = put_in(state.threads[t].tasks[n], how)
    put_in(state.children[{t, n}], at)
  end

  defp let_go?(held), do: held.let_go or held.stage == :accepted

  defp told(tasks),
    do: Map.new(tasks, fn {n, how} -> {n, if(how == :untold, do: :told, else: how)} end)

  # The tasks of every thread that go on, or whose result it has not heard.
  defp owed(state),
    do: for({t, thread} <- state.threads, {n, how} <- thread.tasks, how != :told, do: {t, n, how})

  defp owes?(state, t), do: Enum.any?(owed(state), &match?({^t, _, _}, &1))

  # Where `t` takes changes, or did until it began to move.
  defp home(%{held: %{t: t, stage: stage} = held}, t) when stage in @taken, do: held.at
  defp home(state, t), do: state.threads[t].at

  # Whether `mc` has `t` and its tasks: where it lives, and where it left until the move is
  # let go of.
  defp hears?(%{held: %{t: t, stage: stage} = held}, t, mc) when stage in @taken,
    do: mc == held.at or (mc == held.from and not held.let_go)

  defp hears?(state, t, mc), do: state.threads[t].at == mc

  # Whether a move of `t` from `from` to `to` moves it: only the machine it lives on
  # moves it, never while it is moving, never while the plugin that started it runs
  # there or it waits for a task, and never to where it is. Once the destination of a held
  # move has it, it moves on from where it is, but not back to the source until the source
  # let go.
  defp moves?(%{held: %{t: t, stage: stage} = held} = state, t, from, to) when stage in @taken,
    do:
      from == held.at and from != to and (to != held.from or held.let_go) and
        not owes?(state, t)

  defp moves?(state, t, from, to),
    do:
      not moving?(state, t) and state.threads[t].at == from and from != to and
        not pinned?(state, t, from) and not owes?(state, t)

  # Whether `t` takes changes on `at`.
  defp writable?(%{held: %{t: t, stage: stage} = held}, t, at) when stage in @taken,
    do: at == held.at

  defp writable?(state, t, _at), do: not moving?(state, t)

  # Whether `t` is a plugin's thread whose plugin runs on `mc`, or one the plugin keeps.
  defp pinned?(state, t, mc),
    do: kept_on?(state, t, mc) or (state.threads[t].plugin == true and mc in state.running)

  # Whether `mc` keeps `t` for its plugin: by its mark, or by the keeper's package there
  # for one from before the mark.
  defp kept_on?(state, t, mc) do
    case state.threads[t].plugin do
      kept when kept in [:stays, :kept] -> true
      :legacy -> state.keeper[mc] != :removed
      _ -> false
    end
  end

  # Whether the destination of a move that would go ahead refuses `t` as it arrives: the
  # machine it leaves has no package to keep it, the machine it reaches does.
  defp refused_there?(state, t, from, to),
    do: moves?(state, t, from, to) and kept_on?(state, t, to)

  # The threads its plugin keeps on the machine they are on.
  defp staying(state),
    do: for({t, thread} <- state.threads, kept_on?(state, t, thread.at), do: t)

  # A thread that arrives is an ordinary one: the plugin's mark stays behind.
  defp arrive(state, t, to),
    do: update_in(state.threads[t], &%{&1 | at: to, plugin: false})

  defp moving?(state, t),
    do: state.held != nil and state.held.t == t and not released?(state.held)

  # Whether a held move was called off before the destination asked to take the thread:
  # the process that started it died, or the source's `HalC2.ThreadMove` restarted and
  # settled it (it cannot tell a move still going from one a restart cut off). The
  # thread is then where it was, and free; the destination is refused when it asks.
  defp released?(held),
    do: held.stage in [:sending, :staged] and (held.killed or held.source_restarted)

  # Whether a held move ends with the thread on its destination. A move ends where it
  # was until the destination asks to take it (`:taking`); from then on it completes.
  defp arrives?(held, how),
    do: not released?(held) and (held.stage in @taken or how == :go)

  def postcondition(state, {:call, _, fun, _} = call, {result, world})
      when fun in [:create, :create_plugin, :create_staying, :create_legacy, :create_kept],
      do: result == :ok and settled?(next_state(state, nil, call), world, held(state))

  def postcondition(state, {:call, _, :import_v1, [t, _, _]}, {result, world}),
    do:
      match?({:error, message} when is_binary(message), result) and
        elem(result, 1) =~ "keeps it on the machine it started on." and
        Enum.all?(world.copies[t], fn {_, copy} -> copy == :none end) and
        settled?(state, world, held(state))

  def postcondition(state, {:call, _, :keeper, _} = call, {result, world}),
    do: result == :ok and settled?(next_state(state, nil, call), world, held(state))

  def postcondition(state, {:call, _, :plugin, [_, running]} = call, {result, world}),
    do: result == running and settled?(next_state(state, nil, call), world, held(state))

  def postcondition(state, {:call, _, :move, [t, from, to]} = call, {result, world}) do
    # Refused for its plugin, unless already moving or not here, which is said first.
    plugin? = pinned?(state, t, from) and state.threads[t].at == from and not moving?(state, t)

    there? = refused_there?(state, t, from, to)
    owes? = not plugin? and owes?(state, t) and from == home(state, t)

    told? =
      case result do
        {:ok, %{"status" => "moved"}} ->
          moves?(state, t, from, to) and not there?

        {:error, %{"code" => "thread_not_movable", "message" => message}} when plugin? ->
          if kept_on?(state, t, from),
            do: message =~ "keeps it on this machine",
            else: message =~ "stays on this machine while"

        {:error, %{"code" => "thread_not_movable", "message" => message}} when owes? ->
          if Enum.any?(owed(state), &match?({^t, _, :going}, &1)),
            do: message =~ "waits for the task",
            else: message =~ "has not heard the result"

        {:error, %{"code" => _, "message" => message}} when there? ->
          message =~ "keeps it on the machine it started on"

        {:error, %{"code" => _}} ->
          not plugin? and not owes? and not moves?(state, t, from, to)

        _ ->
          false
      end

    told? and settled?(next_state(state, nil, call), world, held(state))
  end

  # A thread that moves takes on no task: its result would be told where it was.
  def postcondition(state, {:call, _, :start_task, [t, at, _]} = call, {result, world}),
    do:
      result == :ok == writable?(state, t, at) and
        settled?(next_state(state, nil, call), world, held(state))

  def postcondition(state, {:call, _, fun, _} = call, {result, world})
      when fun in [:end_task, :tell_tasks],
      do: result == :ok and settled?(next_state(state, nil, call), world, held(state))

  def postcondition(state, {:call, _, :move_while, [_, _, _, _, how]} = call, {result, world}) do
    told? =
      case result do
        {:ok, %{"status" => "moved"}} ->
          how == :told

        {:error, %{"code" => "thread_not_movable", "message" => m}} when how == :going ->
          m =~ "waits for the task"

        {:error, %{"code" => "thread_not_movable", "message" => m}} when how == :untold ->
          m =~ "has not heard the result"

        _ ->
          false
      end

    told? and settled?(next_state(state, nil, call), world, held(state))
  end

  # A thread that works on a task stays with the one that hears how it ends.
  def postcondition(
        state,
        {:call, _, :move_child, [t, _, from, to]} = call,
        {{result, lives}, world}
      ) do
    stays? = hears?(state, t, from)

    told? =
      case result do
        {:ok, %{"status" => "moved"}} -> not stays?
        {:error, %{"message" => message}} -> stays? and message =~ "is a subagent of"
        _ -> false
      end

    told? and lives == [if(stays?, do: from, else: to)] and
      settled?(next_state(state, nil, call), world, held(state))
  end

  # A thread its plugin keeps is offered no destination, whatever the plugin is doing.
  def postcondition(state, {:call, _, :destinations, _}, {result, world}) do
    match?({:error, %{"code" => "thread_not_movable", "message" => m}} when is_binary(m), result) and
      settled?(state, world, held(state))
  end

  # The destination's import fails part way: the thread stays where it was, whole, and
  # the destination keeps nothing of it.
  def postcondition(state, {:call, _, :move_refused, _}, {result, world}),
    do: match?({:error, %{"code" => _}}, result) and settled?(state, world, held(state))

  def postcondition(state, {:call, _, :rename, [t, at, _]} = call, {result, world}) do
    # A moving thread is read-only: renaming it is refused, not lost when it leaves.
    match?({:ok, _}, result) == writable?(state, t, at) and
      settled?(next_state(state, nil, call), world, held(state))
  end

  # Its queue too: a resume while it moves is refused, as a rename is.
  def postcondition(state, {:call, _, :resume_queue, [t, at]}, {result, world}) do
    match?({:ok, _}, result) == writable?(state, t, at) and settled?(state, world, held(state))
  end

  def postcondition(_state, {:call, _, :hold, _}, {result, _world}),
    do: match?({:held, _}, result)

  def postcondition(state, {:call, _, :release, [_held, how]} = call, {result, world}) do
    arrives? = arrives?(state.held, how)

    told? =
      case result do
        {:ok, %{"status" => "moved"}} -> arrives?
        # The process that started the move died: no one is told.
        :gone -> true
        {:error, %{"code" => _}} -> not arrives?
        _ -> false
      end

    told? and settled?(next_state(state, result, call), world, [])
  end

  def postcondition(state, {:call, _, :kill_mover, _} = call, {:ok, world}),
    do: settled?(next_state(state, nil, call), world, held(state))

  # The destination has the move: nothing is left to settle again, unless the mover is
  # letting go. Told its destination was removed from the cluster, a source that still
  # reaches it settles as when it comes back: the move is called off only when the
  # destination cannot say it arrived.
  def postcondition(state, {:call, _, :settle, _} = call, {result, world}) do
    again = if state.held.stage == :letting_go, do: [id(state.held.t)], else: []
    result == again and settled?(next_state(state, nil, call), world, held(state))
  end

  def postcondition(state, {:call, _, :restart, _} = call, {:ok, world}),
    do: settled?(next_state(state, nil, call), world, held(state))

  def postcondition(_state, _call, _result), do: false

  defp held(%{held: nil}), do: []
  defp held(%{held: held} = state), do: if(moving?(state, held.t), do: [held.t], else: [])

  # Every thread but `skip` (a moving one) lives where the model says, whole, and only
  # there; with no move held, no machine keeps a partial copy.
  defp settled?(state, world, skip) do
    Enum.all?(state.threads, fn {t, thread} ->
      t in skip or
        Enum.all?(@mcs, fn mc ->
          copy = world.copies[t][mc]
          if mc == thread.at, do: copy == live(t, thread), else: copy in [:none, :forward]
        end)
    end) and accepted?(state, world) and offering?(state, world) and
      (state.held != nil or Enum.all?(world.leftovers, fn {_, l} -> l == [] end))
  end

  # A machine offers files only while a move it sends is in flight: the source of the
  # held move while its mover lives, and no machine once that mover died or with no move
  # held (a killed mover's transfer does not take its offers back itself).
  defp offering?(state, world) do
    Enum.all?(world.offered, fn {mc, offered} ->
      offered == [] or
        (state.held != nil and not state.held.killed and mc == state.held.from)
    end)
  end

  # A move held once its destination has the thread: the thread lives whole where it
  # went from there, and the source keeps it moving until it lets go.
  defp accepted?(%{held: %{stage: stage} = held} = state, world) when stage in @taken do
    thread = %{state.threads[held.t] | plugin: false}

    Enum.all?(@mcs, fn mc ->
      copy = world.copies[held.t][mc]

      cond do
        mc == held.at -> copy == live(held.t, thread)
        mc == held.from and not held.let_go -> match?({:moving, _}, copy)
        true -> copy in [:none, :forward]
      end
    end)
  end

  defp accepted?(_state, _world), do: true

  defp live(t, thread) do
    id = id(t)
    attachment = :crypto.hash(:sha256, :binary.copy(:crypto.hash(:sha256, id), 37_500))
    messages = for n <- 1..3, do: "message #{n} of #{thread.made}"

    mark =
      case thread.plugin do
        :stays -> @stays_mark
        :legacy -> @legacy_mark
        :kept -> @kept_mark
        true -> @mark
        false -> nil
      end

    {:live, thread.title, messages, {attachment, "<p>app of #{id}</p>"}, mark, thread.tasks}
  end

  # --- system under test -------------------------------------------------------------

  def create(t, mc) do
    result = Cluster.on(mcs()[mc], :create_thread, [id(t), "proj-#{mc}", t])
    {result, world()}
  end

  # The plugin running on `mc` starts `t` there.
  def create_plugin(t, mc) do
    result = Cluster.on(mcs()[mc], :create_plugin_thread, [id(t), "proj-#{mc}", t])
    {result, world()}
  end

  # `t` on `mc`, marked as one its plugin keeps on the machine.
  def create_staying(t, mc) do
    result =
      Cluster.on(mcs()[mc], :create_marked_thread, [id(t), "proj-#{mc}", t, @stays_mark])

    {result, world()}
  end

  # `t` on `mc`, started before its plugin declared its threads stay: the plugin's
  # installed manifest keeps it, and its mark does not.
  def create_legacy(t, mc) do
    result =
      Cluster.on(mcs()[mc], :create_marked_thread, [id(t), "proj-#{mc}", t, @legacy_mark])

    {result, world()}
  end

  # The keeper on `mc` starts `t` there, whatever state its package is in.
  def create_kept(t, mc) do
    result = Cluster.on(mcs()[mc], :create_kept_thread, [id(t), "proj-#{mc}", t])
    {result, world()}
  end

  # Imports onto `mc` a version 1 file of `t` marked by the plugin that keeps it
  # (`:stays`) or by the keeper from before its mark said so (`:legacy`).
  def import_v1(t, mc, mark) do
    mark = if mark == :stays, do: @stays_mark, else: @legacy_mark
    result = Cluster.on(mcs()[mc], :import_v1, [id(t), "proj-#{mc}", t, mark])
    {result, world()}
  end

  # Puts the keeper package on `mc` in the state `how` (`Cluster.keeper/1`).
  def keeper(mc, how) do
    result = Cluster.on(mcs()[mc], :keeper, [how])
    {result, world()}
  end

  # Asks `at`, which `t` lives on, which machines it could move to.
  def destinations(t, at) do
    result = :erpc.call(mcs()[at], HalC2.ThreadMove, :destinations, [id(t)], 60_000)
    {result, world()}
  end

  # Turns the plugin on or off on `mc`; returns whether it runs there.
  def plugin(mc, running) do
    result = Cluster.on(mcs()[mc], :plugin, [running])
    {result, world()}
  end

  # Moves `t` to `to`, asking the machine `from`, as a client connected there does.
  def move(t, from, to) do
    result =
      :erpc.call(
        mcs()[from],
        HalC2.ThreadMove,
        :move,
        [id(t), label(to), [project: "proj-#{to}", confirmed: true]],
        60_000
      )

    {result, world()}
  end

  # Moves the thread that works on the task `n` of `t`; returns where it lives then too.
  def move_child(t, n, from, to) do
    child = Cluster.child(id(t), n)
    opts = [project: "proj-#{to}", confirmed: true]

    result =
      :erpc.call(mcs()[from], HalC2.ThreadMove, :move, [child, label(to), opts], 60_000)

    copies = for mc <- @mcs, do: {mc, Cluster.on(mcs()[mc], :copy, [child])}
    lives = for {mc, copy} <- copies, copy not in [:none, :forward], do: mc

    {{result, lives}, world()}
  end

  # Moves `t` to `to`, whose store refuses the thread's changes.
  def move_refused(t, from, to) do
    :ok = Cluster.on(mcs()[to], :refuse, [id(t)])

    try do
      move(t, from, to)
    after
      Cluster.on(mcs()[to], :refuse, [nil])
    end
  end

  # The agent of `t` on `at` delegates the task `n`.
  def start_task(t, at, n) do
    result = Cluster.on(mcs()[at], :start_task, [id(t), n, "proj-#{at}"])
    {result, world()}
  end

  # The task `n` that `t` delegated on `at` ends, and `t` is told so or not yet (`how`).
  def end_task(t, at, n, how) do
    result = Cluster.on(mcs()[at], :end_task, [id(t), n, how])
    {result, world()}
  end

  # The results `t` on `at` has not heard are told.
  def tell_tasks(t, at) do
    result = Cluster.on(mcs()[at], :tell_tasks, [id(t)])
    {result, world()}
  end

  # Moves `t`, and has its agent delegate the task `n` once the move checked the thread and
  # is about to mark it moving: the task goes on then, or ended and `t` was told or not.
  def move_while(t, from, to, n, how) do
    case hold(t, from, to, :marking) do
      {{:held, ids}, _world} ->
        :ok = Cluster.on(mcs()[from], :start_task, [id(t), n, "proj-#{from}"])
        if how != :going, do: :ok = Cluster.on(mcs()[from], :end_task, [id(t), n, how])
        release(%{ids: {:held, ids}, t: t, killed: false}, :go)

      ended ->
        ended
    end
  end

  def rename(t, at, title) do
    result = Cluster.on(mcs()[at], :rename, [id(t), title])
    {result, world()}
  end

  def resume_queue(t, at) do
    result = Cluster.on(mcs()[at], :resume_queue, [id(t)])
    {result, world()}
  end

  # Starts moving `t` from `from` to `to` and returns once it is held at `stage`:
  # `{:held, ids}`, or `{:ended, result}` if the move ended before getting there.
  def hold(t, from, to, stage) do
    id = id(t)
    where = if stage in [:marking, :sending, :accepted, :letting_go], do: from, else: to
    Cluster.on(mcs()[where], :hold, [id, stage, self()])
    ref = make_ref()
    mover = Cluster.on(mcs()[from], :start_move, [id, label(to), "proj-#{to}", self(), ref])
    monitor = Process.monitor(mover)

    receive do
      {:move_held, pid, ^stage, ^id} ->
        {{:held, %{pid: pid, mover: mover, ref: ref, monitor: monitor}}, world()}

      {:move_result, ^ref, result} ->
        Cluster.on(mcs()[where], :unhold, [id])
        {{:ended, result}, world()}
    after
      30_000 -> {{:ended, :timeout}, world()}
    end
  end

  # Lets a held move go on (`:go`) or ends it where it is held (`:crash`), and returns
  # what the move returned (`:gone` if the process that started it died) once the
  # thread has settled.
  def release(%{ids: {:held, ids}} = held, how) do
    stage_process = Process.monitor(ids.pid)
    send(ids.pid, how)

    result =
      if held.killed do
        :gone
      else
        receive do
          {:move_result, ref, result} when ref == ids.ref -> result
          {:DOWN, ref, :process, _, _} when ref == ids.monitor -> :gone
        after
          60_000 -> :timeout
        end
      end

    receive do
      {:DOWN, ^stage_process, :process, _, _} -> :ok
    after
      60_000 -> :ok
    end

    Process.demonitor(ids.monitor, [:flush])
    {result, await_settled(held.t)}
  end

  # The process that started the move dies (its client went away) while the
  # destination works on. The source settles it in a task, waited for here so that the
  # model's next step finds the thread released, or still moving, as the model says.
  def kill_mover(%{ids: {:held, ids}} = held) do
    Process.exit(ids.mover, :kill)

    receive do
      {:DOWN, ref, :process, _, _} when ref == ids.monitor -> :ok
    end

    :ok = Cluster.on(mcs()[held.from], :settled, [])
    {:ok, world()}
  end

  # The source settles the held move, as it does when the destination comes back
  # (`:back`) or when it hears the destination was removed from the cluster (`:removed`).
  def settle(held, why) do
    which =
      case why do
        :back -> id(held.t)
        :removed -> {:removed, :erpc.call(mcs()[held.to], HalC2.Environment, :id, [])}
      end

    result = :erpc.call(mcs()[held.from], HalC2.ThreadMove, :settle, [which], 60_000)
    {result, world()}
  end

  def restart(mc, service) do
    child = %{thread_move: HalC2.ThreadMove, store: HalC2.Store, plugins: HalC2.Plugins}[service]
    :ok = Cluster.on(mcs()[mc], :restart, [child])
    {:ok, world()}
  end

  # What every machine has of every thread of this case, and the partial copies each
  # keeps.
  defp world do
    copies =
      Map.new(@threads, fn t ->
        {t, Map.new(@mcs, fn mc -> {mc, Cluster.on(mcs()[mc], :copy, [id(t)])} end)}
      end)

    leftovers = Map.new(@mcs, fn mc -> {mc, Cluster.on(mcs()[mc], :leftovers, [])} end)
    offered = Map.new(@mcs, fn mc -> {mc, Cluster.on(mcs()[mc], :offered, [])} end)
    %{copies: copies, leftovers: leftovers, offered: offered}
  end

  # The world once no machine has `t` moving and no partial copy is left, or as it is
  # after `@settle`: a move cut off settles on its own (`HalC2.ThreadMove`), as the
  # thread's streams tell.
  defp await_settled(t) do
    for mc <- @mcs, do: :ok = Cluster.on(mcs()[mc], :watch, [id(t), self()])
    await_settled(t, System.monotonic_time(:millisecond) + @settle)
  end

  defp await_settled(t, deadline) do
    world = world()

    settled? =
      Enum.all?(world.copies[t], fn {_, copy} -> not match?({:moving, _}, copy) end) and
        Enum.all?(world.leftovers, fn {_, l} -> l == [] end)

    left = deadline - System.monotonic_time(:millisecond)

    if settled? or left <= 0 do
      world
    else
      id = id(t)

      receive do
        {:hal_c2_stream, ^id, _} -> await_settled(t, deadline)
      after
        left -> world()
      end
    end
  end

  # A case leaves no move held and the plugin off, so the next starts from settled
  # machines.
  defp cleanup(state) do
    with %{held: %{ids: {:held, ids}} = held} <- state do
      send(ids.pid, :go)
      await_settled(held.t)
    end

    for mc <- @mcs, do: false = Cluster.on(mcs()[mc], :plugin, [false])
    for {mc, _} <- state.keeper, do: :ok = Cluster.on(mcs()[mc], :keeper, [:installed])
    :ok
  end

  defp id(t), do: "#{Process.get(:case)}-#{t}"
  defp label(mc), do: Atom.to_string(mc)
  defp mcs, do: :persistent_term.get({__MODULE__, :mcs})
end
