defmodule HalC2.PullRequestSyncPropTest do
  @moduledoc """
  A state machine over two threads and the four pull requests they may link, against
  `HalC2.PullRequests.Sync` reading a fake `gh` (GitHub's 1 and 2), a fake Bitbucket
  REST API (Bitbucket's 3) and a fake `glab` (GitLab's merge request 4): links, the host's answer changing
  (open, merged, merged with no merge time yet, closed a moment ago, closed days ago),
  threads settled and unsettled,
  `request/1`, the 15 minutes between reads passing, and the Sync process restarting.
  The model keeps what each thread's link to a pull request last showed and when the
  pull request was last read, and checks what the sweep promises:

  - a sweep asks the host for exactly the due pull requests, once each however many
    threads link them: open on a thread that is not settled, or closed within a day
    or merged with no merge time yet (Bitbucket, upstream #19937), on one that is not
    settled and not read for 15 minutes (never, after a restart);
  - merged pull requests with a merge time, a settled thread's, and ones closed over a
    day ago are left alone, and a pull request nobody links is never asked about;
  - a newly linked pull request and `request/1` read at once, whatever the thread or
    the pull request shows, and a read starts the 15 minutes over;
  - settling a thread and unsettling it brings its links back to the sweep;
  - a read elsewhere that saw a linked pull request in another state than its link
    shows (`seen/1`) reads it at once, and one that saw what the link shows does not;
  - a link showing a merged pull request stays merged, whatever a later read answers,
    and keeps its merge time once it has one;
    a link made later shows what the host answers then;
  - a thread whose stored links gain one that is not an object (hal-c2#2581) keeps
    its other links in the sweep, and no sweep fails over it;
  - a read fetches the text of the newest GitHub comment (the quote a wake carries) only
    when no link to the pull request holds that comment yet, in one batch, and a read
    whose comments did not change fetches none;
  - a read the host refuses (GitHub's FORBIDDEN, Bitbucket's and GitLab's HTTP 403) changes no link and is asked again at
    the next sweep, even of a pull request read lately; after 8 refused in a row its
    links are marked refused, those never read included, and the sweep leaves the pull
    request alone; a request reads it again, and a read the host answers clears the
    mark, except on a link the answer would take a merge away from. A restart starts
    the count over (upstream #29450);
  - a read of GitLab's merge request writes its head pipeline's checks to its links:
    failing with the failed job named, pending, passing, or none without a pipeline,
    on the same links a read writes the rest of the snapshot to;
  - an open link of a GitHub pull request shows the mergeability GitHub last worked out:
    "unknown" while it works it out again leaves an unchanged one as it was (upstream
    #22022).

  A day passing is modelled by the host answering a pull request as closed days ago,
  since the sweep reads the age from the stored snapshot's `closedAt`.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity

  @threads ~w(t1 t2)
  @numbers [1, 2, 3, 4]
  # GitHub's pull requests; 3 is Bitbucket's and 4 GitLab's.
  @github [1, 2]
  @gitlab 4
  @bitbucket_path "/repositories/acme/shop/pullrequests/3"
  @gitlab_path "projects/acme%2Flab/merge_requests/4"
  @fake_gh Path.expand("../../test/support/fake_gh.py", __DIR__)
  @slow 15 * 60_000
  @refusal_limit 8
  # Failing twice as often: its failed job is what a wake names.
  @pipelines [:none, :failing, :failing, :pending, :passing]
  # GitHub's `mergeable`; it is unknown again each time the base branch moves.
  @mergeable ~w(MERGEABLE CONFLICTING UNKNOWN UNKNOWN)

  property "a sweep reads exactly the pull requests that are due",
    numtests: HalC2.Prop.numtests(40),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("pull-request-sync")

            {history, state, result} =
              try do
                fake_host(home)

                HalC2.Prop.start_services([
                  {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
                  HalC2.Settings,
                  HalC2.Streams,
                  HalC2.Shell,
                  {HalC2.PullRequests.Sync, interval: nil}
                ])

                project(home)
                fake_bitbucket()
                Process.delete({__MODULE__, :said})
                Process.delete({__MODULE__, :pipeline})
                Process.delete({__MODULE__, :mergeable})
                host(initial_state().host)
                run_commands(__MODULE__, cmds)
              after
                HalC2.Prop.stop_services()
                HalC2.Prop.restore_env()

                for key <- [:http_log, :bitbucket],
                    agent = Process.delete({__MODULE__, key}),
                    do: Agent.stop(agent)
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

  # linked: %{number => threads linking it}; shown: %{{thread, number} => what that
  # thread's link showed when last read} (:open, :merged, :merged_untimed, :closed or
  # :old_closed), a link keeping merged once it shows it, and timed once it is; read: %{number => :fresh |
  # :stale} for those read since the Sync process started, :stale once 15 minutes passed;
  # host: what the host answers now; settled: the threads settled; said: %{number =>
  # comments on the host}; held: %{{thread, number} => the comments its link's snapshot
  # was written with}; refusals: %{number => refused reads in a row}; requested: the
  # numbers a request asked for that no answered read has taken yet; ended: the
  # {thread, number} links marked refused; pipeline: GitLab's head pipeline for merge
  # request 4 now (:none, :failing, :pending or :passing); checks: %{thread => the
  # pipeline its link to 4 was last written with}; mergeable: %{number => GitHub's
  # `mergeable` now}; merges: %{{thread, number} => the mergeability its link shows}.
  def initial_state,
    do: %{
      linked: %{},
      shown: %{},
      read: %{},
      host: Map.new(@numbers, &{&1, :open}),
      settled: MapSet.new(),
      said: %{},
      held: %{},
      refusals: %{},
      requested: MapSet.new(),
      ended: MapSet.new(),
      pipeline: :none,
      checks: %{},
      mergeable: Map.new(@github, &{&1, "MERGEABLE"}),
      merges: %{}
    }

  # An open pull request whose mergeability GitHub had worked out goes unknown often:
  # only the sweep after that says whether the link kept it.
  def command(state) do
    known =
      for {{_, n}, :open} <- state.shown, n in @github, state.mergeable[n] != "UNKNOWN", do: n

    frequency(
      [
        {4, {:call, __MODULE__, :link, [oneof(@threads), oneof(@numbers)]}},
        {6, {:call, __MODULE__, :sweep, []}},
        {4,
         {:call, __MODULE__, :host_says,
          [
            oneof(@numbers),
            oneof([:open, :open, :merged, :merged_untimed, :closed, :old_closed, :refused])
          ]}},
        {2, {:call, __MODULE__, :sweeps, [@refusal_limit]}},
        {2, {:call, __MODULE__, :request, [oneof(@numbers)]}},
        {3, {:call, __MODULE__, :seen, [oneof(@numbers), oneof(~w(open merged closed))]}},
        {3, {:call, __MODULE__, :comment, [oneof(@github)]}},
        {4, {:call, __MODULE__, :pipeline_says, [oneof(@pipelines)]}},
        {4, {:call, __MODULE__, :mergeable_says, [oneof(@github), oneof(@mergeable)]}},
        {3, {:call, __MODULE__, :minutes_pass, []}},
        {2, {:call, __MODULE__, :restart, []}},
        {2, {:call, __MODULE__, :settle, [oneof(@threads)]}},
        {3, {:call, __MODULE__, :unsettle, [oneof(@threads)]}},
        {1, {:call, __MODULE__, :damage, [oneof(@threads)]}}
      ] ++
        if(known == [],
          do: [],
          else: [{8, {:call, __MODULE__, :mergeable_says, [oneof(known), "UNKNOWN"]}}]
        )
    )
  end

  def precondition(state, {:call, _, :link, [thread, n]}),
    do: thread not in Map.get(state.linked, n, [])

  def precondition(state, {:call, _, :settle, [thread]}), do: thread not in state.settled
  def precondition(state, {:call, _, :unsettle, [thread]}), do: thread in state.settled
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :link, [thread, n]}) do
    state
    |> Map.update!(:linked, &Map.update(&1, n, [thread], fn threads -> [thread | threads] end))
    |> request_read(n)
  end

  def next_state(state, _result, {:call, _, :sweep, []}),
    do: Enum.reduce(due(state), state, &read(&2, &1))

  def next_state(state, _result, {:call, _, :sweeps, [k]}),
    do:
      Enum.reduce(1..k, state, fn _, state -> next_state(state, nil, {:call, nil, :sweep, []}) end)

  def next_state(state, _result, {:call, _, :host_says, [n, answer]}),
    do: %{state | host: Map.put(state.host, n, answer)}

  def next_state(state, _result, {:call, _, :pipeline_says, [pipeline]}),
    do: %{state | pipeline: pipeline}

  def next_state(state, _result, {:call, _, :mergeable_says, [n, mergeable]}),
    do: %{state | mergeable: Map.put(state.mergeable, n, mergeable)}

  def next_state(state, _result, {:call, _, :comment, [n]}),
    do: %{state | said: Map.update(state.said, n, 1, &(&1 + 1))}

  def next_state(state, _result, {:call, _, :request, [n]}),
    do: if(Map.has_key?(state.linked, n), do: request_read(state, n), else: state)

  def next_state(state, _result, {:call, _, :seen, [n, seen]}),
    do: if(seen_differs?(state, n, seen), do: request_read(state, n), else: state)

  def next_state(state, _result, {:call, _, :minutes_pass, []}),
    do: %{state | read: Map.new(state.read, fn {n, _} -> {n, :stale} end)}

  def next_state(state, _result, {:call, _, :restart, []}),
    do: %{state | read: %{}, refusals: %{}, requested: MapSet.new()}

  # A link that is not an object leaves the thread's other links as they were.
  def next_state(state, _result, {:call, _, :damage, [_thread]}), do: state

  def next_state(state, _result, {:call, _, :settle, [thread]}),
    do: %{state | settled: MapSet.put(state.settled, thread)}

  def next_state(state, _result, {:call, _, :unsettle, [thread]}),
    do: %{state | settled: MapSet.delete(state.settled, thread)}

  # What the host was asked about, in order of number, and the comments whose text was
  # read: the newest of each pull request read, unless a link to it holds it already.
  def postcondition(state, {:call, _, :sweeps, [k]}, {asked, bodies, checks}) do
    {expected, news, _state} =
      Enum.reduce(1..k, {[], [], state}, fn _, {expected, news, state} ->
        sweep = {:call, nil, :sweep, []}

        {expected ++ reads(state, sweep), news ++ news(state, reads(state, sweep)),
         next_state(state, nil, sweep)}
      end)

    asked == Enum.sort(expected) and bodies == Enum.sort(news) and
      checks_hold?(next_state(state, nil, {:call, nil, :sweeps, [k]}), checks)
  end

  def postcondition(state, call, {asked, bodies, checks}) do
    expected = reads(state, call)

    asked == expected and bodies == Enum.sort(news(state, expected)) and
      checks_hold?(next_state(state, nil, call), checks)
  end

  # What each thread's link to merge request 4 shows of its checks once a call is
  # done: none before a read wrote it, else the pipeline that read saw; and the
  # mergeability each open link to a GitHub pull request shows. A call that reads
  # nothing (nil) has nothing to show.
  defp checks_hold?(_state, nil), do: true

  defp checks_hold?(state, {checks, merges}) do
    pipelines =
      Map.new(Map.get(state.linked, @gitlab, []), fn thread ->
        {thread, checks_shown(Map.get(state.checks, thread, :none))}
      end)

    mergeability =
      for {{_, n} = link, :open} <- state.shown,
          n in @github,
          into: %{},
          do: {link, state.merges[link]}

    checks == pipelines and merges == mergeability
  end

  # The newest comment of each GitHub pull request in `reads` the host answers for,
  # unless a link to it holds it already.
  defp news(state, reads) do
    for n <- reads,
        n in @github,
        state.host[n] != :refused,
        said = Map.get(state.said, n, 0),
        said > 0,
        not Enum.any?(Map.get(state.linked, n, []), &(state.held[{&1, n}] == said)),
        do: comment_id(n, said)
  end

  defp reads(state, {:call, _, :sweep, []}), do: due(state)
  defp reads(_state, {:call, _, :link, [_, n]}), do: [n]

  defp reads(state, {:call, _, :request, [n]}),
    do: if(Map.has_key?(state.linked, n), do: [n], else: [])

  defp reads(state, {:call, _, :seen, [n, seen]}),
    do: if(seen_differs?(state, n, seen), do: [n], else: [])

  defp reads(_state, _call), do: []

  # Whether a link to a linked pull request, on any thread, shows another state than a
  # read saw.
  defp seen_differs?(state, n, seen) do
    Enum.any?(Map.get(state.linked, n, []), fn thread ->
      shown =
        case state.shown[{thread, n}] do
          :old_closed -> "closed"
          :merged_untimed -> "merged"
          nil -> nil
          shown -> Atom.to_string(shown)
        end

      shown != nil and shown != seen
    end)
  end

  # A request reads `n` at once, and every sweep after until the host answers or the
  # refusals end its watch.
  defp request_read(state, n),
    do: read(%{state | requested: MapSet.put(state.requested, n)}, n)

  # A read the host refuses changes no link; the 8th in a row marks every link of `n`,
  # read before or not, and drops the request.
  defp read(%{host: host} = state, n) when :erlang.map_get(n, host) == :refused do
    count = Map.get(state.refusals, n, 0) + 1

    if count < @refusal_limit do
      %{state | refusals: Map.put(state.refusals, n, count)}
    else
      %{
        state
        | refusals: Map.delete(state.refusals, n),
          requested: MapSet.delete(state.requested, n),
          ended: MapSet.union(state.ended, MapSet.new(state.linked[n], &{&1, n}))
      }
    end
  end

  # A read writes the host's answer to every link of `n`, except one that shows merged,
  # which only gains its merge time; the whole snapshot, comments included, is written
  # (and the refusal mark cleared) unless the answer would take a merged link's merge
  # (or merge time) away.
  defp read(state, n),
    do: %{
      state
      | shown:
          Enum.reduce(state.linked[n], state.shown, fn thread, shown ->
            case {shown[{thread, n}], state.host[n]} do
              {:merged_untimed, :merged} -> Map.put(shown, {thread, n}, :merged)
              {merged, _} when merged in [:merged, :merged_untimed] -> shown
              {_, answer} -> Map.put(shown, {thread, n}, answer)
            end
          end),
        checks:
          Enum.reduce(state.linked[n], state.checks, fn thread, checks ->
            if n != @gitlab or unmerges?(state.shown[{thread, n}], state.host[n]),
              do: checks,
              else: Map.put(checks, thread, state.pipeline)
          end),
        merges:
          Enum.reduce(state.linked[n], state.merges, fn thread, merges ->
            link = {thread, n}
            says = state.mergeable[n]

            cond do
              n not in @github or unmerges?(state.shown[link], state.host[n]) -> merges
              says == "UNKNOWN" and {state.shown[link], state.host[n]} == {:open, :open} -> merges
              true -> Map.put(merges, link, String.downcase(says))
            end
          end),
        held:
          Enum.reduce(state.linked[n], state.held, fn thread, held ->
            if unmerges?(state.shown[{thread, n}], state.host[n]),
              do: held,
              else: Map.put(held, {thread, n}, Map.get(state.said, n, 0))
          end),
        ended:
          Enum.reduce(state.linked[n], state.ended, fn thread, ended ->
            if unmerges?(state.shown[{thread, n}], state.host[n]),
              do: ended,
              else: MapSet.delete(ended, {thread, n})
          end),
        read: Map.put(state.read, n, :fresh),
        refusals: Map.delete(state.refusals, n),
        requested: MapSet.delete(state.requested, n)
    }

  # A link's `{checksState, failedChecks}` once written with `pipeline`.
  defp checks_shown(:none), do: {nil, nil}

  defp checks_shown(:failing),
    do: {"failing", [%{"name" => "test / lint", "url" => "https://gitlab.com/acme/lab/-/jobs/2"}]}

  defp checks_shown(:pending), do: {"pending", nil}
  defp checks_shown(:passing), do: {"passing", nil}

  defp unmerges?(:merged, answer), do: answer != :merged
  defp unmerges?(:merged_untimed, answer), do: answer not in [:merged, :merged_untimed]
  defp unmerges?(_shown, _answer), do: false

  # The pull requests a sweep must ask the host about: one requested; else, unless every
  # link is marked refused, one with a link never read, or one an unsettled thread's
  # link shows open, or closed lately or merged with no merge time, and not read for 15
  # minutes.
  defp due(state) do
    for {n, threads} <- Enum.sort(state.linked),
        live = for(t <- threads, t not in state.settled, do: state.shown[{t, n}]),
        n in state.requested or
          (not Enum.all?(threads, &({&1, n} in state.ended)) and
             (Enum.any?(threads, &(state.shown[{&1, n}] == nil)) or :open in live or
                ((:closed in live or :merged_untimed in live) and
                   state.read[n] in [nil, :stale]))),
        do: n
  end

  # --- the real side --------------------------------------------------------------

  def link(thread, n) do
    # The last read's snapshots reach the rows first, as before any other read.
    settle()

    asked(fn ->
      {:ok, _} =
        dispatch(
          thread,
          Map.merge(ref(n), %{
            "type" => "thread.pull-request.link",
            "url" => url(n),
            "source" => "manual"
          })
        )

      # The link is read at once; wait for that and for the snapshot to reach the rows.
      settle()
    end)
  end

  def sweep do
    settle()
    asked(fn -> :ok = HalC2.PullRequests.Sync.sweep() end)
  end

  # `k` sweeps in a row, as `k` minutes pass on a live MC, each on the rows the one
  # before wrote.
  def sweeps(k) do
    asked(fn ->
      for _ <- 1..k do
        settle()
        :ok = HalC2.PullRequests.Sync.sweep()
      end
    end)
  end

  def host_says(n, answer) do
    host(Map.put(host_now(), n, answer))
    {[], [], nil}
  end

  # GitLab's head pipeline for merge request 4 becomes `pipeline`.
  def pipeline_says(pipeline) do
    Process.put({__MODULE__, :pipeline}, pipeline)
    host(host_now())
    {[], [], nil}
  end

  # GitHub's `mergeable` for pull request `n` becomes `mergeable`, and nothing else of it
  # changes.
  def mergeable_says(n, mergeable) do
    Process.put({__MODULE__, :mergeable}, Map.put(mergeable_now(), n, mergeable))
    host(host_now())
    {[], [], nil}
  end

  # Once the rows are up to date, what each thread's link to merge request 4 shows of its
  # checks, `{checksState, failedChecks}`, and the mergeability each open link to a
  # GitHub pull request shows, by `{thread, number}`.
  defp shows do
    settle()

    links =
      for thread <- @threads,
          Process.get({__MODULE__, thread}),
          stored = HalC2.StreamState.get(HalC2.Streams.state(thread), "thread")[thread],
          %{} = link <- HalC2.Projection.PullRequests.stored(stored),
          do: {thread, link["number"], link["snapshot"] || %{}}

    {for({thread, @gitlab, shown} <- links, into: %{}) do
       {thread, {shown["checksState"], shown["failedChecks"]}}
     end,
     for({thread, n, %{"state" => "open"} = shown} <- links, n in @github, into: %{}) do
       {{thread, n}, shown["mergeability"]}
     end}
  end

  # A member comments on pull request `n`.
  def comment(n) do
    Process.put({__MODULE__, :said}, Map.update(said_now(), n, 1, &(&1 + 1)))
    host(host_now())
    {[], [], nil}
  end

  def request(n) do
    settle()

    asked(fn ->
      HalC2.PullRequests.Sync.request(ref(n))

      flush_sync()
    end)
  end

  def seen(n, seen) do
    settle()

    asked(fn ->
      HalC2.PullRequests.Sync.seen([Map.put(ref(n), "state", seen)])

      flush_sync()
    end)
  end

  # The time since the last read of every pull request passes 15 minutes.
  def minutes_pass do
    settle()
    now = System.system_time(:millisecond)

    asked(fn ->
      :sys.replace_state(HalC2.PullRequests.Sync, fn state ->
        %{
          state
          | last_synced: Map.new(state.last_synced, fn {key, _at} -> {key, now - @slow - 1} end)
        }
      end)
    end)
  end

  def restart do
    settle()
    asked(fn -> HalC2.Prop.restart_service(HalC2.PullRequests.Sync) end)
  end

  def settle(thread) do
    asked(fn ->
      {:ok, _} = dispatch(thread, %{"type" => "thread.settle"})
      settle()
    end)
  end

  def unsettle(thread) do
    asked(fn ->
      {:ok, _} = dispatch(thread, %{"type" => "thread.unsettle"})
      settle()
    end)
  end

  # The thread's stored links gain one that is not an object, as a damaged record
  # carries (hal-c2#2581); its row counts it as left out.
  def damage(thread) do
    ensure_thread(thread)
    settle()

    asked(fn ->
      stored = HalC2.StreamState.get(HalC2.Streams.state(thread), "thread")[thread]
      links = HalC2.Projection.PullRequests.stored(stored)

      {:ok, _} =
        HalC2.Streams.commit(thread, :thread, [
          {"thread", thread, %{"s" => %{"pullRequests" => links ++ [7]}}}
        ])

      settle()
    end)
  end

  defp ref(n) when n in @github,
    do: %{"host" => "github.com", "repository" => "acme/app", "number" => n}

  defp ref(@gitlab),
    do: %{"host" => "gitlab.com", "repository" => "acme/lab", "number" => @gitlab}

  defp ref(n), do: %{"host" => "bitbucket.org", "repository" => "acme/shop", "number" => n}

  defp url(n) when n in @github, do: "https://github.com/acme/app/pull/#{n}"
  defp url(@gitlab), do: "https://gitlab.com/acme/lab/-/merge_requests/#{@gitlab}"
  defp url(n), do: "https://bitbucket.org/acme/shop/pull-requests/#{n}"

  defp dispatch(thread, command) do
    ensure_thread(thread)

    HalC2.Orchestration.dispatch(
      Map.merge(
        %{"commandId" => "cmd-#{System.unique_integer([:positive])}", "threadId" => thread},
        command
      )
    )
  end

  defp ensure_thread(thread) do
    unless Process.get({__MODULE__, thread}) do
      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "thread.create",
          "threadId" => thread,
          "projectId" => "demo",
          "title" => thread,
          "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
          "runtimeMode" => "full-access",
          "interactionMode" => "default"
        })

      Process.put({__MODULE__, thread}, true)
    end
  end

  # Brings the sidebar rows up to date and lets Sync handle what that told it, and the
  # read of a newly linked pull request that follows (a message it sends itself).
  defp settle do
    for thread <- @threads,
        Process.get({__MODULE__, thread}),
        do: HalC2.Streams.flush_shell(thread)

    :sys.get_state(HalC2.Shell)
    flush_sync()

    for thread <- @threads,
        Process.get({__MODULE__, thread}),
        do: HalC2.Streams.flush_shell(thread)

    :sys.get_state(HalC2.Shell)
    flush_sync()
  end

  defp flush_sync do
    for _ <- 1..3, do: :sys.get_state(HalC2.PullRequests.Sync)
    :ok
  end

  # The numbers the fake hosts were asked about while `fun` ran, in order, one per read,
  # the comments whose text GitHub was asked for, in order, and what the links show once
  # it is done (`shows/0`).
  defp asked(fun) do
    before = File.stat!(log()).size
    served = length(HalC2.Test.FakeHttp.requests(http_log()))
    fun.()

    bitbucket =
      for %{"path" => @bitbucket_path} <-
            Enum.drop(HalC2.Test.FakeHttp.requests(http_log()), served),
          do: 3

    lines = binary_part(File.read!(log()), before, File.stat!(log()).size - before)
    calls = lines |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)

    gitlab =
      for %{"cmd" => "glab", "args" => args} <- calls,
          Enum.join(args, " ") =~ @gitlab_path,
          do: @gitlab

    requests =
      calls
      |> Enum.filter(&(&1["cmd"] == "gh" and Enum.join(&1["args"], " ") =~ "api graphql"))
      |> Enum.map(&JSON.decode!(&1["stdin"]))

    {requests
     |> Enum.flat_map(fn request ->
       query = request["query"] || ""
       if query =~ "PullRequestSummaries", do: numbers(query), else: []
     end)
     |> Enum.concat(bitbucket)
     |> Enum.concat(gitlab)
     |> Enum.sort(),
     requests
     |> Enum.flat_map(fn request ->
       if (request["query"] || "") =~ "PullRequestBodies",
         do: request["variables"]["ids"],
         else: []
     end)
     |> Enum.sort(), shows()}
  end

  defp comment_id(n, count), do: "IC_#{n}_#{count}"

  defp numbers(query),
    do:
      for([_, n] <- Regex.scan(~r/pullRequest\(number: (\d+)\)/, query), do: String.to_integer(n))

  # --- the fake host --------------------------------------------------------------

  defp fake_host(home) do
    Process.put({__MODULE__, :home}, home)
    work = Path.join(home, "work")
    bin = Path.join(home, "bin")
    File.mkdir_p!(work)
    File.mkdir_p!(bin)
    File.ln_s!(@fake_gh, Path.join(bin, "gh"))
    File.ln_s!(@fake_gh, Path.join(bin, "glab"))
    File.write!(rules_path(), "[]")
    File.write!(log_path(), "")

    for {dir, remote} <- [
          {work, "https://github.com/acme/app.git"},
          {Path.join(home, "lab"), "https://gitlab.com/acme/lab.git"}
        ] do
      File.mkdir_p!(dir)
      {_, 0} = System.cmd("git", ~w(init -q -b main), cd: dir)
      {_, 0} = System.cmd("git", ["remote", "add", "origin", remote], cd: dir)
    end

    HalC2.Prop.put_system_env("PATH", bin <> ":" <> System.get_env("PATH"))
    HalC2.Prop.put_system_env("FAKE_GH_RULES", rules_path())
    HalC2.Prop.put_system_env("FAKE_GH_LOG", log_path())
    HalC2.Prop.put_env(:gh_command, "gh")
  end

  # "demo", the GitHub checkout the threads are in, and "lab", the GitLab checkout
  # merge request 4 is read through.
  defp project(home) do
    for {id, dir} <- [{"demo", "work"}, {"lab", "lab"}] do
      {:ok, _} =
        HalC2.Projects.mutate(%{
          "type" => "project.create",
          "projectId" => id,
          "title" => id,
          "workspaceRoot" => Path.join(home, dir)
        })

      HalC2.Streams.flush_shell(id)
    end

    :sys.get_state(HalC2.Shell)
  end

  # Bitbucket's REST API, answering pull request 3 as `bitbucket/1` last said.
  defp fake_bitbucket do
    {:ok, log} = Agent.start(fn -> [] end)
    {:ok, answer} = Agent.start(fn -> nil end)
    Process.put({__MODULE__, :http_log}, log)
    Process.put({__MODULE__, :bitbucket}, answer)
    bitbucket(:open)

    routes = %{@bitbucket_path => fn _conn -> Agent.get(answer, & &1) end}

    {:ok, server} =
      Supervisor.start_child(
        Process.get({HalC2.Prop, :services}),
        Supervisor.child_spec(
          {Bandit, plug: {HalC2.Test.FakeHttp, {routes, log}}, port: 0, ip: :loopback},
          id: :bitbucket
        )
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    HalC2.Prop.put_system_env("HAL_C2_BITBUCKET_API_BASE_URL", "http://127.0.0.1:#{port}")
    HalC2.Prop.put_system_env("HAL_C2_BITBUCKET_ACCESS_TOKEN", "token")
    HalC2.Prop.put_system_env("HAL_C2_BITBUCKET_EMAIL", nil)
    HalC2.Prop.put_system_env("HAL_C2_BITBUCKET_API_TOKEN", nil)
  end

  defp http_log, do: Process.get({__MODULE__, :http_log})

  # Bitbucket answers pull request 3 as `answer` says: a 403 for a refusal, as for a
  # private repository this account may not read.
  defp bitbucket(:refused),
    do: answer({403, %{"type" => "error", "error" => %{"message" => "Access denied."}}})

  defp bitbucket(answer) do
    now = System.system_time(:millisecond)

    closed_on =
      case answer do
        ended when ended in [:merged, :closed] -> iso(now - 3_600_000)
        :old_closed -> iso(now - 2 * 86_400_000)
        _ -> nil
      end

    answer(
      {200,
       %{
         "id" => 3,
         "title" => "PR 3",
         "state" =>
           case answer do
             :open -> "OPEN"
             merged when merged in [:merged, :merged_untimed] -> "MERGED"
             _closed -> "DECLINED"
           end,
         "draft" => false,
         "links" => %{"html" => %{"href" => url(3)}},
         "source" => %{"branch" => %{"name" => "feature/3"}, "commit" => %{"hash" => "abc"}},
         "destination" => %{"branch" => %{"name" => "main"}},
         "updated_on" => "2030-01-01T00:00:00Z",
         "closed_on" => closed_on
       }}
    )
  end

  defp answer(reply), do: Agent.update(Process.get({__MODULE__, :bitbucket}), fn _ -> reply end)

  defp rules_path, do: Path.join(Process.get({__MODULE__, :home}), "rules.json")
  defp log_path, do: Path.join(Process.get({__MODULE__, :home}), "calls.jsonl")
  defp log, do: log_path()

  defp host_now, do: Process.get({__MODULE__, :host}) || initial_state().host
  defp said_now, do: Process.get({__MODULE__, :said}) || %{}

  defp mergeable_now,
    do: Process.get({__MODULE__, :mergeable}) || initial_state().mergeable

  # The hosts answer each pull request as `answers` says.
  defp host(answers) do
    Process.put({__MODULE__, :host}, answers)
    if Process.get({__MODULE__, :http_log}), do: bitbucket(answers[3])
    now = System.system_time(:millisecond)

    nodes =
      Map.new(Map.take(answers, @github), fn {n, answer} ->
        {"acme/app##{n}",
         %{
           "number" => n,
           "title" => "PR #{n}",
           "url" => "https://github.com/acme/app/pull/#{n}",
           "state" => state(answer),
           "isDraft" => false,
           "mergeable" => mergeable_now()[n],
           "headRefName" => "feature/#{n}",
           "baseRefName" => "main",
           "updatedAt" => "2030-01-01T00:00:00Z",
           "mergedAt" => if(answer == :merged, do: iso(now - 3_600_000)),
           "closedAt" =>
             case answer do
               :closed -> iso(now - 3_600_000)
               :old_closed -> iso(now - 2 * 86_400_000)
               _ -> nil
             end,
           "author" => %{"login" => "octocat"},
           "commits" => %{"nodes" => []},
           "comments" => %{"nodes" => comments(n)},
           "reviews" => %{"nodes" => []},
           "accessRefused" => answer == :refused
         }}
      end)

    rules = [
      gitlab_stages(Process.get({__MODULE__, :pipeline}, :none)),
      gitlab(answers[@gitlab], now),
      %{"args" => ["stacks?pull_request="], "stdout" => []},
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestSummaries"],
        "summaries" => nodes,
        "viewer" => "monalisa"
      },
      %{"args" => ["api graphql"], "stdin" => ["PullRequestBodies"], "bodies" => nodes}
    ]

    File.write!(rules_path(), JSON.encode!(rules))
  end

  # glab's answer for merge request 4: GitLab's 403 for a refusal, as for a project this
  # account may not read, else the merge request in that state.
  defp gitlab(:refused, _now),
    do: %{
      "cmd" => "glab",
      "args" => [@gitlab_path],
      "exit" => 1,
      "stderr" => "glab: 403 Forbidden (HTTP 403)\n"
    }

  defp gitlab(answer, now) do
    {state, merged_at, closed_at} =
      case answer do
        :open -> {"opened", nil, nil}
        :merged -> {"merged", iso(now - 3_600_000), nil}
        :merged_untimed -> {"merged", nil, nil}
        :closed -> {"closed", nil, iso(now - 3_600_000)}
        :old_closed -> {"closed", nil, iso(now - 2 * 86_400_000)}
      end

    %{
      "cmd" => "glab",
      "args" => [@gitlab_path],
      "stdout" => %{
        "iid" => @gitlab,
        "title" => "MR 4",
        "web_url" => url(@gitlab),
        "state" => state,
        "draft" => false,
        "source_branch" => "feature/4",
        "target_branch" => "main",
        "sha" => "abc",
        "updated_at" => "2030-01-01T00:00:00Z",
        "merged_at" => merged_at,
        "closed_at" => closed_at,
        "head_pipeline" =>
          if(Process.get({__MODULE__, :pipeline}, :none) != :none,
            do: %{"id" => 9, "project_id" => 5, "status" => "running"}
          )
      }
    }
  end

  # GitLab's GraphQL answer for merge request 4's head pipeline at its head "abc": a
  # "test" stage of a "build" job that passed and a "lint" job as `pipeline` says.
  defp gitlab_stages(pipeline) do
    lint =
      case pipeline do
        :failing -> "FAILED"
        :pending -> "RUNNING"
        _passing -> "SUCCESS"
      end

    jobs =
      for {{name, status}, i} <- Enum.with_index([{"build", "SUCCESS"}, {"lint", lint}], 1) do
        %{
          "name" => name,
          "status" => status,
          "allowFailure" => false,
          "retried" => false,
          "webPath" => "/acme/lab/-/jobs/#{i}",
          "detailedStatus" => %{"label" => String.downcase(status)},
          "downstreamPipeline" => nil
        }
      end

    %{
      "cmd" => "glab",
      "args" => ["api graphql", "headPipeline"],
      "stdout" => %{
        "data" => %{
          "project" => %{
            "mergeRequest" => %{
              "headPipeline" => %{
                "sha" => "abc",
                "path" => "/acme/lab/-/pipelines/9",
                "stages" => %{
                  "nodes" => [
                    %{
                      "name" => "test",
                      "status" => "running",
                      "detailedStatus" => %{"label" => "running", "detailsPath" => nil},
                      "jobs" => %{"nodes" => jobs, "pageInfo" => %{"hasNextPage" => false}}
                    }
                  ],
                  "pageInfo" => %{"hasNextPage" => false}
                }
              }
            }
          }
        }
      }
    }
  end

  # The last ten of the member's comments on `n`, oldest first, as the summary reads them.
  defp comments(n) do
    for count <- max(1, Map.get(said_now(), n, 0) - 9)..Map.get(said_now(), n, 0)//1 do
      %{
        "id" => comment_id(n, count),
        "createdAt" => iso(1_900_000_000_000 + count * 1000),
        "authorAssociation" => "MEMBER",
        "body" => "Note #{count}",
        "author" => %{"__typename" => "User", "login" => "ann"}
      }
    end
  end

  defp state(open) when open in [:open, :refused], do: "OPEN"
  defp state(merged) when merged in [:merged, :merged_untimed], do: "MERGED"
  defp state(_closed), do: "CLOSED"

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
