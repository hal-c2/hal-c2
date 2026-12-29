defmodule HalC2.PullRequestForgejoDiscoveryPropTest do
  @moduledoc """
  A state machine over `HalC2.PullRequests.Discovery` in a Forgejo repository, whose pull
  requests come from one list of every state (`HalC2.PullRequests.Branches`): two threads
  in the project folder and one with a worktree, on two branches; pull requests opened
  from the repository and from forks, and finished; threads switching branch; the list read
  whole, cut short, failing, or with nobody signed in; and discovery restarting.
  (`HalC2.PullRequestDiscoveryPropTest` has GitHub's reads.) The model checks, after a
  sweep that follows each of them:

  - a thread shows its branch's open pull request, else the one updated last, and never a
    fork's;
  - a list cut short takes a pull request off a thread only where it says that the pull
    request is another branch's; one that failed, or that nobody may read, takes none;
  - only the threads of a list that failed are asked about again by themselves;
  - the list is read once a sweep, however many threads and branches there are.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.PullRequests.{Branches, Discovery}

  @moduletag timeout: :infinity, capture_log: true

  @threads ~w(t1 t2 t3)
  @branches ~w(a b)
  # How many of the list a server that cuts it short gives.
  @short 1
  @table __MODULE__

  property "a thread shows what its Forgejo repository's list says of its branch",
    numtests: HalC2.Prop.numtests(100),
    max_size: 25 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("pull-request-forgejo-discovery")
            :ets.new(@table, [:named_table, :public])

            {history, state, result} =
              try do
                host(home)

                HalC2.Prop.start_services([
                  {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
                  HalC2.Settings,
                  HalC2.Streams,
                  HalC2.Shell,
                  {Branches, resolve: &resolve/2, fetch_list: &fetch_list/3},
                  {Discovery, interval: nil}
                ])

                threads(home)
                run_commands(__MODULE__, cmds)
              after
                HalC2.Prop.stop_services()
                HalC2.Prop.restore_env()
                :ets.delete(@table)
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

  # --- model ----------------------------------------------------------------------

  # pulls: `{number, branch, whose, state}`, the one updated last first; list: how the
  # server answers; threads: `%{thread => {branch, the number it shows or nil}}`.
  def initial_state,
    do: %{pulls: [], list: :whole, threads: Map.new(@threads, &{&1, {"a", nil}})}

  def command(state) do
    open = for {n, _, _, "open"} <- state.pulls, do: n

    moves =
      for {thread, {branch, _}} <- state.threads, to <- @branches -- [branch], do: [thread, to]

    frequency(
      [
        {5, {:call, __MODULE__, :opens, [oneof(@branches), oneof([:own, :own, :fork])]}},
        {6, {:call, __MODULE__, :switches, oneof(moves)}},
        {4,
         {:call, __MODULE__, :answers,
          [oneof([:whole, :short, :short, :short, :fails, :signed_out])]}},
        {1, {:call, __MODULE__, :restart, []}}
      ] ++
        if(open == [],
          do: [],
          else: [{4, {:call, __MODULE__, :finishes, [oneof(open), oneof(~w(merged closed))]}}]
        )
    )
  end

  def precondition(state, {:call, _, :finishes, [n, _]}),
    do: match?({_, _, _, "open"}, List.keyfind(state.pulls, n, 0))

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, name, args}),
    do: state |> changed(name, args) |> swept()

  defp changed(state, :opens, [branch, whose]),
    do: %{state | pulls: opened(state.pulls, branch, whose)}

  defp changed(state, :finishes, [n, how]), do: %{state | pulls: finished(state.pulls, n, how)}
  defp changed(state, :answers, [how]), do: %{state | list: how}
  defp changed(state, :restart, []), do: state

  defp changed(state, :switches, [thread, branch]),
    do: update_in(state.threads[thread], fn {_, shown} -> {branch, shown} end)

  defp opened(pulls, branch, whose), do: [{length(pulls) + 1, branch, whose, "open"} | pulls]

  defp finished(pulls, n, how) do
    {{^n, branch, whose, "open"}, rest} = List.keytake(pulls, n, 0)
    [{n, branch, whose, how} | rest]
  end

  defp swept(%{list: list} = state) when list in [:fails, :signed_out], do: state

  defp swept(state) do
    listed = listed(state.pulls, state.list)
    whole? = length(listed) == length(state.pulls)

    threads =
      Map.new(state.threads, fn {thread, {branch, shown}} ->
        own = for {n, ^branch, :own, pull} <- listed, do: {n, pull}
        gone? = Enum.any?(listed, fn {n, b, _, _} -> n == shown and b != branch end)

        now =
          case List.keyfind(own, "open", 1) || List.first(own) do
            {n, _} -> n
            nil -> if whole? or gone?, do: nil, else: shown
          end

        {thread, {branch, now}}
      end)

    %{state | threads: threads}
  end

  defp listed(pulls, :short), do: Enum.take(pulls, @short)
  defp listed(pulls, _whole), do: pulls

  def postcondition(state, call, result) do
    state = next_state(state, nil, call)

    result == %{
      shown: Map.new(state.threads, fn {thread, {_, n}} -> {thread, n} end),
      retried: if(state.list == :fails, do: @threads, else: []),
      reads: 1
    }
  end

  # --- commands -------------------------------------------------------------------

  def opens(branch, whose),
    do: observed(fn -> put(:pulls, opened(get(:pulls), branch, whose)) end)

  def finishes(n, how), do: observed(fn -> put(:pulls, finished(get(:pulls), n, how)) end)
  def answers(how), do: observed(fn -> put(:list, how) end)
  def restart, do: observed(fn -> HalC2.Prop.restart_service(Discovery) end)

  def switches(thread, branch) do
    observed(fn ->
      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "thread.metadata.update",
          "threadId" => thread,
          "branch" => branch
        })

      flush()
    end)
  end

  # What the threads show after the sweep that follows `fun`, once what was held of the
  # list has aged out.
  defp observed(fun) do
    fun.()
    put(:now, get(:now) + 3_600_000)
    put(:reads, 0)
    :ok = Discovery.sweep()
    flush()

    %{
      shown: Map.new(@threads, &{&1, thread(&1)["branchPullRequest"]["number"]}),
      retried: Discovery |> :sys.get_state(:infinity) |> Map.fetch!(:retry) |> Enum.sort(),
      reads: get(:reads)
    }
  end

  # Discovery goes by the sidebar's rows, and looks by itself when a branch changes: once
  # for the change, and once more for the rows of what that look recorded.
  defp flush do
    for _ <- 1..2 do
      for thread <- @threads, do: :ok = HalC2.Streams.flush_shell(thread)
      :sys.get_state(HalC2.Shell)
      for _ <- 1..3, do: :sys.get_state(Discovery, :infinity)
    end
  end

  defp thread(id),
    do: HalC2.StreamState.get(HalC2.Streams.Server.state(HalC2.Streams.ensure(id)), "thread")[id]

  # --- the fake host --------------------------------------------------------------

  defp resolve(_cwd, remote),
    do: {:ok, Map.merge(remote, %{api: "https://codeberg.org:443", login: {:fj, "octocat"}})}

  # In the shape of https://codeberg.org/api/swagger#/repository/repoListPullRequests.
  defp fetch_list(_cwd, _remote, _deadline) do
    :ets.update_counter(@table, :reads, 1)
    pulls = get(:pulls)

    case get(:list) do
      :fails ->
        {:error, {:failed, "Bad gateway"}}

      :signed_out ->
        {:error, {:unauthenticated, "Sign in."}}

      list ->
        listed = listed(pulls, list)
        {:ok, %{pulls: Enum.map(listed, &pull/1), complete: length(listed) == length(pulls)}}
    end
  end

  defp pull({n, branch, whose, state}) do
    at = if state != "open", do: DateTime.to_iso8601(DateTime.utc_now())
    from = if whose == :own, do: "acme/widgets", else: "someone/widgets"

    %{
      "number" => n,
      "title" => "PR #{n}",
      "html_url" => "https://codeberg.org/acme/widgets/pulls/#{n}",
      "state" => if(state == "open", do: "open", else: "closed"),
      "merged" => state == "merged",
      "merged_at" => if(state == "merged", do: at),
      "closed_at" => at,
      "updated_at" => "2030-01-01T00:00:00Z",
      "head" => %{"ref" => branch, "sha" => "abc", "repo" => %{"full_name" => from}},
      "base" => %{"ref" => "main", "repo" => %{"full_name" => "acme/widgets"}}
    }
  end

  defp host(home) do
    for {key, value} <- [pulls: [], list: :whole, reads: 0, now: 1_900_000_000_000],
        do: put(key, value)

    HalC2.Prop.put_env(:github_clock, fn -> get(:now) end)
    # Whatever this machine has signed in is never run.
    for cli <- [:fj_command, :tea_command, :gh_command],
        do: HalC2.Prop.put_env(cli, Path.join(home, "no-such-cli"))

    work = Path.join(home, "work")
    File.mkdir_p!(work)
    git = &System.cmd("git", &1, cd: work, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])
    {_, 0} = git.(~w(init -q -b main))
    {_, 0} = git.(~w(remote add origin https://codeberg.org/acme/widgets.git))
  end

  defp threads(home) do
    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "demo",
        "title" => "demo",
        "workspaceRoot" => Path.join(home, "work")
      })

    HalC2.Streams.flush_shell("demo")

    for thread <- @threads do
      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "thread.create",
          "threadId" => thread,
          "projectId" => "demo",
          "title" => thread,
          "branch" => "a",
          "worktreePath" => if(thread == "t3", do: Path.join(home, "removed")),
          "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
        })
    end

    flush()
  end

  defp put(key, value), do: :ets.insert(@table, {key, value})
  defp get(key), do: :ets.lookup_element(@table, key, 2)
end
