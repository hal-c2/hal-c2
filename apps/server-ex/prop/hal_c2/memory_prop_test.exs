for file <- ~w(guard graph memory nodes),
    do: Code.require_file("../../../../plugins/memory/mc/#{file}.ex", __DIR__)

defmodule HalC2.MemoryPropTest do
  @moduledoc """
  The memory plugin's process (`plugins/memory/mc/memory.ex`) as a state machine: turns
  starting (a new conversation or not, with earlier turns that took in outside content
  or not), threads delegated by other threads and by those in turn, threads forked from
  an ordinary one, a delegated one and a fork, a thread a fork delegated, conversations
  handed the thread's earlier one as a transcript, turns on another provider than the
  thread's last, forks merged back into their sources by a turn the plugin hears start
  or by one it does not, runs the plugin did not hear under way, threads deleted, a
  delegator, a source or a merged fork rewound past the turns it ran, agents
  calling tools that bring outside content in or do not, turn events dropped (with
  events the feed still held that may have been sent before them), the feed going down
  and a new one taking its place, agents writing (with the turn feed caught up or not),
  the user approving, rejecting, editing, adding, deleting and forgetting on the page,
  the plugin restarting, and restarting over a file that is not memory, then reading it
  again or starting afresh. A turn-to-memory flow reads a finished run of a thread into
  a candidate (`memory.extract`) and saves it later (`memory.save`, unapproved).

  After every step the graph holds exactly the model's facts, each with its trust tier,
  and the review queue exactly the model's proposals, in order: a write is kept only
  from a thread whose conversation the plugin followed from its start and that took in
  nothing from outside, nor did any thread that delegated it while the plugin followed
  both, with every such thread followed, and only with the feed caught up; everything
  else waits for the user. A flow is asked about every thread each time, so a thread
  trusted wrongly shows without having to write. What reached a delegated thread from
  its parent stays through the child's own new conversations, and a parent the plugin
  did not follow that starts a new conversation has its earlier one judged for the
  threads it delegated. A fork is kept from writing too when what it carries over took
  in outside content: by the turns it copied, or because its source was delegated that
  content, may have taken some in unheard, or is gone. A conversation handed the
  thread's earlier ones, or gone back to on the provider it was left on, holds what they
  took in, and a thread that takes a fork merged back holds what the fork ever took in,
  which it did if it is gone or runs unheard. A new conversation handed nothing starts
  afresh. Nothing kept holds a secret. What is on disk reads back as the graph. Held
  memory refuses every change, the page's included, and starting afresh keeps the
  unreadable file it was given and never gives a proposal an id one had before. An
  approval or rejection a page sends for a proposal of memory set aside does nothing. A
  flow reads only a run of the conversation the plugin follows now, from a thread it may
  trust, and saves what it read as a flow's, unless the scope was forgotten since: as
  the page's proposals for it are dropped, the flow's is refused, over restarts too.
  Memory started afresh does not know what the memory it set aside forgot, so it refuses
  every candidate read before.

  Turn events reach the plugin's `observe/2` from a feed process of the test's, as the
  MC's feed calls it. The threads are streams of a store of the case's, so the plugin
  reads their lineage and earlier turns from the host.

  The tools' MCP side, scopes keyed by remote and the host are covered by
  `features/plugins/memory.feature`.
  """
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity

  alias HalC2Plugins.Memory

  @api "git:github.com/acme/api"
  @titles %{"user" => "You", @api => "acme/api"}
  @secret "Deploy with ghp_abcdefghijklmnopqrstuvwxyz0123"
  # What each text is once kept, written out rather than computed by the guard.
  @kept %{
    "Issues JWTs" => "Issues JWTs",
    "Bills monthly" => "Bills monthly",
    @secret => "Deploy with [redacted]"
  }
  # The tools agents call, and whether each brings outside content in.
  @tools %{
    "WebFetch" => true,
    "mcp__github__get_issue" => true,
    "hal-c2.preview_navigate" => true,
    "Bash" => false,
    "mcp__hal-c2__memory_search" => false,
    # A provider's own web search, whose item names no tool (`item/1`).
    :web_search_item => true
  }

  @threads ~w(t1 t2 c1 c2 f1 f2 f3 c3)
  # Who delegated each thread that was delegated, and what each fork was forked from: a
  # thread's lineage never changes.
  @parents %{"c1" => "t1", "c2" => "c1", "c3" => "f1"}
  @sources %{"f1" => "c1", "f2" => "f1", "f3" => "t2"}

  property "memory keeps what the model says, and only from threads it may trust",
    numtests: HalC2.Prop.numtests(150) do
    trap_exit do
      forall cmds <- more_commands(2, commands(__MODULE__)) do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("memory")
            Process.put(:home, home)
            Process.put(:feed, feed())
            Process.put(:issued, MapSet.new())
            Process.put(:unreadable, 0)
            Process.put(:kept, [])
            Process.put(:set_aside, [])
            Process.put(:candidates, [])

            HalC2.Prop.start_services([
              HalC2.Settings,
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              {Memory, %{}}
            ])

            grant()
            for t <- @threads, do: create_thread(t)

            {history, state, result} =
              try do
                run_commands(__MODULE__, cmds)
              after
                HalC2.Prop.stop_services()
                Process.exit(Process.get(:feed), :kill)
              end

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- the model ---------------------------------------------------------------------------

  # threads: what the plugin knows of each thread it follows, :clean or :tainted;
  # facts: {scope, entity} => [{content, tier}]; pending: [{scope, entity, content}];
  # unsure: how many of the next events the feed delivers may have been sent before
  # events it dropped; set_aside: how many proposals were waiting in memory a restart
  # over an unreadable file set aside; inherited: threads a thread that delegated them
  # passed outside content to; passed: threads that took outside content in in a
  # conversation before the one they are in, :shown by their turns or :unshown; unfollowed:
  # threads tainted before the plugin heard them start; runs: the runs of each thread's
  # conversation the plugin follows, newest first; started: every {thread, run} that
  # started, and seq the next run's number; candidates: what flows read, in order, as
  # {scope, entity, content, live?}, live? false once its scope was forgotten since or
  # memory was started afresh; outside: threads whose turns so far called a tool that
  # brings outside content in, as the host keeps them; dropped: those a rewind dropped such
  # a turn of; leaked: threads the plugin found among those as it judged them clean;
  # unshown: tainted threads whose taint no turn of theirs shows; missed: threads that may
  # have done what the plugin did not hear, tainted already or not; gone: threads deleted
  # since; busy: threads with a run under way the plugin did not hear; merged: the forks
  # merged back into each thread, as {fork, run that took it}; undone: the runs that took
  # one a rewind dropped since; knew: those the plugin knew
  # of when each thread's turn started last; instance: the provider that turn ran on.
  def initial_state,
    do: %{
      runs: %{},
      started: [],
      seq: 0,
      candidates: [],
      threads: %{},
      facts: %{},
      pending: [],
      held: false,
      unsure: 0,
      set_aside: 0,
      inherited: MapSet.new(),
      passed: %{},
      unfollowed: MapSet.new(),
      outside: MapSet.new(),
      dropped: MapSet.new(),
      leaked: MapSet.new(),
      unshown: MapSet.new(),
      missed: MapSet.new(),
      gone: MapSet.new(),
      busy: MapSet.new(),
      merged: %{},
      undone: MapSet.new(),
      knew: %{},
      instance: %{}
    }

  defp thread, do: elements(@threads)

  # A thread: mostly the one whose turn started last, or one it came from or went to; or
  # one the plugin does not know that a rewind took a merge-back out of, to judge it.
  defp nearby(s) do
    case for({t, [{_, run} | _]} <- s.merged, run in s.undone, s.threads[t] == nil, do: t) do
      [] -> recent(s)
      undone -> frequency([{1, elements(undone)}, {1, recent(s)}])
    end
  end

  defp recent(%{started: []}), do: thread()

  defp recent(s) do
    {latest, _run} = List.last(s.started)
    from = for {t, ^latest} <- Map.merge(@parents, @sources), do: t
    to = for t <- [@parents[latest], @sources[latest]], t != nil, do: t
    frequency([{3, latest}, {3, elements([latest | from ++ to])}, {2, thread()}])
  end

  defp outside, do: frequency([{3, false}, {1, true}])
  defp fork, do: frequency([{2, "f3"}, {1, "f1"}, {1, "f2"}])

  # A fork to merge back unheard: mostly one that took outside content in.
  defp merging(s) do
    case Enum.filter(Map.keys(@sources), &(&1 in s.outside)) do
      [] -> fork()
      outside -> frequency([{3, elements(outside)}, {1, fork()}])
    end
  end

  defp conversation, do: frequency([{3, true}, {3, false}, {2, :handed_history}])
  defp instance, do: frequency([{5, "codex"}, {1, "claudeAgent"}])
  defp scope, do: elements(["user", @api])
  defp entity, do: elements(~w(auth billing))
  defp text, do: elements(Map.keys(@kept))

  def command(s) do
    frequency(
      [
        {12,
         {:call, __MODULE__, :start_turn,
          [nearby(s), conversation(), outside(), "r#{s.seq}", nil, instance()]}},
        {4,
         let fork <- fork() do
           {:call, __MODULE__, :start_turn,
            [@sources[fork], conversation(), outside(), "r#{s.seq}", fork, instance()]}
         end},
        {3, {:call, __MODULE__, :unheard_merge, [merging(s), "r#{s.seq}"]}},
        {1, {:call, __MODULE__, :delete_thread, [oneof([thread(), fork()])]}},
        {3, {:call, __MODULE__, :rewind, [rewound(s)]}},
        {3, {:call, __MODULE__, :run_unheard, [oneof([thread(), fork()]), boolean()]}},
        {5, {:call, __MODULE__, :tool, [nearby(s), elements(Map.keys(@tools))]}},
        {1, {:call, __MODULE__, :dropped, [integer(0, 2)]}},
        {1, {:call, __MODULE__, :feed_restart, []}},
        {10,
         {:call, __MODULE__, :write,
          [writer(s), scope(), entity(), text(), frequency([{3, :ok}, {1, :busy}])]}},
        {2, {:call, __MODULE__, :add, [scope(), entity(), text()]}},
        {2, {:call, __MODULE__, :delete, [scope(), entity()]}},
        {1, {:call, __MODULE__, :forget, [scope()]}},
        # What a rewind dropped is read back once the plugin no longer knows the thread.
        {if(MapSet.union(s.dropped, s.undone) == MapSet.new(), do: 1, else: 5),
         {:call, __MODULE__, :restart, []}},
        {1, {:call, __MODULE__, :restart_unreadable, []}},
        {1, {:call, __MODULE__, :read_again, []}},
        {1, {:call, __MODULE__, :start_afresh, []}}
      ] ++
        if(s.pending == [],
          do: [],
          else: [
            {3, {:call, __MODULE__, :approve, [integer(0, length(s.pending) - 1)]}},
            {2, {:call, __MODULE__, :reject, [integer(0, length(s.pending) - 1)]}}
          ]
        ) ++
        if(s.set_aside == 0,
          do: [],
          else: [
            {2,
             {:call, __MODULE__, :stale,
              [elements(["approve", "reject"]), integer(0, s.set_aside - 1)]}}
          ]
        ) ++
        if(s.facts == %{},
          do: [],
          else: [{2, {:call, __MODULE__, :edit, [elements(Map.keys(s.facts)), text()]}}]
        ) ++
        if(s.started == [],
          do: [],
          else: [
            {6,
             {:call, __MODULE__, :extract,
              [started_run(s), scope(), entity(), text(), frequency([{3, :ok}, {1, :busy}])]}}
          ]
        ) ++
        if(s.candidates == [],
          do: [],
          else: [
            {5, {:call, __MODULE__, :flow_save, [integer(0, length(s.candidates) - 1)]}}
          ]
        )
    )
  end

  # A thread to rewind: mostly one with a turn that brought outside content in, or that
  # took a fork merged back.
  defp rewound(s) do
    case MapSet.to_list(s.outside) ++ Map.keys(s.merged) do
      [] -> thread()
      outside -> frequency([{4, elements(outside)}, {1, thread()}])
    end
  end

  # Who writes: mostly the thread whose turn started last, so that what a start decides
  # is seen before another command changes it.
  defp writer(%{started: []}), do: thread()

  defp writer(s) do
    {latest, _run} = List.last(s.started)
    frequency([{2, latest}, {1, thread()}])
  end

  # A run that started, mostly the latest of a thread's conversation the plugin follows.
  defp started_run(s) do
    case for({t, [run | _]} <- s.runs, do: {t, run}) do
      [] -> elements(s.started)
      latest -> frequency([{3, elements(latest)}, {1, elements(s.started)}])
    end
  end

  def precondition(s, {:call, _, name, [index]}) when name in [:approve, :reject],
    do: index < length(s.pending)

  # A deleted thread runs no more turns, and drops none.
  def precondition(s, {:call, _, name, [t | _]}) when name in [:start_turn, :rewind],
    do: t not in s.gone

  def precondition(s, {:call, _, :stale, [_, index]}), do: index < s.set_aside
  def precondition(s, {:call, _, :edit, [at, _]}), do: Map.has_key?(s.facts, at)
  def precondition(s, {:call, _, :extract, [run | _]}), do: run in s.started
  def precondition(s, {:call, _, :flow_save, [index]}), do: index < length(s.candidates)
  def precondition(_s, _call), do: true

  def next_state(s, _result, {:call, _, name, args}), do: step(s, name, args) |> elem(0)

  # `{state, outcome}`: the model after a command, and what the command answers.
  # A start the feed may have sent before events it dropped is followed by events of
  # the thread the plugin never heard.
  # A delegated thread starts with what its parent took in, and keeps it through its own
  # new conversations. A new conversation starts afresh, but the threads the thread
  # delegated, those it delegates later included, took in what the earlier ones did, and
  # so does a conversation handed them, or one another provider goes on with.
  # What the plugin does not know of a thread is judged as its turn starts: all of it, or
  # the forks its turns took unheard.
  defp step(s, :start_turn, [t, conversation, outside_before?, run, fork, instance]) do
    new? = conversation == true
    s = if outside_before?, do: %{s | outside: MapSet.put(s.outside, t)}, else: s
    s = if fork, do: takes(s, t, fork, run), else: s
    brought? = fork != nil and reached?(s, [{:merged, fork}])

    known = s.threads[t]
    was_unshown? = MapSet.member?(s.unshown, t)
    unfollowed? = known == nil or MapSet.member?(s.unfollowed, t)

    again? =
      not new? and
        (conversation == :handed_history or Map.get(s.instance, t, instance) != instance)

    merged = Map.get(s.merged, t, [])
    unheard = Enum.reject(merged -- Map.get(s.knew, t, []), &(elem(&1, 1) == run))

    judged =
      cond do
        known == nil or (new? and unfollowed?) or again? -> :all
        unheard != [] -> unheard
        true -> nil
      end

    # A new conversation's runs, or one the plugin did not follow, start with this one.
    runs = if new? or known == nil, do: [], else: s.runs[t] || []

    s = %{
      s
      | runs: Map.put(s.runs, t, Enum.take([run | runs], 20)),
        started: s.started ++ [{t, run}],
        seq: s.seq + 1,
        knew: Map.put(s.knew, t, merged),
        instance: Map.put(s.instance, t, instance),
        unfollowed: MapSet.delete(s.unfollowed, t)
    }

    unsure? = s.unsure > 0
    parent = @parents[t]

    inherits? =
      MapSet.member?(s.inherited, t) or
        (parent != nil and hands_on?(s, parent))

    s = if inherits?, do: %{s | inherited: MapSet.put(s.inherited, t)}, else: s
    s = if unsure?, do: %{s | missed: MapSet.put(s.missed, t)}, else: s

    s =
      cond do
        new? and known == :tainted ->
          s = passed(s, t, if(was_unshown?, do: :unshown, else: :shown))
          if unsure?, do: s, else: clean(s, t)

        new? or known == nil ->
          clean(s, t)

        true ->
          s
      end

    s =
      cond do
        unsure? or inherits? -> taint(s, t, :unshown)
        brought? -> taint(s, t, :shown)
        again? and is_map_key(s.passed, t) -> taint(s, t, s.passed[t])
        true -> s
      end

    s =
      case judge(judging(s, t), t, judged) do
        nil when judged != nil -> leak(s, t, if(judged == :all, do: merged, else: judged))
        nil -> s
        shown when new? -> s |> passed(t, shown) |> pass_on(t)
        shown -> taint(s, t, shown)
      end

    {heard(s), :ok}
  end

  defp step(s, :tool, [t, tool]) do
    if @tools[tool], do: {heard(taint(s, t, :shown)), :ok}, else: {heard(s), :ok}
  end

  defp step(s, :delete_thread, [t]), do: {%{s | gone: MapSet.put(s.gone, t)}, :ok}

  # What the turns a rewind dropped brought in, forks merged back included, left the
  # thread's conversation, not those of the threads it reached before.
  defp step(s, :rewind, [t]) do
    took = for {_fork, run} <- Map.get(s.merged, t, []), into: s.undone, do: run
    s = %{s | undone: took}

    if MapSet.member?(s.outside, t),
      do: {%{s | outside: MapSet.delete(s.outside, t), dropped: MapSet.put(s.dropped, t)}, :ok},
      else: {s, :ok}
  end

  defp step(s, :run_unheard, [t, true]), do: {%{s | busy: MapSet.put(s.busy, t)}, :ok}
  defp step(s, :run_unheard, [t, false]), do: {%{s | busy: MapSet.delete(s.busy, t)}, :ok}

  defp step(s, :unheard_merge, [fork, run]),
    do: {%{takes(s, @sources[fork], fork, run) | seq: s.seq + 1}, :ok}

  # The event carrying the drop, and the `waiting` behind it, may have been sent first.
  defp step(s, :dropped, [waiting]),
    do: {heard(%{missed(s) | unsure: max(s.unsure, waiting + 1)}), :ok}

  # What the feed held is lost, and what was sent while there was none.
  defp step(s, :feed_restart, []), do: {%{missed(s) | unsure: 0}, :ok}

  defp step(%{held: true} = s, name, _args)
       when name in [
              :write,
              :add,
              :delete,
              :forget,
              :approve,
              :reject,
              :edit,
              :extract,
              :flow_save
            ],
       do: {s, :error}

  defp step(s, :write, [t, scope, entity, text, fed]) do
    if fed == :ok and trusts?(s, t),
      do: {remember(s, {scope, entity}, @kept[text], "agent"), :kept},
      else: {%{s | pending: s.pending ++ [{scope, entity, @kept[text]}]}, :pending}
  end

  # A flow reads a run as an agent's write is kept: from a thread the plugin may trust,
  # still there, and only a run of the conversation it follows now, not rewound since.
  defp step(s, :extract, [{t, run}, scope, entity, text, fed]) do
    kept? = t not in s.gone and run not in s.undone

    if fed == :ok and trusts?(s, t) and run in (s.runs[t] || []) and kept?,
      do: {%{s | candidates: s.candidates ++ [{scope, entity, @kept[text], true}]}, :ok},
      else: {s, :skip}
  end

  defp step(s, :flow_save, [index]) do
    case Enum.at(s.candidates, index) do
      {scope, entity, content, true} -> {remember(s, {scope, entity}, content, "flow"), :ok}
      _forgotten -> {s, :error}
    end
  end

  defp step(s, :add, [scope, entity, text]) do
    if exists?(s, scope),
      do: {remember(s, {scope, entity}, @kept[text], "human-approved"), :ok},
      else: {s, :error}
  end

  defp step(s, :delete, [scope, entity]) do
    if exists?(s, scope),
      do: {%{s | facts: Map.delete(s.facts, {scope, entity})}, :ok},
      else: {s, :error}
  end

  # Nothing of a forgotten scope remains, what waits for it included, in flows too.
  defp step(s, :forget, [scope]),
    do:
      {%{
         s
         | facts: Map.reject(s.facts, fn {{key, _}, _} -> key == scope end),
           pending: Enum.reject(s.pending, &(elem(&1, 0) == scope)),
           candidates:
             Enum.map(s.candidates, fn
               {^scope, entity, content, _live?} -> {scope, entity, content, false}
               candidate -> candidate
             end)
       }, :ok}

  defp step(s, :approve, [index]) do
    {{scope, entity, content}, pending} = List.pop_at(s.pending, index)
    {remember(%{s | pending: pending}, {scope, entity}, content, "human-approved"), :ok}
  end

  defp step(s, :reject, [index]), do: {%{s | pending: List.delete_at(s.pending, index)}, :ok}

  defp step(s, :edit, [at, text]) do
    [_ | rest] = s.facts[at]
    {put_in(s.facts[at], [{@kept[text], "human-approved"} | rest]), :ok}
  end

  # The plugin forgets the threads it followed; memory stays.
  defp step(s, :restart, []),
    do:
      {%{
         s
         | threads: %{},
           runs: %{},
           unsure: 0,
           inherited: MapSet.new(),
           passed: %{},
           unfollowed: MapSet.new(),
           unshown: MapSet.new(),
           missed: MapSet.new(),
           leaked: MapSet.new(),
           knew: %{},
           instance: %{}
       }, :ok}

  defp step(s, :restart_unreadable, []),
    do:
      {%{
         initial_state()
         | held: true,
           set_aside: s.set_aside + length(s.pending),
           started: s.started,
           seq: s.seq,
           candidates: s.candidates,
           outside: s.outside,
           dropped: s.dropped,
           gone: s.gone,
           busy: s.busy,
           merged: s.merged,
           undone: s.undone
       }, :ok}

  # Held or not, a proposal of memory set aside is no proposal here.
  defp step(s, :stale, [_action, _index]), do: {s, :error}
  defp step(%{held: true} = s, :read_again, []), do: {s, :error}
  defp step(s, :read_again, []), do: {s, :ok}
  # Memory started afresh knows nothing of what the memory set aside forgot, so no
  # candidate read before is saved to it.
  defp step(%{held: true} = s, :start_afresh, []),
    do:
      {%{
         s
         | held: false,
           candidates: Enum.map(s.candidates, &put_elem(&1, 3, false))
       }, :ok}

  defp step(s, :start_afresh, []), do: {s, :ok}

  defp heard(s), do: %{s | unsure: max(s.unsure - 1, 0)}

  # A thread took in outside content, and with it each thread it delegated that the
  # plugin follows, and theirs. One the plugin never heard start is not followed.
  # `shown?` is whether a turn of its own shows it.
  defp taint(s, t, shown?) do
    if s.threads[t] == :tainted do
      s
    else
      s = if shown? == :unshown, do: %{s | unshown: MapSet.put(s.unshown, t)}, else: s

      s =
        if Map.has_key?(s.threads, t),
          do: s,
          else: %{s | unfollowed: MapSet.put(s.unfollowed, t)}

      pass_on(put_in(s.threads[t], :tainted), t)
    end
  end

  # Each thread `t` delegated that the plugin follows, and theirs, took in what it did,
  # for as long as the plugin knows them.
  defp pass_on(s, t) do
    for {child, ^t} <- @parents,
        Map.has_key?(s.threads, child),
        not MapSet.member?(s.inherited, child),
        reduce: s do
      s ->
        %{s | inherited: MapSet.put(s.inherited, child)}
        |> taint(child, :unshown)
        |> pass_on(child)
    end
  end

  # A thread judged clean whose dropped turns took outside content in, by themselves or
  # from the forks they took: the threads it delegated may have it from them, though its
  # own conversation does not.
  defp leak(s, t, merges) do
    undone = for {fork, run} <- merges, run in s.undone, do: {:merged, fork}

    if MapSet.member?(s.dropped, t) or reached?(judging(s, t), undone),
      do: pass_on(%{s | leaked: MapSet.put(s.leaked, t)}, t),
      else: s
  end

  # Whether a thread took in what the ones it reached have from it.
  defp hands_on?(s, t),
    do: s.threads[t] == :tainted or is_map_key(s.passed, t) or MapSet.member?(s.leaked, t)

  defp clean(s, t),
    do: %{put_in(s.threads[t], :clean) | unshown: MapSet.delete(s.unshown, t)}

  # What no turn shows stays the reason, whatever a turn shows besides.
  defp passed(s, t, shown?),
    do: %{s | passed: Map.update(s.passed, t, shown?, &if(&1 == :unshown, do: &1, else: shown?))}

  defp takes(s, t, fork, run),
    do: %{s | merged: Map.update(s.merged, t, [{fork, run}], &[{fork, run} | &1])}

  # While the plugin judges a thread it does not know it, should what reached it lead back
  # there: its own fork merged back, as these have no ordinals to tell it was later.
  defp judging(s, t), do: %{s | unfollowed: MapSet.put(s.unfollowed, t)}

  # What the plugin finds of a thread it does not know all of: `:shown` by the thread's own
  # turns, or by a merge-back they took, `:unshown`, or nil when nothing came in.
  defp judge(_s, _t, nil), do: nil

  defp judge(s, t, :all) do
    cond do
      MapSet.member?(s.outside, t) -> :shown
      reached?(s, source(t)) -> :unshown
      true -> judge(s, t, Map.get(s.merged, t, []))
    end
  end

  defp judge(s, _t, merges) do
    forks = for {fork, run} <- merges, run not in s.undone, do: {:merged, fork}
    if reached?(s, forks), do: :shown
  end

  # Whether outside content reached a thread through these: the source of a fork
  # (`:fork`), whose copied turns show what its own calls took in, a thread that
  # delegated (`:delegated`), or a fork merged back (`:merged`). What one does not settle
  # is up to those that reached it in turn.
  defp reached?(s, edges, seen \\ [])
  defp reached?(_s, [], _seen), do: false

  defp reached?(s, [{how, t} = edge | edges], seen) do
    if edge in seen do
      reached?(s, edges, seen)
    else
      case took_in(s, how, t) do
        true -> true
        false -> reached?(s, edges, [edge | seen])
        nil -> reached?(s, before(s, t) ++ edges, [edge | seen])
      end
    end
  end

  defp before(s, t) do
    delegator = if parent = @parents[t], do: [{:delegated, parent}], else: []
    source(t) ++ delegator ++ for {fork, _run} <- Map.get(s.merged, t, []), do: {:merged, fork}
  end

  defp source(t), do: if(source = @sources[t], do: [{:fork, source}], else: [])

  # A source the plugin knows was tainted some other way than by a call of its own passes
  # that on, and so does one that is gone.
  defp took_in(s, :fork, t) do
    if MapSet.member?(s.gone, t) or MapSet.member?(s.inherited, t) or
         MapSet.member?(s.unshown, t) or MapSet.member?(s.missed, t) or
         s.passed[t] == :unshown,
       do: true
  end

  # A thread the plugin follows has told all it knows; one it does not is judged by its
  # turns, dropped by a rewind or not, which are not all there while it runs. A fork that
  # is gone, or runs a turn, may have taken in anything.
  defp took_in(s, how, t) do
    away? = MapSet.member?(s.gone, t) or MapSet.member?(s.busy, t)

    cond do
      how == :merged and away? -> true
      hands_on?(s, t) -> true
      followed?(s, t) and lineage_followed?(s, t) -> false
      away? or MapSet.member?(s.outside, t) or MapSet.member?(s.dropped, t) -> true
      true -> nil
    end
  end

  defp followed?(s, t), do: Map.has_key?(s.threads, t) and not MapSet.member?(s.unfollowed, t)

  defp trusts?(s, t), do: not s.held and s.threads[t] == :clean and lineage_followed?(s, t)

  # Every thread up the lineage is one the plugin follows.
  defp lineage_followed?(s, t) do
    case @parents[t] do
      nil ->
        true

      parent ->
        followed?(s, parent) and lineage_followed?(s, parent)
    end
  end

  defp missed(s) do
    clean = for {t, :clean} <- s.threads, into: MapSet.new(), do: t

    %{
      s
      | threads: Map.new(s.threads, &{elem(&1, 0), :tainted}),
        unshown: MapSet.union(s.unshown, clean),
        missed: MapSet.new(Map.keys(s.threads))
    }
  end

  # A fact the entity holds word for word is not added again.
  defp remember(s, at, content, tier) do
    facts = s.facts[at] || []

    if Enum.any?(facts, &(elem(&1, 0) == content)),
      do: s,
      else: put_in(s.facts[at], facts ++ [{content, tier}])
  end

  # The user's memory always is; a project's while it holds something.
  defp exists?(s, scope),
    do: scope == "user" or Enum.any?(Map.keys(s.facts), &(elem(&1, 0) == scope))

  def postcondition(s, {:call, _, name, args}, result) do
    {next, outcome} = step(s, name, args)
    state = :sys.get_state(Memory)

    answered?(outcome, result) and facts(state.graph) == next.facts and
      pending(state.graph) == next.pending and state.held != nil == next.held and
      trusted() == for({t, [_ | _]} <- next.runs, trusts?(next, t), do: t) and
      not (JSON.encode!(state.graph) =~ "ghp_") and on_disk?(state) and
      (name != :start_afresh or not s.held or unreadable_kept?(result)) and fresh_id?(result)
  end

  # The threads the plugin would keep a finished run of, as a flow asks: a read, so that
  # every thread is looked at after every command, not only those that write.
  defp trusted do
    for {t, %{"runs" => [%{"runId" => run} | _]}} <- :sys.get_state(Memory).threads,
        match?({:ok, _}, GenServer.call(Memory, {:inspect_thread, t, run, :ok})),
        do: t
  end

  # A proposal's id was never another's, before starting afresh or after.
  defp fresh_id?({:ok, %{"pending" => id}}) do
    issued = Process.get(:issued)
    Process.put(:issued, MapSet.put(issued, id))
    not MapSet.member?(issued, id)
  end

  defp fresh_id?(_result), do: true

  defp answered?(:kept, {:ok, answer}), do: Map.has_key?(answer, "created")
  defp answered?(:pending, {:ok, answer}), do: is_binary(answer["pending"])
  defp answered?(:ok, result), do: result == :ok or match?({:ok, _}, result)
  defp answered?(:skip, result), do: match?({:skip, reason} when is_binary(reason), result)
  defp answered?(:error, result), do: match?({:error, message} when is_binary(message), result)
  defp answered?(_outcome, _result), do: false

  defp facts(graph) do
    for {key, scope} <- graph["scopes"],
        {name, entity} <- scope["entities"],
        entity["observations"] != [],
        into: %{},
        do: {{key, name}, Enum.map(entity["observations"], &{&1["content"], &1["tier"]})}
  end

  defp pending(graph) do
    for p <- graph["pending"],
        entity <- p["input"]["entities"],
        content <- entity["observations"],
        do: {p["scope"], entity["name"], content}
  end

  # Memory that is not held is on disk as the server has it, once it has changed.
  defp on_disk?(%{held: held}) when held != nil, do: true

  defp on_disk?(state) do
    case File.read(file()) do
      {:ok, text} ->
        JSON.decode!(text) == state.graph

      {:error, :enoent} ->
        Map.delete(state.graph, "gen") == Map.delete(HalC2Plugins.Memory.Graph.new(), "gen")
    end
  end

  # The file set aside is the one memory could not read, and every file set aside
  # before is still there as it was.
  defp unreadable_kept?({:ok, %{"keptAs" => "memory.json.unreadable-" <> _ = kept}}) do
    dir = Path.dirname(file())
    Process.put(:kept, [unreadable() | Process.get(:kept)])

    aside =
      for name <- File.ls!(dir),
          String.starts_with?(name, "memory.json.unreadable-"),
          into: MapSet.new(),
          do: File.read!(Path.join(dir, name))

    File.read(Path.join(dir, kept)) == {:ok, unreadable()} and
      Enum.all?(Process.get(:kept), &MapSet.member?(aside, &1))
  end

  defp unreadable_kept?(_result), do: false

  defp unreadable, do: "not memory #{Process.get(:unreadable)}"

  defp file, do: Path.join(HalC2.Plugins.Host.data_dir("memory"), "memory.json")

  # --- the commands -----------------------------------------------------------------------

  # The turn starts in the feed, once the host has an earlier turn that called a tool
  # bringing outside content in, and the fork merged back that this one takes.
  def start_turn(t, conversation, outside_before?, run, fork, instance) do
    if outside_before?, do: earlier_turn(t, "before-" <> run)
    if fork, do: unheard_merge(fork, run)

    observed(%{
      "type" => "turn.started",
      "threadId" => t,
      "runId" => run,
      "provider" => instance,
      "instanceId" => instance,
      "model" => "gpt-5.4",
      "newConversation" => conversation != false,
      "handedHistory" => conversation == :handed_history
    })
  end

  defp observed(event), do: fed(fn -> Memory.observe(event, %{}) end)

  defp grant do
    {settings, version} = HalC2.Settings.get()

    memory = %{"enabled" => true, "granted" => ["turns:observe"], "settings" => %{}}
    settings = Map.put(settings, "plugins", %{"memory" => memory})
    {:ok, _} = HalC2.Settings.put(settings, version, :host)
  end

  defp create_thread(t) do
    lineage =
      cond do
        parent = @parents[t] ->
          %{"parentThreadId" => parent, "relationshipToParent" => "subagent"}

        source = @sources[t] ->
          %{"parentThreadId" => source, "relationshipToParent" => "fork"}

        true ->
          %{"parentThreadId" => nil, "relationshipToParent" => nil}
      end

    commit(t, [{"thread", t, %{"s" => %{"id" => t, "lineage" => lineage}}}])
  end

  defp earlier_turn(t, run) do
    ordinal = System.unique_integer([:positive, :monotonic])
    ended = %{"id" => run, "ordinal" => ordinal, "status" => "completed"}
    call = %{"runId" => run, "ordinal" => 1, "type" => "dynamic_tool", "toolName" => "WebFetch"}
    commit(t, [{"run", run, %{"s" => ended}}, {"turn-item", "i-" <> run, %{"s" => call}}])
  end

  # The thread goes back to before the turns it ran, which its store keeps, those that took
  # a fork merged back included.
  def rewind(t) do
    {:ok, {runs, transfers}} =
      HalC2.Streams.read(t, fn stream ->
        list = &HalC2.StreamState.list(stream, &1)
        {:ok, {list.("run"), list.("context-transfer")}}
      end)

    took =
      for %{"targetRunId" => run} <- transfers,
          do: %{"id" => run, "ordinal" => System.unique_integer([:positive, :monotonic])}

    before = for %{"id" => "before-" <> _} = run <- runs, do: run
    dropped = Enum.map(before ++ took, &Map.put(&1, "status", "rolled_back"))
    commit(t, for(run <- dropped, do: {"run", run["id"], %{"s" => run}}))
  end

  # The fork's source takes it merged back, in a run the plugin does not hear start.
  def unheard_merge(fork, run) do
    transfer = %{
      "id" => "m-" <> run,
      "type" => "merge_back",
      "status" => "consumed",
      "sourceThreadId" => fork,
      "targetThreadId" => @sources[fork],
      "targetRunId" => run
    }

    commit(@sources[fork], [{"context-transfer", "m-" <> run, %{"s" => transfer}}])
  end

  # A run of the thread's that calls nothing, under way or ended.
  def run_unheard(t, under_way?) do
    status = if under_way?, do: "running", else: "completed"
    run = %{"id" => "unheard-" <> t, "ordinal" => 0, "status" => status}
    commit(t, [{"run", run["id"], %{"s" => run}}])
  end

  def delete_thread(t),
    do: commit(t, [{"thread", t, %{"s" => %{"deletedAt" => "2026-12-26T00:00:00.000Z"}}}])

  defp commit(t, changes) do
    {:ok, _} = HalC2.Streams.commit(t, :thread, changes)
    :ok
  end

  def tool(t, tool),
    do: observed(Map.merge(%{"type" => "turn.item", "threadId" => t}, item(tool)))

  defp item(:web_search_item), do: %{"itemType" => "web_search"}
  defp item(tool), do: %{"tool" => tool}

  def dropped(waiting) do
    event = %{
      "type" => "turn.item",
      "threadId" => "t0",
      "tool" => "Read",
      "dropped" => 1,
      "waiting" => waiting
    }

    observed(event)
  end

  # The feed goes down, and a new one starts.
  def feed_restart do
    old = Process.get(:feed)
    ref = Process.monitor(old)
    Process.exit(old, :kill)

    receive do
      {:DOWN, ^ref, :process, ^old, _} -> :ok
    end

    Process.put(:feed, feed())
    :ok
  end

  defp feed, do: spawn(fn -> feed_loop() end)

  defp feed_loop do
    receive do
      {:run, fun, from, ref} ->
        send(from, {ref, fun.()})
        feed_loop()
    end
  end

  # Runs `fun` in the feed; a feed that crashed doing it answers with how.
  defp fed(fun) do
    feed = Process.get(:feed)
    ref = Process.monitor(feed)
    send(feed, {:run, fun, self(), ref})

    receive do
      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, :process, _, reason} ->
        {:crashed, reason}
    end
  end

  # As the write tools call the server once the input passed the graph's check.
  def write(t, scope, entity, text, fed) do
    change = %{"entities" => [%{"name" => entity, "type" => "service", "observations" => [text]}]}
    {:ok, input, _} = HalC2Plugins.Memory.Graph.check("create", change)
    by = %{"threadId" => t, "threadTitle" => t}
    GenServer.call(Memory, {:write, t, fed, scope, @titles[scope], "create", input, by})
  end

  # As `memory.extract` reads a finished run, with the turn feed caught up or not; what it
  # read waits for `flow_save/1`.
  def extract({t, run}, scope, entity, text, fed) do
    with {:ok, info} <- GenServer.call(Memory, {:inspect_thread, t, run, fed}),
         {:ok, _answer} <- Memory.turn_answer(t, run) do
      {:ok, info}
    end
    |> case do
      {:ok, info} ->
        change = %{
          "entities" => [%{"name" => entity, "type" => "service", "observations" => [text]}]
        }

        {:ok, input, _} = HalC2Plugins.Memory.Graph.check("create", change)
        by = %{"threadId" => t, "provider" => info["provider"], "tier" => "flow"}
        candidate = {scope, @titles[scope], input, by, info["mark"]}
        Process.put(:candidates, Process.get(:candidates) ++ [candidate])
        {:ok, info}

      {:error, {:gone, message}} ->
        {:skip, message}

      other ->
        other
    end
  end

  # As `memory.save` saves what a flow read, with no person's approval.
  def flow_save(index) do
    {scope, title, input, by, mark} = Enum.at(Process.get(:candidates), index)
    Memory.flow_save(scope, title, "create", input, by, mark)
  end

  def add(scope, entity, text),
    do: Memory.call("add", %{"key" => scope, "entity" => entity, "content" => text}, %{})

  def delete(scope, entity),
    do: Memory.call("delete", %{"key" => scope, "entities" => [entity]}, %{})

  def forget(scope), do: Memory.call("forget", %{"key" => scope}, %{})
  def approve(index), do: Memory.call("approve", %{"id" => proposal(index)}, %{})
  def reject(index), do: Memory.call("reject", %{"id" => proposal(index)}, %{})

  def edit({scope, entity}, text) do
    graph = :sys.get_state(Memory).graph
    [first | _] = graph["scopes"][scope]["entities"][entity]["observations"]
    Memory.call("edit", %{"key" => scope, "id" => first["id"], "content" => text}, %{})
  end

  def restart, do: HalC2.Prop.restart_service(Memory)

  def restart_unreadable do
    waiting = Enum.map(:sys.get_state(Memory).graph["pending"], & &1["id"])
    Process.put(:set_aside, Process.get(:set_aside) ++ waiting)
    Process.put(:unreadable, Process.get(:unreadable) + 1)
    HalC2.Prop.restart_service(Memory, fn -> File.write!(file(), unreadable()) end)
  end

  # The page's approve or reject of the `index`th proposal waiting when memory was set aside.
  def stale(action, index),
    do: Memory.call(action, %{"id" => Enum.at(Process.get(:set_aside), index)}, %{})

  def read_again, do: Memory.call("readAgain", %{}, %{})
  def start_afresh, do: Memory.call("startAfresh", %{}, %{})

  # The id of the `index`th proposal waiting, or one that is not there while held.
  defp proposal(index) do
    case Enum.at(:sys.get_state(Memory).graph["pending"], index) do
      %{"id" => id} -> id
      nil -> "p0"
    end
  end
end
