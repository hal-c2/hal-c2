defmodule HalC2.PullRequestDiscoveryPropTest do
  @moduledoc """
  A state machine over `HalC2.PullRequests.Discovery` and the GitHub reads it makes
  through `HalC2.PullRequests.Branches`: three threads in one GitHub repository, two in
  worktrees of their own (whose checkouts can be removed) and one in the project folder,
  on branches whose pull requests open and merge, forks opening pull requests from
  branches of the same names, merged pull requests a branch look-up stops finding, threads
  switching branch, the user settling and unsettling threads, automatic settlement
  (`HalC2.Orchestration.Settlement`) sweeping, the MC restarting, summary reads failing
  and coming back, and the minute sweep, with a client in the foreground or none. Some
  branches had a pull request that merged before the threads were made, which may be
  checked out onto a thread's branch; and a subagent's thread works on a branch of its
  own. A pull request's summary names its head branch, or (for some) leaves it out. The
  model checks what the sweeps promise
  (`features/mc/orchestration/pull-request-links.feature`,
  `features/threads/pull-request-links.feature`,
  `features/mc/orchestration/auto-settle.feature`):

  - a sweep reads the repository's open pull requests once, however many threads and
    worktrees it has;
  - a branch is asked about on its own only when it shows no open pull request, and
    not at all once nothing has changed for two sweeps;
  - a thread on a branch with an open pull request records it;
  - a fork's pull request is never a thread's, though its branch has the same name;
  - a branch is looked up from the thread's worktree while that is a checkout, and from
    the project folder otherwise;
  - a thread only ever shows a pull request of the branch it is on;
  - a thread in the project folder keeps a merged pull request its branch look-up no
    longer finds while the summary names its branch as the head, and lets it go when the
    summary leaves the head out or the thread is on another branch; a thread in a worktree
    keeps nothing its look-up does not find;
  - while summaries cannot be read, a thread in the project folder keeps the pull
    request it showed, though its branch no longer finds it, and lets one of a branch it
    left go once they can be read again, settled or not;
  - a pull request that merged before the threads were made is only shown by a thread
    whose checkout it was checked out onto, or that showed it already;
  - a minute that passes with no client in the foreground asks the host nothing;
  - a subagent's thread is never swept: it shows what its branch answered when it last
    changed;
  - a settled thread is looked at only when it changes, or until it could be decided;
  - once the MC has restarted, every unsettled thread shows exactly what its branch
    answers, and a settled one left undecided before it is still decided after;
  - automatic settlement settles a thread from the merged pull request it records once
    that pull request's summary can be read, unless its branch shows an open one, and
    holds every thread while summaries cannot be read (or have no head to give).
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration
  alias HalC2.Orchestration.Settlement
  alias HalC2.PullRequests.{Branches, Discovery}

  @moduletag timeout: :infinity

  @threads ["t1", "t2", "t3"]
  # The threads in worktrees of their own; t3 works in the project folder.
  @worktrees ["t1", "t2"]
  @branches ["a", "b", "c"]
  # A subagent's thread, in a worktree of its own on a branch no other thread takes.
  @sub "t4"
  @sub_branch "d"
  # The threads that may settle: t2 never does (auto-settle is off for it), so every
  # sweep reads the repository.
  @settleable ["t1", "t3"]
  @url "https://github.com/acme/widgets/pull/"
  @fake_gh Path.expand("../../test/support/fake_gh.py", __DIR__)

  property "a sweep reads each repository once and asks a branch alone only when it must",
    numtests: HalC2.Prop.numtests(30),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            {history, state, result} = run(cmds)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # The walk the random runs rarely take: a settled thread in the project folder left
  # undecided (its branch switched while summaries could not be read) across a restart,
  # then decided once they can be.
  test "a settled thread left undecided before a restart is decided after it" do
    cmds =
      [
        open: ["c", 1, :known],
        sweep: [],
        user_settle: ["t3"],
        fail_summaries: [true],
        switch: ["t3", "a"],
        restart: [],
        fail_summaries: [false],
        sweep: []
      ]
      |> Enum.with_index(1)
      |> Enum.map(fn {{name, args}, n} -> {:set, {:var, n}, {:call, __MODULE__, name, args}} end)

    {history, state, result} = run(cmds)
    assert result == :ok, HalC2.Prop.report(cmds, history, state, result)
  end

  defp run(cmds) do
    home = HalC2.Prop.scratch_home("pull-request-discovery")
    world = :ets.new(:world, [:public])
    clock = :atomics.new(1, signed: true)
    :persistent_term.put({__MODULE__, :world}, {world, clock, home})
    HalC2.Prop.put_env(:github_clock, fn -> :atomics.get(clock, 1) end)

    # What reaches `gh` itself is the summaries of pull requests a thread would move
    # off, answered from the world (`summaries/0`); anything else fails.
    File.ln_s!(@fake_gh, Path.join(home, "gh"))
    HalC2.Prop.put_env(:gh_command, Path.join(home, "gh"))
    HalC2.Prop.put_system_env("FAKE_GH_RULES", Path.join(home, "rules.json"))
    HalC2.Prop.put_system_env("FAKE_GH_LOG", Path.join(home, "gh.jsonl"))
    summaries()

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Settings,
      HalC2.BackgroundPolicy,
      {Branches, fetch: &fetch/2, fetch_open: &fetch_open/3}
    ])

    setup_project(home)

    for {id, branch} <- Enum.zip(@threads, @branches) ++ [{@sub, @sub_branch}] do
      {:ok, _} =
        Orchestration.dispatch(
          Map.merge(
            %{
              "type" => "thread.create",
              "threadId" => id,
              "projectId" => "p1",
              "title" => id,
              "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
              "branch" => branch
            },
            if(id in [@sub | @worktrees], do: %{"worktreePath" => worktree(home, id)}, else: %{})
          )
        )
    end

    {:ok, _} =
      HalC2.Streams.commit(@sub, :thread, [
        {"thread", @sub,
         %{
           "s" => %{
             "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => "t1"}
           }
         }}
      ])

    for id <- ["t2", @sub] do
      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "thread.auto-settle.set",
          "threadId" => id,
          "enabled" => false
        })
    end

    flush()
    {:ok, _} = Supervisor.start_child(HalC2.Prop.Services, {Discovery, interval: nil})

    outcome = run_commands(__MODULE__, cmds)
    HalC2.Prop.stop_services()
    :ets.delete(world)
    outcome
  end

  defp setup_project(home) do
    root = root(home)
    File.mkdir_p!(root)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: root)

    {_, 0} =
      System.cmd("git", ~w(remote add origin https://github.com/acme/widgets.git), cd: root)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "title" => "p1",
        "workspaceRoot" => root
      })

    :ok = HalC2.Streams.flush_shell("p1")

    for id <- [@sub | @worktrees] do
      File.mkdir_p!(worktree(home, id))
      {_, 0} = System.cmd("git", ~w(init -q -b main), cd: worktree(home, id))
    end
  end

  defp root(home), do: Path.join(home, "p1")
  defp worktree(home, id), do: Path.join(home, "wt/#{id}")

  # --- GitHub, as Branches asks it --------------------------------------------------

  # The branch's newest pull request, as asked from checkout `cwd`.
  def fetch(cwd, branch) do
    {world, _, _} = :persistent_term.get({__MODULE__, :world})
    :ets.insert(world, {{:asked, System.unique_integer([:monotonic])}, {cwd, branch}})

    # `gh pr list --head` matches a fork's branch too; the repository's own comes first.
    own =
      if :ets.member(world, {:forgot, branch}), do: [], else: :ets.lookup(world, {:pr, branch})

    case {own, :ets.lookup(world, {:fork, branch})} do
      {[{_, {number, state, _head}}], _} -> {:ok, finished(pull(number, branch, state))}
      {[], [{_, number}]} -> {:ok, fork_pull(number, branch)}
      {[], []} -> {:ok, nil}
    end
  end

  def fetch_open(_cwd, "github.com", "acme/widgets") do
    {world, _, _} = :persistent_term.get({__MODULE__, :world})
    :ets.update_counter(world, :open_reads, 1, {:open_reads, 0})

    pulls =
      for {{:pr, branch}, {number, "open", _head}} <- :ets.tab2list(world),
          do: pull(number, branch, "open")

    forks = for {{:fork, branch}, number} <- :ets.tab2list(world), do: fork_pull(number, branch)
    {:ok, %{pulls: forks ++ pulls, complete: true}}
  end

  defp pull(number, branch, state),
    do: %{"number" => number, "url" => "#{@url}#{number}", "state" => state, "headRef" => branch}

  # When the host says a merged pull request merged: before the threads were made for one
  # that had (`had_merged/3`), else after.
  defp finished(%{"state" => "merged", "headRef" => branch} = pull) do
    {world, _, _} = :persistent_term.get({__MODULE__, :world})
    at = if :ets.member(world, {:old, branch}), do: "2020", else: "2030"
    Map.put(pull, "mergedAt", "#{at}-01-01T00:00:00Z")
  end

  defp finished(pull), do: pull

  defp fork_pull(number, branch),
    do: number |> pull(branch, "open") |> Map.put("crossRepository", true)

  # The summaries `gh` answers: every pull request of the repository, its head branch
  # left out where the world says it is unknown (GitHub's reading then has none).
  # While the world is failing, `gh` answers no summary read: it fails.
  defp summaries do
    {world, _, home} = :persistent_term.get({__MODULE__, :world})

    nodes =
      for {{:pr, branch}, {number, state, head}} <- :ets.tab2list(world), into: %{} do
        {"acme/widgets##{number}",
         %{
           "number" => number,
           "title" => "PR #{number}",
           "url" => "#{@url}#{number}",
           "state" => String.upcase(state),
           "isDraft" => false,
           "headRefName" => if(head == :known, do: branch),
           "baseRefName" => "main",
           "updatedAt" => "2030-01-01T00:00:00Z",
           "mergedAt" => if(state == "merged", do: "2030-01-01T00:00:00Z"),
           "closedAt" => if(state == "merged", do: "2030-01-01T00:00:00Z"),
           "author" => %{"login" => "octocat"},
           "commits" => %{"nodes" => []},
           "comments" => %{"nodes" => []},
           "reviews" => %{"nodes" => []}
         }}
      end

    rules =
      if :ets.member(world, :failing),
        do: [],
        else: [
          %{"args" => ["api graphql"], "stdin" => ["PullRequestSummaries"], "summaries" => nodes}
        ]

    File.write!(Path.join(home, "rules.json"), JSON.encode!(rules))
  end

  # --- model ----------------------------------------------------------------------

  # world: branch => {number, "open" | "merged", head}, head :known or :unknown to the
  # summary; forgotten: branches whose merged pull request a look-up no longer finds;
  # on: thread => branch; moved: threads that ever switched branch; switched: threads
  # that switched or were unsettled since the last sweep (their own look-up wrote them); changed: whether a thread switched since the last
  # sweep; quiet: sweeps since anything changed; forks: branch => a fork's open pull
  # request from a branch of that name; gone: worktree threads whose checkout was
  # removed; restarted: whether the MC restarted since the last sweep; failing: whether
  # summary reads fail; stale: project-folder threads that switched branch since the last
  # sweep that could read summaries, and so may still show their old branch's pull
  # request; old: branches whose pull request merged before the threads were made;
  # checked_out: {checkout, branch} pairs the branch's pull request was checked out
  # onto; sub: what the subagent's thread shows; sub_asked: what it showed when it last
  # had its branch asked about alone, `:never` when no such answer is held; last: what the last sweep returned (known only as the commands run).
  def initial_state,
    do: %{
      world: %{},
      forgotten: MapSet.new(),
      forks: %{},
      next: 1,
      on: Map.new(Enum.zip(@threads, @branches)),
      moved: MapSet.new(),
      switched: MapSet.new(),
      changed: false,
      quiet: 0,
      gone: MapSet.new(),
      restarted: false,
      failing: false,
      stale: MapSet.new(),
      old: MapSet.new(),
      checked_out: MapSet.new(),
      sub: nil,
      sub_asked: :never,
      last: nil
    }

  def command(state) do
    open = for {b, {_, "open", _}} <- state.world, do: b

    forgettable =
      for {b, {_, "merged", _}} <- state.world, not MapSet.member?(state.forgotten, b), do: b

    free = Enum.reject([@sub_branch | @branches], &Map.has_key?(state.world, &1))
    forkless = Enum.reject(@branches, &Map.has_key?(state.forks, &1))
    present = Enum.reject(@worktrees, &MapSet.member?(state.gone, &1))
    checkable = Enum.filter(@threads, &Map.has_key?(state.world, state.on[&1]))

    frequency(
      [
        {3, {:call, __MODULE__, :sweep, []}},
        {2, {:call, __MODULE__, :minute, [boolean()]}},
        {2, {:call, __MODULE__, :rename_subagent, []}},
        {2, {:call, __MODULE__, :switch, [oneof(@threads), oneof(@branches)]}},
        # A restart matters most while a thread in the project folder may be undecided.
        {if(state.failing and state.stale != MapSet.new(), do: 3, else: 1),
         {:call, __MODULE__, :restart, []}},
        {2, {:call, __MODULE__, :fail_summaries, [not state.failing]}},
        {1, {:call, __MODULE__, :user_settle, [oneof(@settleable)]}},
        {1, {:call, __MODULE__, :user_unsettle, [oneof(@settleable)]}},
        {2, {:call, __MODULE__, :auto_settle, []}}
      ] ++
        if(free != [],
          do: [
            {2, {:call, __MODULE__, :open, [oneof(free), state.next, oneof([:known, :unknown])]}},
            {1,
             {:call, __MODULE__, :had_merged,
              [oneof(free), state.next, oneof([:known, :unknown])]}}
          ],
          else: []
        ) ++
        if(checkable != [],
          do: [{1, {:call, __MODULE__, :check_out, [oneof(checkable)]}}],
          else: []
        ) ++
        if(open != [], do: [{2, {:call, __MODULE__, :merge, [oneof(open)]}}], else: []) ++
        if(forgettable != [],
          do: [{1, {:call, __MODULE__, :forget, [oneof(forgettable)]}}],
          else: []
        ) ++
        if(present != [],
          do: [{1, {:call, __MODULE__, :remove_checkout, [oneof(present)]}}],
          else: []
        ) ++
        if(forkless != [],
          do: [{1, {:call, __MODULE__, :fork, [oneof(forkless), state.next]}}],
          else: []
        )
    )
  end

  def precondition(state, {:call, _, name, [branch, number, _head]})
      when name in [:open, :had_merged],
      do: not Map.has_key?(state.world, branch) and number == state.next

  def precondition(state, {:call, _, :fork, [branch, number]}),
    do: not Map.has_key?(state.forks, branch) and number == state.next

  def precondition(state, {:call, _, :merge, [branch]}),
    do: match?({_, "open", _}, state.world[branch])

  def precondition(state, {:call, _, :forget, [branch]}),
    do:
      match?({_, "merged", _}, state.world[branch]) and
        not MapSet.member?(state.forgotten, branch)

  def precondition(state, {:call, _, :check_out, [thread]}),
    do: Map.has_key?(state.world, state.on[thread])

  def precondition(state, {:call, _, :remove_checkout, [thread]}),
    do: thread in @worktrees and not MapSet.member?(state.gone, thread)

  def precondition(_state, {:call, _, organize, [thread]})
      when organize in [:user_settle, :user_unsettle],
      do: thread in @settleable

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :open, [branch, number, head]}),
    do: %{
      state
      | world: Map.put(state.world, branch, {number, "open", head}),
        next: number + 1,
        quiet: 0
    }

  def next_state(state, _result, {:call, _, :had_merged, [branch, number, head]}),
    do: %{
      state
      | world: Map.put(state.world, branch, {number, "merged", head}),
        old: MapSet.put(state.old, branch),
        next: number + 1,
        quiet: 0
    }

  def next_state(state, _result, {:call, _, :check_out, [thread]}),
    do: %{
      state
      | checked_out: MapSet.put(state.checked_out, {place(state, thread), state.on[thread]})
    }

  # The subagent's thread is looked at, once. Its branch is asked about alone only when
  # it shows no open pull request and the thread has not had that answer as it is.
  def next_state(state, _result, {:call, _, :rename_subagent, []}) do
    case state.world[@sub_branch] do
      {n, "open", _} -> %{state | sub: n, sub_asked: :never}
      _ when state.sub_asked == state.sub -> state
      _ -> %{state | sub: finished_answer(state, state.sub), sub_asked: state.sub}
    end
  end

  def next_state(state, _result, {:call, _, :fork, [branch, number]}),
    do: %{state | forks: Map.put(state.forks, branch, number), next: number + 1, quiet: 0}

  def next_state(state, _result, {:call, _, :merge, [branch]}),
    do: %{state | world: Map.update!(state.world, branch, &put_elem(&1, 1, "merged")), quiet: 0}

  def next_state(state, _result, {:call, _, :forget, [branch]}),
    do: %{state | forgotten: MapSet.put(state.forgotten, branch), quiet: 0}

  def next_state(state, _result, {:call, _, :remove_checkout, [thread]}),
    do: %{state | gone: MapSet.put(state.gone, thread), quiet: 0}

  def next_state(state, _result, {:call, _, :restart, []}),
    do: %{state | restarted: true, sub_asked: :never, quiet: 0}

  def next_state(state, _result, {:call, _, :fail_summaries, [failing]}),
    do: %{state | failing: failing, quiet: 0}

  # Unsettling asks the thread's branch afresh, as switching does. Settling asks
  # nothing; which threads are settled is read off the MC (`sweep/0`).
  def next_state(state, _result, {:call, _, :user_unsettle, [thread]}),
    do: %{state | switched: MapSet.put(state.switched, thread), changed: true, quiet: 0}

  def next_state(state, _result, {:call, _, :switch, [thread, branch]}) do
    if state.on[thread] == branch,
      do: state,
      else: %{
        state
        | on: Map.put(state.on, thread, branch),
          moved: MapSet.put(state.moved, thread),
          switched: MapSet.put(state.switched, thread),
          stale: if(thread in @worktrees, do: state.stale, else: MapSet.put(state.stale, thread)),
          changed: true,
          quiet: 0
      }
  end

  def next_state(state, _result, {:call, _, :minute, [false]}), do: state

  def next_state(state, result, {:call, module, :minute, [true]}),
    do: next_state(state, result, {:call, module, :sweep, []})

  def next_state(state, result, {:call, _, :sweep, []}),
    do: %{
      state
      | changed: false,
        quiet: state.quiet + 1,
        switched: MapSet.new(),
        restarted: false,
        stale: if(state.failing, do: state.stale, else: MapSet.new()),
        last: result
    }

  # Automatic settlement looks branches up as discovery does, and discovery believes those
  # answers as its own: once it has run, the restart no longer means nothing is believed.
  def next_state(state, _result, {:call, _, :auto_settle, []}),
    do: %{state | restarted: false}

  # Settling by hand leaves the model as it was.
  def next_state(state, _result, _call), do: state

  def postcondition(state, {:call, _, :minute, [false]}, result),
    do: result.asked == [] and result.open_reads == 0 and result.sub == state.sub

  def postcondition(state, {:call, module, :minute, [true]}, result),
    do: postcondition(state, {:call, module, :sweep, []}, result)

  def postcondition(state, {:call, _, :rename_subagent, []}, result),
    do: result == next_state(state, result, {:call, __MODULE__, :rename_subagent, []}).sub

  def postcondition(state, {:call, _, :sweep, []}, result) do
    open = for {b, {n, "open", _}} <- state.world, into: %{}, do: {b, n}
    asked = Enum.map(result.asked, &elem(&1, 1))

    # A switched thread's own look-up may confirm what it found with one more read.
    reads? = if state.changed, do: result.open_reads in 1..2, else: result.open_reads == 1
    alone? = Enum.all?(asked, &(not Map.has_key?(open, &1)))

    # A project-folder thread whose kept pull request could not be confirmed is asked
    # about again each sweep while summaries fail.
    quiet? =
      state.quiet < 2 or
        Enum.all?(asked, fn b ->
          state.failing and Enum.any?(@threads -- @worktrees, &(state.on[&1] == b))
        end)

    # A settled thread is not swept, so a pull request its branch opened since is not
    # recorded until it changes.
    recorded? =
      Enum.all?(@threads, fn t ->
        MapSet.member?(state.moved, t) or MapSet.member?(result.settled, t) or
          not Map.has_key?(open, state.on[t]) or result.records[t] == open[state.on[t]]
      end)

    forks = MapSet.new(Map.values(state.forks))
    not_forks? = Enum.all?(result.records, fn {_, n} -> not MapSet.member?(forks, n) end)

    where? =
      Enum.all?(result.asked, fn {cwd, branch} ->
        Enum.any?(@threads, &(state.on[&1] == branch and cwd(state, &1) == cwd))
      end)

    ours? =
      Enum.all?(@threads, fn t ->
        result.records[t] in [nil, number(state.world[state.on[t]])] or
          (state.failing and MapSet.member?(state.stale, t))
      end)

    # What each thread that has not switched (or been unsettled) showed after the last
    # sweep (nothing before the first), and so still shows now: only a sweep or its own
    # look-up writes it.
    still = fn t ->
      if not MapSet.member?(state.switched, t),
        do: {:ok, state.last && state.last.records[t]}
    end

    kept? =
      Enum.all?(@threads, fn t ->
        case still.(t) do
          {:ok, shown} -> kept(state, t, shown) in [nil, result.records[t]]
          nil -> true
        end
      end)

    # A failed summary read drops nothing a project-folder thread showed.
    held? =
      not state.failing or
        Enum.all?(@threads -- @worktrees, fn t ->
          case still.(t) do
            {:ok, shown} when shown != nil -> result.records[t] != nil
            _ -> true
          end
        end)

    exact? =
      not state.restarted or
        Enum.all?(@threads -- MapSet.to_list(result.settled), fn t ->
          case still.(t) do
            {:ok, shown} -> result.records[t] == expected(state, t, shown)
            nil -> true
          end
        end)

    # One that merged before the threads were made is only a thread's that it was checked
    # out for, or that showed it after the last sweep.
    theirs? =
      Enum.all?(@threads, fn t ->
        branch = state.on[t]

        not MapSet.member?(state.old, branch) or
          result.records[t] != number(state.world[branch]) or
          theirs?(state, t, state.last && state.last.records[t])
      end)

    subagent? = @sub_branch not in asked and result.sub == state.sub

    reads? and alone? and quiet? and recorded? and not_forks? and where? and ours? and kept? and
      held? and exact? and theirs? and subagent?
  end

  # A thread no one settled or kept active settles from the merged pull request it
  # records exactly when its summary can be read (one leaving its head out is no summary)
  # and its branch shows no open one.
  def postcondition(state, {:call, _, :auto_settle, []}, result) do
    merged = for {_, {n, "merged", :known}} <- state.world, into: MapSet.new(), do: n

    Enum.all?(result, fn {t, {before, settled?}} ->
      settles? =
        before.override == nil and before.auto? and not state.failing and
          MapSet.member?(merged, before.record) and
          not match?({_, "open", _}, state.world[state.on[t]])

      settled? == (before.override == "settled" or settles?)
    end)
  end

  def postcondition(_state, _call, _result), do: true

  defp number({n, _, _}), do: n
  defp number(nil), do: nil

  # The checkout a thread's branch is looked up from.
  defp cwd(state, t) do
    {_, _, home} = :persistent_term.get({__MODULE__, :world})
    if place(state, t) == t, do: worktree(home, t), else: root(home)
  end

  # Whose checkout that is: its own while it is there, else the project folder.
  defp place(state, t),
    do: if(t in @worktrees and not MapSet.member?(state.gone, t), do: t, else: :root)

  # Whether the pull request of the branch a thread showing `shown` is on can be the
  # thread's: it did not merge before the thread was made, or the thread is tied to it.
  defp theirs?(state, t, shown) do
    branch = state.on[t]

    not MapSet.member?(state.old, branch) or shown == number(state.world[branch]) or
      MapSet.member?(state.checked_out, {place(state, t), branch})
  end

  # What the subagent's thread showing `shown` shows once its branch, with no open pull
  # request, is asked about.
  defp finished_answer(state, shown) do
    with {number, "merged", _} <- state.world[@sub_branch],
         false <- MapSet.member?(state.forgotten, @sub_branch),
         true <- not MapSet.member?(state.old, @sub_branch) or shown == number,
         do: number,
         else: (_ -> nil)
  end

  # The merged pull request a thread showing `shown` keeps though its branch look-up no
  # longer finds it: only in the project folder, and only one the summary says is of the
  # branch the thread is on.
  defp kept(state, t, shown) do
    branch = state.on[t]

    case state.world[branch] do
      {^shown, "merged", :known} when t not in @worktrees ->
        if MapSet.member?(state.forgotten, branch), do: shown

      _ ->
        nil
    end
  end

  # What a thread showing `shown` shows once its branch is asked about afresh: its
  # branch's own pull request when the look-up finds one, else what it keeps; while
  # summaries fail, a thread in the project folder keeps what it showed.
  defp expected(state, t, shown) do
    branch = state.on[t]
    forgotten? = MapSet.member?(state.forgotten, branch)

    cond do
      not forgotten? and state.world[branch] != nil and theirs?(state, t, shown) ->
        number(state.world[branch])

      state.failing and t not in @worktrees ->
        shown

      forgotten? ->
        kept(state, t, shown)

      true ->
        nil
    end
  end

  # --- commands -------------------------------------------------------------------

  def open(branch, number, head) do
    {world, _, _} = :persistent_term.get({__MODULE__, :world})
    :ets.insert(world, {{:pr, branch}, {number, "open", head}})
    summaries()
  end

  # The branch had a pull request that merged before the threads were made.
  def had_merged(branch, number, head) do
    {world, _, _} = :persistent_term.get({__MODULE__, :world})
    :ets.insert(world, [{{:pr, branch}, {number, "merged", head}}, {{:old, branch}, true}])
    summaries()
  end

  # The pull request of the thread's branch is checked out onto it, where the thread's
  # branch is looked up from: the mark `HalC2.PullRequests.Checkout.prepare/1` leaves.
  def check_out(thread) do
    {world, _, home} = :persistent_term.get({__MODULE__, :world})
    settle()
    branch = thread(thread)["branch"]
    [{_, {number, _, _}}] = :ets.lookup(world, {:pr, branch})
    own = worktree(home, thread)
    cwd = if File.exists?(Path.join(own, ".git")), do: own, else: root(home)
    key = "branch.#{branch}.hal-c2-pull-request"
    {_, 0} = System.cmd("git", ["config", key, "#{@url}#{number}"], cd: cwd)
  end

  # The subagent's thread changes, long enough after the last look that nothing held is
  # believed; what it shows once it was looked at.
  def rename_subagent do
    {_, clock, _} = :persistent_term.get({__MODULE__, :world})
    settle()
    :atomics.add(clock, 1, 5 * 60_000 + 1)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "threadId" => @sub,
        "title" => "t4 #{System.unique_integer([:positive])}"
      })

    settle()
    record(@sub)
  end

  def fork(branch, number) do
    {world, _, _} = :persistent_term.get({__MODULE__, :world})
    :ets.insert(world, {{:fork, branch}, number})
  end

  def merge(branch) do
    {world, _, _} = :persistent_term.get({__MODULE__, :world})
    [{_, {number, _, head}}] = :ets.lookup(world, {:pr, branch})
    :ets.insert(world, {{:pr, branch}, {number, "merged", head}})
    summaries()
  end

  # The branch's look-up stops finding its merged pull request (its summary still has
  # it), and long enough passes that no look-up of it is believed any more.
  def forget(branch) do
    {world, clock, _} = :persistent_term.get({__MODULE__, :world})
    :ets.insert(world, {{:forgot, branch}, true})
    :atomics.add(clock, 1, 5 * 60_000 + 1)
  end

  # The worktree's folder stays but is no checkout any more.
  def remove_checkout(thread) do
    {_, _, home} = :persistent_term.get({__MODULE__, :world})
    settle()
    File.rm_rf!(Path.join(worktree(home, thread), ".git"))
  end

  # Summary reads start failing (the host unreachable), or come back.
  def fail_summaries(failing) do
    {world, _, _} = :persistent_term.get({__MODULE__, :world})
    settle()
    if failing, do: :ets.insert(world, {:failing, true}), else: :ets.delete(world, :failing)
    summaries()
  end

  # The MC restarts: discovery forgets which branches it has had answered, and no
  # look-up made before is believed.
  def restart do
    settle()
    :ok = HalC2.Prop.restart_service(Branches)
    HalC2.Prop.restart_service(Discovery)
  end

  # The user settles the thread, or makes it active again (`thread.unsettle`).
  def user_settle(thread), do: organize("thread.settle", thread)
  def user_unsettle(thread), do: organize("thread.unsettle", thread)

  # Automatic settlement sweeps: each thread as it was before (what it records, whether
  # the user settled it or kept it active, whether auto-settle is on for it), and whether
  # it is settled after. Settlement runs for this step alone: left running, it would look
  # threads up as discovery's writes reach it, in the middle of the sweeps this model
  # counts the reads of.
  def auto_settle do
    settle()
    before = Map.new(@threads, &{&1, thread(&1)})
    {:ok, _} = Supervisor.start_child(HalC2.Prop.Services, {Settlement, interval: nil})
    :ok = Settlement.sweep()
    flush()
    _ = :sys.get_state(Settlement)
    _ = :sys.get_state(Settlement)
    :ok = Supervisor.terminate_child(HalC2.Prop.Services, Settlement)
    :ok = Supervisor.delete_child(HalC2.Prop.Services, Settlement)
    settle()

    Map.new(@threads, fn t ->
      row = before[t]

      {t,
       {%{
          record: get_in(row, ["branchPullRequest", "number"]),
          override: row["settledOverride"],
          auto?: row["autoSettleDisabledAt"] == nil
        }, thread(t)["settledOverride"] == "settled"}}
    end)
  end

  defp organize(type, thread) do
    settle()

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => type,
        "commandId" => "prop:#{type}:#{System.unique_integer([:positive])}",
        "threadId" => thread
      })
  end

  def switch(thread, branch) do
    settle()

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "threadId" => thread,
        "branch" => branch
      })
  rescue
    _ -> :unchanged
  end

  # A minute passes and the sweep runs, with what a thread's change set off before it;
  # what GitHub was asked during it.
  def sweep, do: swept(fn -> :ok = Discovery.sweep() end)

  # The timer's own minute, with a client in the foreground (`front?`) or none. What a
  # change set off before a minute no one is there for is not that minute's doing.
  def minute(front?) do
    HalC2.BackgroundPolicy.report_client_activity("session", self(), %{
      "clientId" => "client",
      "clientKind" => "desktop",
      "visible" => front?,
      "focused" => front?,
      "ttlMs" => 120_000,
      "scopes" => []
    })

    ^front? = HalC2.BackgroundPolicy.run_work?()
    if not front?, do: settle()

    swept(fn ->
      # Discovery runs without its timer here, which a tick would start again.
      :sys.replace_state(Discovery, &%{&1 | interval: :timer.hours(24)})
      send(Discovery, :tick)
    end)
  end

  defp swept(look) do
    {world, clock, _} = :persistent_term.get({__MODULE__, :world})
    :atomics.add(clock, 1, 61_000)
    flush()
    :ets.insert(world, {:open_reads, 0})
    :ets.match_delete(world, {{:asked, :_}, :_})
    look.()
    # A change's own look-up, queued behind the sweep, is done once this returns.
    _ = :sys.get_state(Discovery)

    %{
      settled: MapSet.new(for t <- @threads, thread(t)["settledOverride"] == "settled", do: t),
      open_reads: :ets.lookup_element(world, :open_reads, 2),
      asked: for({{:asked, _}, asked} <- :ets.tab2list(world), do: asked),
      records: Map.new(@threads, &{&1, record(&1)}),
      sub: record(@sub)
    }
  end

  defp record(id), do: get_in(thread(id), ["branchPullRequest", "number"])

  defp thread(id) do
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
    HalC2.StreamState.get(state, "thread")[id]
  end

  # Whatever a thread's earlier change set off is done, so the next change starts from
  # a quiet discovery: the rows reach it, and the run they queue has run.
  defp settle do
    flush()
    _ = :sys.get_state(Discovery)
    _ = :sys.get_state(Discovery)
  end

  defp flush do
    for t <- [@sub | @threads], do: :ok = HalC2.Streams.flush_shell(t)
    :ok = GenServer.call(HalC2.Shell, :sync)
  end
end
