defmodule HalC2.PullRequestSearchPropTest do
  @moduledoc """
  A state machine over `HalC2.PullRequests.list/1` searching by part of a word: a GitHub
  repository whose few pull requests are updated, some at one instant, and turn to being
  found by GitHub's own search or missed by it; the list read without words, which is what
  the MC remembers; and searches paged to their end, with pull requests updated between
  their pages. Every pull request's title holds the word as typed. The model checks what
  a search promises (`features/source-control/pull-request-list.feature`):

  - no pull request is listed twice, though it was updated since it was remembered;
  - one GitHub's search finds is listed, unless it was updated between the pages;
  - one the MC remembers is listed, whether GitHub finds it or not, and whether it was
    updated between the pages or not;
  - nothing else is.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.PullRequests

  @moduletag timeout: :infinity

  @fake_gh Path.expand("../../test/support/fake_gh.py", __DIR__)
  @numbers 1..7
  @limit 3
  # Longer than a listing answers the reads after it, so each is of GitHub as it is.
  @later 31_000
  # How long a listing is remembered.
  @remembered 600_000

  property "a search lists every pull request it knows of once",
    numtests: HalC2.Prop.numtests(25),
    max_size: 20 do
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

  defp run(cmds) do
    home = HalC2.Prop.scratch_home("pull-request-search")
    File.ln_s!(@fake_gh, Path.join(home, "gh"))
    HalC2.Prop.put_env(:gh_command, Path.join(home, "gh"))
    HalC2.Prop.put_env(:pull_requests_clock, fn -> 0 end)
    HalC2.Prop.put_system_env("FAKE_GH_RULES", Path.join(home, "rules.json"))
    HalC2.Prop.put_system_env("FAKE_GH_LOG", Path.join(home, "gh.log"))
    HalC2.Prop.put_system_env("GIT_CONFIG_GLOBAL", "/dev/null")
    HalC2.Prop.put_system_env("GIT_CONFIG_SYSTEM", "/dev/null")

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.PullRequests.Refreshes,
      HalC2.PullRequests.Reads
    ])

    # Forgets who is signed in, which an earlier case may have cached.
    {:ok, nil} = PullRequests.invalidate(%{})
    project(home)
    result = run_commands(__MODULE__, cmds)
    HalC2.Prop.stop_services()
    result
  end

  defp project(home) do
    repo = Path.join(home, "p1")
    File.mkdir_p!(repo)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: repo)

    {_, 0} =
      System.cmd("git", ~w(remote add origin https://github.com/acme/widgets.git), cd: repo)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "title" => "p1",
        "workspaceRoot" => repo
      })

    :ok = HalC2.Streams.flush_shell("p1")
    :ok = GenServer.call(HalC2.Shell, :sync)
  end

  # --- model ----------------------------------------------------------------------

  # rows: `%{number => {the instant it was last updated, GitHub's search finds it?}}`;
  # remembered: `{when the list was read, its numbers}`.
  def initial_state,
    do: %{
      now: 0,
      instant: Enum.count(@numbers),
      rows: Map.new(@numbers, &{&1, {&1, rem(&1, 3) != 0}}),
      remembered: nil
    }

  def command(state) do
    frequency([
      {4, {:call, __MODULE__, :update, [updates()]}},
      {2, {:call, __MODULE__, :turn, [oneof(Enum.to_list(@numbers))]}},
      {2, {:call, __MODULE__, :read, [state]}},
      {3, {:call, __MODULE__, :search, [state, resize(4, list(between()))]}}
    ])
  end

  # Pull requests updated one after another, enough at once to push the remembered ones a
  # page down: each at an instant of its own, or at that of the update before.
  defp updates,
    do:
      resize(
        6,
        non_empty(list({oneof(Enum.to_list(@numbers)), frequency([{3, true}, {1, false}])}))
      )

  # The pull request updated after a page is read, if one is.
  defp between, do: frequency([{2, nil}, {1, oneof(Enum.to_list(@numbers))}])

  # The state a listing was generated with is the one it runs in, or its rows are not.
  def precondition(state, {:call, _, name, [given | _]}) when name in [:read, :search],
    do: given == state

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :update, [updates]}),
    do: Enum.reduce(updates, state, fn {n, new?}, state -> updated(state, n, new?) end)

  def next_state(state, _result, {:call, _, :turn, [n]}),
    do: update_in(state.rows[n], fn {at, found?} -> {at, not found?} end)

  def next_state(state, _result, {:call, _, :read, [_]}) do
    now = state.now + @later
    %{state | now: now, remembered: {now, state |> newest() |> Enum.take(@limit)}}
  end

  def next_state(state, _result, {:call, _, :search, [_, updates]}) do
    updates
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(%{state | now: state.now + @later}, &updated(&2, &1, true))
  end

  # Updated at an instant of its own, or at that of the last update.
  defp updated(state, n, new?) do
    instant = if new?, do: state.instant + 1, else: state.instant
    put_in(%{state | instant: instant}.rows[n], {instant, elem(state.rows[n], 1)})
  end

  # As GitHub lists them: the last updated first, and of one instant the newest.
  defp newest(state), do: Enum.sort_by(@numbers, &{elem(state.rows[&1], 0), &1}, :desc)

  def postcondition(state, {:call, _, :read, [_]}, listed),
    do: listed == state |> newest() |> Enum.take(@limit)

  def postcondition(state, {:call, _, :search, [_, updates]}, listed) do
    found = for {n, {_, true}} <- state.rows, do: n

    remembered =
      case state.remembered do
        {at, numbers} when state.now + @later - at <= @remembered -> numbers
        _ -> []
      end

    listed == Enum.uniq(listed) and listed -- (found ++ remembered) == [] and
      remembered -- listed == [] and (found -- updates) -- listed == []
  end

  def postcondition(_state, _call, _result), do: true

  # --- commands -------------------------------------------------------------------

  def update(_updates), do: :ok
  def turn(_n), do: :ok

  def read(state) do
    github(state)
    clock(state.now + @later)
    {listed, _} = page(%{})
    listed
  end

  def search(state, updates) do
    github(state)
    clock(state.now + @later)
    search_on(state, updates, %{})
  end

  # Each page asks from the cursors of the one before, on GitHub as it is by then.
  defp search_on(state, updates, cursors) do
    {listed, next} = page(Map.put(cursors, "query", "toa"))

    if next == %{} do
      listed
    else
      {n, updates} = List.pop_at(updates, 0)
      state = if n, do: updated(state, n, true), else: state
      if n, do: github(state)
      listed ++ search_on(state, updates, %{"cursors" => next})
    end
  end

  defp page(input) do
    {:ok, %{"errors" => [], "entries" => entries} = listing} =
      PullRequests.list(Map.merge(%{"state" => "open", "limit" => @limit}, input))

    {Enum.map(entries, & &1["number"]), listing["nextCursors"]}
  end

  defp clock(ms), do: HalC2.Prop.put_env(:pull_requests_clock, fn -> ms end)

  # GitHub's answers with the pull requests of `state`. A page after the first asks for
  # those updated up to where the one before ended, whoever was updated then.
  defp github(state) do
    rows = for n <- newest(state), do: {n, elem(state.rows[n], 0), elem(state.rows[n], 1)}
    found = for {n, at, true} <- rows, do: {n, at}

    after_page =
      for instant <- 1..state.instant do
        %{
          "args" => ["api graphql"],
          "stdin" => ["updated:<=#{time(instant)}"],
          "pulls" => for({n, at} <- found, at <= instant, do: pull(n, at))
        }
      end

    all = for {n, at, _} <- rows, do: pull(n, at)

    rules =
      after_page ++
        [
          %{"args" => ["api user"], "stdout" => %{"id" => 7, "login" => "octo"}},
          %{"args" => ["api graphql"], "stdin" => ["PullRequestListIndexed"], "pulls" => all},
          %{
            "args" => ["api graphql"],
            "stdin" => ["PullRequestListSearch", ~S(\")],
            "pulls" => for({n, at} <- found, do: pull(n, at))
          },
          %{"args" => ["api graphql"], "stdin" => ["PullRequestList"], "pulls" => all}
        ]

    File.write!(System.fetch_env!("FAKE_GH_RULES"), JSON.encode!(rules))
  end

  defp time(instant),
    do: ~U[2026-03-01 00:00:00Z] |> DateTime.add(instant, :hour) |> DateTime.to_iso8601()

  defp pull(n, instant),
    do: %{
      "number" => n,
      "title" => "Completed toast #{n}",
      "url" => "https://github.com/acme/widgets/pull/#{n}",
      "author" => %{"login" => "someone"},
      "headRefName" => "feature-#{n}",
      "baseRefName" => "main",
      "state" => "OPEN",
      "createdAt" => "2026-01-01T00:00:00Z",
      "updatedAt" => time(instant)
    }
end
