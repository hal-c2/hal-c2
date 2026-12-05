defmodule HalC2.PullRequestDiscoveryPropTest do
  @moduledoc """
  A state machine over `HalC2.PullRequests.Discovery` and the GitHub reads it makes
  through `HalC2.PullRequests.Branches`: three threads, each in a worktree of its own in
  one GitHub repository, on branches whose pull requests open and merge, forks opening
  pull requests from branches of the same names, threads switching branch, and the
  minute sweep. The model checks what the sweep promises
  (`features/mc/orchestration/pull-request-links.feature`):

  - a sweep reads the repository's open pull requests once, however many threads and
    worktrees it has;
  - a branch is asked about on its own only when it shows no open pull request, and
    not at all once nothing has changed for two sweeps;
  - a thread on a branch with an open pull request records it;
  - a fork's pull request is never a thread's, though its branch has the same name.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration
  alias HalC2.PullRequests.{Branches, Discovery}

  @moduletag timeout: :infinity

  @threads ["t1", "t2", "t3"]
  @branches ["a", "b", "c"]
  @url "https://github.com/acme/widgets/pull/"

  property "a sweep reads each repository once and asks a branch alone only when it must",
    numtests: HalC2.Prop.numtests(30),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        home = HalC2.Prop.scratch_home("pull-request-discovery")
        world = :ets.new(:world, [:public])
        clock = :atomics.new(1, signed: true)
        :persistent_term.put({__MODULE__, :world}, {world, clock})
        Application.put_env(:hal_c2, :github_clock, fn -> :atomics.get(clock, 1) end)

        # Anything that reaches `gh` itself (the summaries of pull requests a thread
        # moves off) fails rather than asking GitHub.
        gh = Path.join(home, "gh")
        File.write!(gh, "#!/bin/sh\nexit 1\n")
        File.chmod!(gh, 0o755)
        Application.put_env(:hal_c2, :gh_command, gh)

        HalC2.Prop.start_services([
          {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
          HalC2.Streams,
          HalC2.Shell,
          {Branches, fetch: &fetch/2, fetch_open: &fetch_open/3}
        ])

        setup_project(home)

        for {id, branch} <- Enum.zip(@threads, @branches) do
          {:ok, _} =
            Orchestration.dispatch(%{
              "type" => "thread.create",
              "threadId" => id,
              "projectId" => "p1",
              "title" => id,
              "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
              "branch" => branch,
              "worktreePath" => "/wt/#{id}"
            })
        end

        flush()
        {:ok, _} = Supervisor.start_child(HalC2.Prop.Services, {Discovery, interval: nil})

        {history, state, result} = run_commands(__MODULE__, cmds)
        HalC2.Prop.stop_services()
        Application.delete_env(:hal_c2, :github_clock)
        Application.delete_env(:hal_c2, :gh_command)
        :ets.delete(world)

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
      end
    end
  end

  defp setup_project(home) do
    root = Path.join(home, "p1")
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
  end

  # --- GitHub, as Branches asks it --------------------------------------------------

  # The branch's newest pull request.
  def fetch(_cwd, branch) do
    {world, _} = :persistent_term.get({__MODULE__, :world})
    :ets.insert(world, {{:asked, System.unique_integer([:monotonic])}, branch})

    # `gh pr list --head` matches a fork's branch too; the repository's own comes first.
    case {:ets.lookup(world, {:pr, branch}), :ets.lookup(world, {:fork, branch})} do
      {[{_, {number, state}}], _} -> {:ok, pull(number, branch, state)}
      {[], [{_, number}]} -> {:ok, fork_pull(number, branch)}
      {[], []} -> {:ok, nil}
    end
  end

  def fetch_open(_cwd, "github.com", "acme/widgets") do
    {world, _} = :persistent_term.get({__MODULE__, :world})
    :ets.update_counter(world, :open_reads, 1, {:open_reads, 0})

    pulls =
      for {{:pr, branch}, {number, "open"}} <- :ets.tab2list(world),
          do: pull(number, branch, "open")

    forks = for {{:fork, branch}, number} <- :ets.tab2list(world), do: fork_pull(number, branch)
    {:ok, %{pulls: forks ++ pulls, complete: true}}
  end

  defp pull(number, branch, state),
    do: %{"number" => number, "url" => "#{@url}#{number}", "state" => state, "headRef" => branch}

  defp fork_pull(number, branch),
    do: number |> pull(branch, "open") |> Map.put("crossRepository", true)

  # --- model ----------------------------------------------------------------------

  # world: branch => {number, "open" | "merged"}; on: thread => branch; moved: threads
  # that switched branch; changed: whether a thread switched since the last sweep;
  # quiet: sweeps since anything changed; forks: branch => a fork's open pull request
  # from a branch of that name.
  def initial_state,
    do: %{
      world: %{},
      forks: %{},
      next: 1,
      on: Map.new(Enum.zip(@threads, @branches)),
      moved: MapSet.new(),
      changed: false,
      quiet: 0
    }

  def command(state) do
    open = for {b, {_, "open"}} <- state.world, do: b
    free = Enum.reject(@branches, &Map.has_key?(state.world, &1))
    forkless = Enum.reject(@branches, &Map.has_key?(state.forks, &1))

    frequency(
      [
        {4, {:call, __MODULE__, :sweep, []}},
        {1, {:call, __MODULE__, :switch, [oneof(@threads), oneof(@branches)]}}
      ] ++
        if(free != [], do: [{2, {:call, __MODULE__, :open, [oneof(free), state.next]}}], else: []) ++
        if(open != [], do: [{2, {:call, __MODULE__, :merge, [oneof(open)]}}], else: []) ++
        if(forkless != [],
          do: [{1, {:call, __MODULE__, :fork, [oneof(forkless), state.next]}}],
          else: []
        )
    )
  end

  def precondition(state, {:call, _, :open, [branch, number]}),
    do: not Map.has_key?(state.world, branch) and number == state.next

  def precondition(state, {:call, _, :fork, [branch, number]}),
    do: not Map.has_key?(state.forks, branch) and number == state.next

  def precondition(state, {:call, _, :merge, [branch]}),
    do: match?({_, "open"}, state.world[branch])

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :open, [branch, number]}),
    do: %{
      state
      | world: Map.put(state.world, branch, {number, "open"}),
        next: number + 1,
        quiet: 0
    }

  def next_state(state, _result, {:call, _, :fork, [branch, number]}),
    do: %{state | forks: Map.put(state.forks, branch, number), next: number + 1, quiet: 0}

  def next_state(state, _result, {:call, _, :merge, [branch]}),
    do: %{state | world: Map.update!(state.world, branch, &put_elem(&1, 1, "merged")), quiet: 0}

  def next_state(state, _result, {:call, _, :switch, [thread, branch]}) do
    if state.on[thread] == branch,
      do: state,
      else: %{
        state
        | on: Map.put(state.on, thread, branch),
          moved: MapSet.put(state.moved, thread),
          changed: true,
          quiet: 0
      }
  end

  def next_state(state, _result, {:call, _, :sweep, []}),
    do: %{state | changed: false, quiet: state.quiet + 1}

  def postcondition(state, {:call, _, :sweep, []}, result) do
    open = for {b, {n, "open"}} <- state.world, into: %{}, do: {b, n}

    # A switched thread's own look-up may confirm what it found with one more read.
    reads? = if state.changed, do: result.open_reads in 1..2, else: result.open_reads == 1
    alone? = Enum.all?(result.asked, &(not Map.has_key?(open, &1)))
    quiet? = state.quiet < 2 or result.asked == []

    recorded? =
      Enum.all?(@threads, fn t ->
        MapSet.member?(state.moved, t) or not Map.has_key?(open, state.on[t]) or
          result.records[t] == open[state.on[t]]
      end)

    forks = MapSet.new(Map.values(state.forks))
    not_forks? = Enum.all?(result.records, fn {_, n} -> not MapSet.member?(forks, n) end)

    reads? and alone? and quiet? and recorded? and not_forks?
  end

  def postcondition(_state, _call, _result), do: true

  # --- commands -------------------------------------------------------------------

  def open(branch, number) do
    {world, _} = :persistent_term.get({__MODULE__, :world})
    :ets.insert(world, {{:pr, branch}, {number, "open"}})
  end

  def fork(branch, number) do
    {world, _} = :persistent_term.get({__MODULE__, :world})
    :ets.insert(world, {{:fork, branch}, number})
  end

  def merge(branch) do
    {world, _} = :persistent_term.get({__MODULE__, :world})
    [{_, {number, _}}] = :ets.lookup(world, {:pr, branch})
    :ets.insert(world, {{:pr, branch}, {number, "merged"}})
  end

  def switch(thread, branch) do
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
  def sweep do
    {world, clock} = :persistent_term.get({__MODULE__, :world})
    :atomics.add(clock, 1, 61_000)
    flush()
    :ets.insert(world, {:open_reads, 0})
    :ets.match_delete(world, {{:asked, :_}, :_})
    :ok = Discovery.sweep()
    # A change's own look-up, queued behind the sweep, is done once this returns.
    _ = :sys.get_state(Discovery)

    %{
      open_reads: :ets.lookup_element(world, :open_reads, 2),
      asked: for({{:asked, _}, branch} <- :ets.tab2list(world), do: branch),
      records:
        Map.new(@threads, fn t ->
          {t, get_in(thread(t), ["branchPullRequest", "number"])}
        end)
    }
  end

  defp thread(id) do
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
    HalC2.StreamState.get(state, "thread")[id]
  end

  defp flush do
    for t <- @threads, do: :ok = HalC2.Streams.flush_shell(t)
    :ok = GenServer.call(HalC2.Shell, :sync)
  end
end
