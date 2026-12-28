defmodule HalC2.PullRequestSyncPropTest do
  @moduledoc """
  A state machine over two threads and the four pull requests they may link, and a busy
  one with more finished links than its row carries, against
  `HalC2.PullRequests.Sync` reading a fake `gh` (GitHub's 1 and 2), a fake Bitbucket
  REST API (Bitbucket's 3) and a fake `glab` (GitLab's merge request 4): links, the host's answer changing
  (open, merged, merged with no merge time yet, closed a moment ago, closed days ago),
  threads settled and unsettled, archived and unarchived, a link removed and added back while a read of its pull
  request is out,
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
  - an archived thread's links are neither read for nor written, and a pull request only
    archived threads link is not read, not even by a request; unarchived, they are back
    in the sweep, with their count of refusals from the start;
  - a read elsewhere that saw a linked pull request in another state than its link
    shows (`seen/1`) reads it at once, and one that saw what the link shows does not;
  - a state another environment tells of (`told/1`) does the same, but once in five
    minutes for the same state of the same pull request, however often it is told, and
    the link takes what the host answers, never what was told;
  - a link showing a merged pull request stays merged, whatever a later read answers,
    and keeps its merge time once it has one;
    a link made later shows what the host answers then;
  - a thread whose stored links gain one that is not an object (hal-c2#2581) keeps
    its other links in the sweep, and no sweep fails over it;
  - a read fetches the text of the newest GitHub comment (the quote a wake carries) only
    when no link to the pull request holds that comment yet, in one batch, and a read
    whose comments did not change fetches none;
  - GitHub's reply to an action (`follow/3`) shows on the links that are older, with no
    read; it changes none that was updated later or shows a merge the reply does not, and
    has the pull request read when a link was never read or is marked refused, or was
    read while the action was under way and shows another state of the same update;
  - an answer that arrives once its link was removed and the pull request linked again
    changes nothing on the new link, which is read at once for itself, while the links
    that stayed take both answers (hal-c2#3225);
  - a read the host refuses (GitHub's FORBIDDEN, Bitbucket's and GitLab's HTTP 403) changes no link and is asked again at
    the next sweep, even of a pull request read lately; after 8 refused in a row for a link it
    is marked refused, one never read included, and the sweep leaves a pull request
    alone once every link to it is; a request reads it again, and a read the host answers clears the
    mark, except on a link the answer would take a merge away from. A restart starts
    the count over (upstream #29450);
  - a request the host keeps refusing goes on until every link of the pull request is
    marked, though they reach the 8 at different times (one unarchived meanwhile), and
    then ends;
  - a pull request the host says it does not have changes no link, takes what had it read
    and is asked about again after 15 minutes, though a link was never read or shows it
    open; a request reads it at once, and one the host has after all is swept as before
    (upstream #17800);
  - a read of GitLab's merge request writes its head pipeline's checks to its links:
    failing with the failed job named, pending, passing, or none without a pipeline,
    on the same links a read writes the rest of the snapshot to;
  - an open link of a GitHub pull request shows the mergeability GitHub last worked out:
    "unknown" while it works it out again leaves an unchanged one as it was (upstream
    #22022), also when the sweep goes by rows that do not show the last read yet
    (hal-c2#3987);
  - a request finds the finished link a thread's row leaves out, also when it took the
    place of another one left out and the row stayed as it was (hal-c2#3808), and one
    made before the thread had the link reads it once it does;
  - a client that reads which threads are linked to each pull request only when it is told
    to shows what `pullRequests.linkedThreads` answers after every command, a restart of
    the Sync process included, and no sweep, read or respelling tells it to (upstream
    #35865);
  - all of it holds however a request, a read elsewhere and a thread's stored links write
    the repository's name: links that come to write it another way are read no more.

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
  # The thread with more finished links than its row carries, those it does carry, and the
  # pull requests of which one at a time is the link left out.
  @busy "t3"
  @carried Enum.to_list(101..120)
  @left_out [5, 6, 7]
  # Failing twice as often: its failed job is what a wake names.
  @pipelines [:none, :failing, :failing, :pending, :passing]
  # GitHub's `mergeable`; it is unknown again each time the base branch moves.
  @mergeable ~w(MERGEABLE CONFLICTING UNKNOWN UNKNOWN)
  # When the hosts say each pull request was updated; a reply may say before or after.
  @updated "2030-01-01T00:00:00.000Z"
  @updates ["2029-01-01T00:00:00.000Z", @updated, "2031-01-01T00:00:00.000Z"]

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
                  HalC2.PullRequests.Refreshes,
                  {HalC2.PullRequests.Sync, interval: nil}
                ])

                {:ok, _} = HalC2.PullRequests.Refreshes.subscribe(self())
                Process.delete({__MODULE__, :client})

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
  # was written with}; refusals: %{{thread, number} => refused reads in a row}; requested: the
  # numbers a request asked for that no answered read has taken yet; ended: the
  # {thread, number} links marked refused; pipeline: GitLab's head pipeline for merge
  # request 4 now (:none, :failing, :pending or :passing); checks: %{thread => the
  # pipeline its link to 4 was last written with}; archived: the threads archived;
  # mergeable: %{number => GitHub's `mergeable` now}; merges: %{{thread, number} => the
  # mergeability its link was last written with}; busy: the pull request the busy thread's
  # row leaves out, nil before it has links; missed: the ones of @left_out a request found
  # no link to; absent: the numbers the host last said it does not have; updates:
  # %{{thread, number} => when a reply its link follows says it was updated}.
  def initial_state,
    do: %{
      linked: %{},
      shown: %{},
      read: %{},
      host: Map.new(@numbers, &{&1, :open}),
      settled: MapSet.new(),
      archived: MapSet.new(),
      said: %{},
      held: %{},
      refusals: %{},
      requested: MapSet.new(),
      ended: MapSet.new(),
      pipeline: :none,
      checks: %{},
      mergeable: Map.new(@github, &{&1, "MERGEABLE"}),
      merges: %{},
      busy: nil,
      missed: MapSet.new(),
      absent: MapSet.new(),
      told: MapSet.new(),
      updates: %{}
    }

  # An open pull request whose mergeability GitHub had worked out goes unknown often:
  # only the sweep after that says whether the link kept it.
  def command(state) do
    known =
      for {{_, n}, :open} <- state.shown, n in @github, state.mergeable[n] != "UNKNOWN", do: n

    unknown =
      if known == [],
        do: [],
        else: [{8, {:call, __MODULE__, :mergeable_says, [oneof(known), "UNKNOWN"]}}]

    frequency(
      relinks(state) ++
        [
          {4, {:call, __MODULE__, :link, [oneof(@threads), oneof(@numbers)]}},
          {6, {:call, __MODULE__, :sweep, []}},
          {4,
           {:call, __MODULE__, :host_says,
            [
              oneof(@numbers),
              oneof([
                :open,
                :open,
                :merged,
                :merged_untimed,
                :closed,
                :old_closed,
                :refused,
                :missing,
                :missing
              ])
            ]}},
          {2, {:call, __MODULE__, :sweeps, [@refusal_limit]}},
          {2, {:call, __MODULE__, :request, [oneof(@numbers)]}},
          {3, {:call, __MODULE__, :seen, [oneof(@numbers), oneof(~w(open merged closed))]}},
          {3, {:call, __MODULE__, :told, [oneof(@numbers), oneof(~w(open merged closed))]}},
          {10, replies(state)},
          {3, {:call, __MODULE__, :comment, [oneof(@github)]}},
          {4, {:call, __MODULE__, :pipeline_says, [oneof(@pipelines)]}},
          {4, {:call, __MODULE__, :mergeable_says, [oneof(@github), oneof(@mergeable)]}},
          {3, {:call, __MODULE__, :minutes_pass, []}},
          {2, {:call, __MODULE__, :restart, []}},
          {2, {:call, __MODULE__, :settle, [oneof(@threads)]}},
          {3, {:call, __MODULE__, :unsettle, [oneof(@threads)]}},
          {2, {:call, __MODULE__, :archive, [oneof(@threads)]}},
          {3, {:call, __MODULE__, :unarchive, [oneof(@threads)]}},
          {1, {:call, __MODULE__, :damage, [oneof(@threads)]}},
          {3, {:call, __MODULE__, :respell, [oneof([@busy | @threads])]}},
          {2, {:call, __MODULE__, :busy, [oneof(@left_out)]}},
          {2, {:call, __MODULE__, :request_left_out, [oneof(@left_out)]}},
          {2, left_out_replaced()}
        ] ++
        seen_differently(state) ++
        told_again(state) ++
        requests_twice(state) ++ refused_apart(state) ++ sweeps_behind(state) ++ unknown
    )
  end

  # A read that saw another state than a link in use shows, which has to find that link.
  defp seen_differently(state) do
    differing =
      for {n, _} <- state.linked,
          active(state, n) != [],
          seen <- ~w(open merged closed),
          seen_differs?(state, n, seen),
          do: {n, seen}

    for {n, seen} <- differing, do: {2, {:call, __MODULE__, :seen, [n, seen]}}
  end

  # What was told already, told again.
  defp told_again(state),
    do: for({n, seen} <- state.told, do: {2, {:call, __MODULE__, :told, [n, seen]}})

  # Replies to three actions in a row on one pull request, first linked to a thread that is
  # not: only of a link in use does a reply say anything.
  defp replies(state) do
    let {n, thread} <- {oneof(@github), oneof(@threads)} do
      linked? = thread in state.archived or thread in Map.get(state.linked, n, [])
      link = if linked?, do: [], else: [link: [thread, n]]
      {:call, __MODULE__, :together, [link ++ for(_ <- 1..3, do: {:follow, reply(n)})]}
    end
  end

  defp reply(n),
    do: [n, oneof([:open, :closed, :merged]), oneof(@updates), oneof([:before, :meanwhile])]

  # Two requests in a row for a linked pull request, each with what the host answers it.
  defp requests_twice(state) do
    answer = {oneof([:open, :open, :open, :closed]), oneof(@mergeable)}

    case for {n, _} <- state.linked, active(state, n) != [], do: n do
      [] -> []
      linked -> [{8, {:call, __MODULE__, :request_twice, [oneof(linked), answer, answer]}}]
    end
  end

  # The link the busy thread's row leaves out, looked for in vain and then replaced by the
  # one asked for next.
  defp left_out_replaced do
    let [first, then] <- [oneof(@left_out), oneof(@left_out)] do
      {:call, __MODULE__, :together,
       [
         [
           busy: [first],
           request_left_out: [rem(first, 3) + 5],
           busy: [then],
           request_left_out: [then]
         ]
       ]}
    end
  end

  # Two sweeps, the second by the rows from before the first, on a pull request that has a
  # new comment each time and the mergeability GitHub gives then: mostly one the link did
  # not have, then unknown, which is when the older value could come back (hal-c2#3987).
  defp sweeps_behind(state) do
    case for {{_, n} = link, :open} <- state.shown, n in @github, do: {n, state.merges[link]} do
      [] ->
        []

      open ->
        [
          {16,
           let {n, had} <- oneof(open) do
             other = if had == "mergeable", do: "CONFLICTING", else: "MERGEABLE"
             first = frequency([{3, other}, {1, oneof(~w(MERGEABLE CONFLICTING))}])
             second = frequency([{3, "UNKNOWN"}, {1, oneof(@mergeable)}])
             {:call, __MODULE__, :sweep_behind, [n, first, second]}
           end}
        ]
    end
  end

  # A pull request both threads link, finished, is asked for and refused while one of
  # them is archived; back, its link is the later one to be marked. Commands on their own
  # rarely line up so.
  defp refused_apart(%{archived: archived} = state) do
    if MapSet.size(archived) > 0 do
      []
    else
      [
        {3,
         let {n, away, finished, before} <-
               {oneof(@numbers), oneof(@threads), oneof([:merged, :old_closed]), integer(1, 8)} do
           links = for t <- @threads, t not in Map.get(state.linked, n, []), do: {:link, [t, n]}

           {:call, __MODULE__, :together,
            [
              links ++
                [
                  host_says: [n, finished],
                  request: [n],
                  host_says: [n, :refused],
                  archive: [away],
                  request: [n],
                  sweeps: [before],
                  unarchive: [away],
                  sweeps: [@refusal_limit + 2]
                ]
            ]}
         end}
      ]
    end
  end

  # A link that is there, removed and added back while its read is out: that read answers
  # one thing, and the host another by the time the new link is read.
  defp relinks(state) do
    answers = [:open, :merged, :closed, :refused, :missing]

    case for {n, threads} <- state.linked, thread <- threads, do: {thread, n} do
      [] ->
        []

      links ->
        [
          {8,
           let {thread, n} <- oneof(links) do
             {:call, __MODULE__, :relink_late, [thread, n, oneof(answers), oneof(answers)]}
           end}
        ]
    end
  end

  def precondition(state, {:call, _, :link, [thread, n]}),
    do: thread not in state.archived and thread not in Map.get(state.linked, n, [])

  def precondition(state, {:call, _, :request_twice, [n, _first, _second]}),
    do: active(state, n) != []

  # Rows put back as they were tell the sync nothing new only when each link was read
  # before.
  def precondition(state, {:call, _, :sweep_behind, _args}) do
    Enum.all?(state.linked, fn {n, threads} ->
      state.host[n] not in [:refused, :missing] and
        Enum.all?(threads, &(state.shown[{&1, n}] != nil))
    end)
  end

  def precondition(state, {:call, _, :relink_late, [thread, n, _out, _later]}),
    do: thread in active(state, n)

  # An archived thread is neither settled nor unsettled.
  def precondition(state, {:call, _, :settle, [thread]}),
    do: thread not in state.settled and thread not in state.archived

  def precondition(state, {:call, _, :unsettle, [thread]}),
    do: thread in state.settled and thread not in state.archived

  def precondition(state, {:call, _, :archive, [thread]}), do: thread not in state.archived
  def precondition(state, {:call, _, :unarchive, [thread]}), do: thread in state.archived

  def precondition(state, {:call, _, :together, [steps]}) do
    {_state, met?} =
      Enum.reduce(steps, {state, true}, fn step, {state, met?} ->
        met? = met? and precondition(state, call(step))
        {if(met?, do: next_state(state, nil, call(step)), else: state), met?}
      end)

    met?
  end

  def precondition(_state, _call), do: true

  defp call({name, args}), do: {:call, __MODULE__, name, args}

  def next_state(state, _result, {:call, _, :together, [steps]}),
    do: Enum.reduce(steps, state, &next_state(&2, nil, call(&1)))

  def next_state(state, _result, {:call, _, :link, [thread, n]}) do
    state
    |> Map.update!(:linked, &Map.update(&1, n, [thread], fn threads -> [thread | threads] end))
    |> request_read(n)
  end

  # The read that is out when the link is replaced answers `out` to the links that
  # stayed; then the new link is read, and the host answers `later`.
  def next_state(state, _result, {:call, _, :relink_late, [thread, n, out, later]}),
    do:
      state
      |> says(n, out)
      |> request_read(n)
      |> replaced(thread, n, later)
      |> request_read(n)

  def next_state(state, _result, {:call, _, :sweep, []}),
    do: Enum.reduce(due(state), swept(state), &read(&2, &1))

  def next_state(state, _result, {:call, _, :sweeps, [k]}),
    do:
      Enum.reduce(1..k, state, fn _, state -> next_state(state, nil, {:call, nil, :sweep, []}) end)

  def next_state(state, _result, {:call, _, :host_says, [n, answer]}),
    do: says(state, n, answer)

  def next_state(state, _result, {:call, _, :pipeline_says, [pipeline]}),
    do: %{state | pipeline: pipeline}

  def next_state(state, _result, {:call, _, :mergeable_says, [n, mergeable]}),
    do: %{state | mergeable: Map.put(state.mergeable, n, mergeable)}

  def next_state(state, _result, {:call, _, :comment, [n]}),
    do: %{state | said: Map.update(state.said, n, 1, &(&1 + 1))}

  def next_state(state, _result, {:call, _, :request, [n]}),
    do: if(Map.has_key?(state.linked, n), do: request_read(state, n), else: state)

  def next_state(state, _result, {:call, _, :request_twice, [n, first, second]}),
    do: state |> changed(n, first) |> request_read(n) |> changed(n, second) |> request_read(n)

  def next_state(state, _result, {:call, _, :sweep_behind, [n, first, second]}) do
    {_before, between, behind} = behind(state, n, first, second)
    Enum.reduce(behind, swept(between), &read(&2, &1))
  end

  def next_state(state, _result, {:call, _, :busy, [n]}) do
    found? = n in state.missed
    state = %{state | busy: n, missed: MapSet.delete(state.missed, n)}
    if found?, do: swept(state), else: state
  end

  def next_state(state, _result, {:call, _, :request_left_out, [n]}),
    do: if(state.busy == n, do: swept(state), else: update_in(state.missed, &MapSet.put(&1, n)))

  def next_state(state, _result, {:call, _, :seen, [n, seen]}),
    do: if(seen_differs?(state, n, seen), do: request_read(state, n), else: state)

  def next_state(state, _result, {:call, _, :follow, [n | _] = args} = call) do
    followed =
      for thread <- active(state, n), link = {thread, n}, reduce: state do
        state ->
          if follows(state, link, args) == :follows, do: followed(state, link, args), else: state
      end

    if reads(state, call) == [], do: followed, else: request_read(followed, n)
  end

  def next_state(state, _result, {:call, _, :told, [n, seen]}) do
    if told_news?(state, n, seen),
      do: request_read(%{state | told: MapSet.put(state.told, {n, seen})}, n),
      else: state
  end

  def next_state(state, _result, {:call, _, :minutes_pass, []}),
    do: %{
      state
      | read: Map.new(state.read, fn {n, _} -> {n, :stale} end),
        told: MapSet.new()
    }

  def next_state(state, _result, {:call, _, :restart, []}),
    do: %{
      state
      | read: %{},
        refusals: %{},
        requested: MapSet.new(),
        missed: MapSet.new(),
        absent: MapSet.new(),
        told: MapSet.new()
    }

  # A link that is not an object leaves the thread's other links as they were, and one
  # whose repository is written another way is the same link.
  def next_state(state, _result, {:call, _, name, [_thread]}) when name in [:damage, :respell],
    do: state

  def next_state(state, _result, {:call, _, :settle, [thread]}),
    do: %{state | settled: MapSet.put(state.settled, thread)}

  def next_state(state, _result, {:call, _, :unsettle, [thread]}),
    do: %{state | settled: MapSet.delete(state.settled, thread)}

  def next_state(state, _result, {:call, _, :archive, [thread]}),
    do: %{state | archived: MapSet.put(state.archived, thread)}

  def next_state(state, _result, {:call, _, :unarchive, [thread]}),
    do: %{state | archived: MapSet.delete(state.archived, thread)}

  # The host's answer for `n` becomes `answer`, and GitHub's `mergeable` with it.
  defp changed(state, n, {answer, mergeable}) do
    state = says(state, n, answer)
    if n in @github, do: put_in(state.mergeable[n], mergeable), else: state
  end

  # What `sweep_behind/3` meets: the state its first sweep starts from, the one its second
  # does, and the pull requests that one reads, going by the links as `state` shows them.
  defp behind(state, n, first, second) do
    before = commented(state, n, first)
    between = before |> next_state(nil, {:call, nil, :sweep, []}) |> commented(n, second)
    {before, between, due(%{between | shown: state.shown, ended: state.ended})}
  end

  defp commented(state, n, mergeable) do
    state = next_state(state, nil, {:call, nil, :comment, [n]})
    put_in(state.mergeable[n], mergeable)
  end

  # The threads linking `n` a sweep sees: an archived one's links are not in it.
  defp active(state, n),
    do: for(t <- Map.get(state.linked, n, []), t not in state.archived, do: t)

  # Any sweep, one a request starts included, forgets what it kept of the pull requests
  # and links it no longer sees.
  defp swept(state) do
    seen = for n <- @numbers, active(state, n) != [], do: n

    %{
      state
      | read: Map.take(state.read, seen),
        requested: MapSet.intersection(state.requested, MapSet.new(seen)),
        absent: MapSet.intersection(state.absent, MapSet.new(seen)),
        refusals: Map.reject(state.refusals, fn {{t, _n}, _count} -> t in state.archived end)
    }
  end

  # What a reply makes of a link: whether it takes it (`:follows`), keeps what it shows
  # (`:stands`) or has to be read (`:unsure`). `read` is when the link was last read, or
  # last followed a reply: before the action was asked for, or meanwhile.
  defp follows(state, link, [_n, says, updated, read]) do
    shown = state.shown[link]
    was = {shown in [:merged, :merged_untimed], Map.get(state.updates, link, @updated)}
    now = {says == :merged, updated}

    cond do
      shown == nil or link in state.ended -> :unsure
      was > now or (was == now and {shown, says} == {:open, :open}) -> :stands
      was == now and read == :meanwhile -> :unsure
      true -> :follows
    end
  end

  # The reply says nothing of the mergeability, which only an open pull request has.
  defp followed(state, link, [_n, says, updated, _read]) do
    %{
      state
      | shown: Map.put(state.shown, link, says),
        updates: Map.put(state.updates, link, updated),
        merges: if(says == :open, do: state.merges, else: Map.put(state.merges, link, "unknown"))
    }
  end

  defp says(state, n, answer), do: %{state | host: Map.put(state.host, n, answer)}

  # The link is another one, which shows nothing yet.
  defp replaced(state, thread, n, later) do
    link = {thread, n}

    %{
      state
      | host: Map.put(state.host, n, later),
        shown: Map.delete(state.shown, link),
        held: Map.delete(state.held, link),
        merges: Map.delete(state.merges, link),
        updates: Map.delete(state.updates, link),
        refusals: Map.delete(state.refusals, link),
        ended: MapSet.delete(state.ended, link),
        checks: if(n == @gitlab, do: Map.delete(state.checks, thread), else: state.checks)
    }
  end

  # What the host was asked about, in order of number, and the comments whose text was
  # read: the newest of each pull request read, unless a link to it holds it already.
  # The new link shows nothing while its own first read is out. That read starts as soon
  # as the row shows the link, and goes by what the late answer wrote the others.
  def postcondition(state, {:call, _, :relink_late, [thread, n, out, later]} = call, result) do
    {before_first_read, {asked, bodies, links}} = result
    state_out = says(state, n, out)
    first = news(state_out, [n])

    then = news(replaced(request_read(state_out, n), thread, n, later), [n])

    before_first_read == {nil, nil} and asked == [n, n] and bodies == Enum.sort(first ++ then) and
      links_hold?(next_state(state, nil, call), links)
  end

  def postcondition(state, {:call, _, :together, [steps]}, results) do
    {_state, held?} =
      Enum.zip_reduce(steps, results, {state, true}, fn step, result, {state, held?} ->
        {next_state(state, nil, call(step)), held? and postcondition(state, call(step), result)}
      end)

    held?
  end

  # The second read goes by what the first one wrote, whatever the rows show by then.
  def postcondition(state, {:call, _, :request_twice, [n, first, second]} = call, result) do
    {asked, bodies, links} = result
    before = changed(state, n, first)
    between = before |> request_read(n) |> changed(n, second)

    asked == [n, n] and bodies == Enum.sort(news(before, [n]) ++ news(between, [n])) and
      links_hold?(next_state(state, nil, call), links)
  end

  def postcondition(state, {:call, _, :sweep_behind, args} = call, {asked, bodies, links}) do
    [n, first, second] = args
    {before, between, behind} = behind(state, n, first, second)

    bodies ==
      Enum.sort(news(before, due(before)) ++ news(%{between | held: state.held}, behind)) and
      asked == Enum.sort(due(before) ++ behind) and
      links_hold?(next_state(state, nil, call), links)
  end

  def postcondition(state, {:call, _, :sweeps, [k]}, {asked, bodies, links}) do
    {expected, news, _state} =
      Enum.reduce(1..k, {[], [], state}, fn _, {expected, news, state} ->
        sweep = {:call, nil, :sweep, []}

        {expected ++ reads(state, sweep), news ++ news(state, reads(state, sweep)),
         next_state(state, nil, sweep)}
      end)

    asked == Enum.sort(expected) and bodies == Enum.sort(news) and
      links_hold?(next_state(state, nil, {:call, nil, :sweeps, [k]}), links)
  end

  def postcondition(state, call, {asked, bodies, links}) do
    expected = reads(state, call)

    asked == expected and bodies == Enum.sort(news(state, expected)) and
      links_hold?(next_state(state, nil, call), links)
  end

  # What each link shows once a call is done: the state its last read wrote (nil before
  # one), whether it is marked refused, for merge request 4 the checks (none before a
  # read wrote it, else the pipeline that read saw), and for an open GitHub pull request
  # its mergeability. A call that reads nothing (nil) has nothing to show.
  defp links_hold?(_state, nil), do: true

  defp links_hold?(state, links) do
    links ==
      for {n, threads} <- state.linked, thread <- threads, into: %{} do
        link = {thread, n}
        checks = if n == @gitlab, do: checks_shown(Map.get(state.checks, thread, :none))
        merges = if n in @github and state.shown[link] == :open, do: state.merges[link]
        {link, {state_shown(state.shown[link]), link in state.ended, checks, merges}}
      end
  end

  defp state_shown(nil), do: nil
  defp state_shown(:old_closed), do: "closed"
  defp state_shown(:merged_untimed), do: "merged"
  defp state_shown(shown), do: Atom.to_string(shown)

  # The newest comment of each GitHub pull request in `reads` the host answers for,
  # unless a link to it holds it already.
  defp news(state, reads) do
    for n <- reads,
        n in @github,
        state.host[n] not in [:refused, :missing],
        said = Map.get(state.said, n, 0),
        said > 0,
        not Enum.any?(active(state, n), &(state.held[{&1, n}] == said)),
        do: comment_id(n, said)
  end

  defp reads(state, {:call, _, :sweep, []}), do: due(state)
  defp reads(_state, {:call, _, :link, [_, n]}), do: [n]

  defp reads(state, {:call, _, :request, [n]}),
    do: if(active(state, n) == [], do: [], else: [n])

  defp reads(state, {:call, _, :seen, [n, seen]}),
    do: if(active(state, n) != [] and seen_differs?(state, n, seen), do: [n], else: [])

  defp reads(state, {:call, _, :follow, [n | _] = args}),
    do:
      if(Enum.any?(active(state, n), &(follows(state, {&1, n}, args) == :unsure)),
        do: [n],
        else: []
      )

  defp reads(state, {:call, _, :told, [n, seen]}),
    do: if(active(state, n) != [] and told_news?(state, n, seen), do: [n], else: [])

  defp reads(state, {:call, _, :busy, [n]}), do: if(n in state.missed, do: [n], else: [])

  defp reads(state, {:call, _, :request_left_out, [n]}),
    do: if(state.busy == n, do: [n], else: [])

  defp reads(_state, _call), do: []

  # Whether a link to a linked pull request, on any thread, archived or not, shows another state than a
  # read saw.
  defp seen_differs?(state, n, seen) do
    Enum.any?(Map.get(state.linked, n, []), fn thread ->
      shown = state_shown(state.shown[{thread, n}])
      shown != nil and shown != seen
    end)
  end

  defp told_news?(state, n, seen),
    do: seen_differs?(state, n, seen) and {n, seen} not in state.told

  # A request reads `n` at once, and every sweep after until the host answers or the
  # refusals end its watch; nothing when only archived threads link it.
  defp request_read(state, n) do
    state = swept(%{state | requested: MapSet.put(state.requested, n)})
    if active(state, n) == [], do: state, else: read(state, n)
  end

  # A read the host refuses changes no link; the 8th in a row for a link marks it, read
  # before or not. The one that leaves no link of `n` unmarked ends the request, and the
  # counts of all start over.
  defp read(%{host: host} = state, n) when :erlang.map_get(n, host) == :refused do
    counts = Map.new(active(state, n), &{{&1, n}, Map.get(state.refusals, {&1, n}, 0) + 1})
    marked = for {link, @refusal_limit} <- counts, do: link
    ended = MapSet.union(state.ended, MapSet.new(marked))
    over? = marked != [] and Enum.all?(Map.keys(counts), &(&1 in ended))

    %{
      state
      | refusals:
          state.refusals
          |> Map.merge(counts)
          |> Map.drop(if(over?, do: Map.keys(counts), else: marked)),
        requested: if(over?, do: MapSet.delete(state.requested, n), else: state.requested),
        ended: ended,
        absent: MapSet.delete(state.absent, n)
    }
  end

  # One the host does not have changes no link either, but is an answer.
  defp read(%{host: host} = state, n) when :erlang.map_get(n, host) == :missing,
    do: %{
      state
      | read: Map.put(state.read, n, :fresh),
        refusals: Map.drop(state.refusals, Enum.map(active(state, n), &{&1, n})),
        requested: MapSet.delete(state.requested, n),
        absent: MapSet.put(state.absent, n)
    }

  # A read writes the host's answer to every link of `n`, except one that shows merged,
  # which only gains its merge time; the whole snapshot, comments included, is written
  # (and the refusal mark cleared) unless the answer would take a merged link's merge
  # (or merge time) away.
  defp read(state, n),
    do: %{
      state
      | shown:
          Enum.reduce(active(state, n), state.shown, fn thread, shown ->
            case {shown[{thread, n}], state.host[n]} do
              {:merged_untimed, :merged} -> Map.put(shown, {thread, n}, :merged)
              {merged, _} when merged in [:merged, :merged_untimed] -> shown
              {_, answer} -> Map.put(shown, {thread, n}, answer)
            end
          end),
        checks:
          Enum.reduce(active(state, n), state.checks, fn thread, checks ->
            if n != @gitlab or unmerges?(state.shown[{thread, n}], state.host[n]),
              do: checks,
              else: Map.put(checks, thread, state.pipeline)
          end),
        merges:
          Enum.reduce(active(state, n), state.merges, fn thread, merges ->
            link = {thread, n}
            says = state.mergeable[n]

            cond do
              n not in @github or unmerges?(state.shown[link], state.host[n]) -> merges
              says == "UNKNOWN" and unchanged?(state, link) -> merges
              true -> Map.put(merges, link, String.downcase(says))
            end
          end),
        updates:
          Map.reject(state.updates, fn {{thread, number} = link, _updated} ->
            number == n and thread not in state.archived and
              not unmerges?(state.shown[link], state.host[n])
          end),
        held:
          Enum.reduce(active(state, n), state.held, fn thread, held ->
            if unmerges?(state.shown[{thread, n}], state.host[n]),
              do: held,
              else: Map.put(held, {thread, n}, Map.get(state.said, n, 0))
          end),
        ended:
          Enum.reduce(active(state, n), state.ended, fn thread, ended ->
            if unmerges?(state.shown[{thread, n}], state.host[n]),
              do: ended,
              else: MapSet.delete(ended, {thread, n})
          end),
        read: Map.put(state.read, n, :fresh),
        refusals: Map.drop(state.refusals, Enum.map(active(state, n), &{&1, n})),
        requested: MapSet.delete(state.requested, n),
        absent: MapSet.delete(state.absent, n)
    }

  # Whether an open link shows the update the host answers now.
  defp unchanged?(state, {_thread, n} = link),
    do:
      {state.shown[link], state.host[n]} == {:open, :open} and
        Map.get(state.updates, link, @updated) == @updated

  # A link's `{checksState, failedChecks}` once written with `pipeline`.
  defp checks_shown(:none), do: {nil, nil}

  defp checks_shown(:failing),
    do: {"failing", [%{"name" => "test / lint", "url" => "https://gitlab.com/acme/lab/-/jobs/2"}]}

  defp checks_shown(:pending), do: {"pending", nil}
  defp checks_shown(:passing), do: {"passing", nil}

  defp unmerges?(:merged, answer), do: answer != :merged
  defp unmerges?(:merged_untimed, answer), do: answer not in [:merged, :merged_untimed]
  defp unmerges?(_shown, _answer), do: false

  # The pull requests a sweep must ask the host about, of those a thread not archived
  # links, by those threads' links: one requested; else, unless every
  # link is marked refused or the host said less than 15 minutes ago it does not have it, one with a link never read, or one an unsettled thread's
  # link shows open, or closed lately or merged with no merge time, and not read for 15
  # minutes.
  defp due(state) do
    for n <- @numbers,
        threads = active(state, n),
        threads != [],
        live = for(t <- threads, t not in state.settled, do: state.shown[{t, n}]),
        n in state.requested or
          (not Enum.all?(threads, &({&1, n} in state.ended)) and
             not (n in state.absent and state.read[n] == :fresh) and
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
      {:ok, _} = dispatch(thread, link_command(n))

      # The link is read at once; wait for that and for the snapshot to reach the rows.
      settle()
    end)
  end

  # A request reads `n`, which the host answers with `out`; before that is written, the
  # link of `thread` to it is removed and added back, and the host's answer becomes
  # `later`. Returns what the new
  # link shows, `{snapshot, accessRefused}`, while the read of its own that follows is
  # out, or `:never_read`, with what `asked/1` does.
  def relink_late(thread, n, out, later) do
    settle()
    host(Map.put(host_now(), n, out))
    test = self()

    HalC2.Prop.put_env(:pull_request_reader, fn refs ->
      answers = HalC2.PullRequests.summaries(refs)
      send(test, {:read_out, self()})

      receive do
        :answer -> answers
      after
        60_000 -> %{}
      end
    end)

    result =
      asked(fn ->
        HalC2.PullRequests.Sync.request(spelled(n))

        receive do
          {:read_out, reader} ->
            {:ok, %{"wasLinked" => true}} =
              dispatch(thread, Map.put(ref(n), "type", "thread.pull-request.unlink"))

            {:ok, %{"linked" => true}} = dispatch(thread, link_command(n))
            host(Map.put(host_now(), n, later))
            send(reader, :answer)
        after
          60_000 -> raise "the request read nothing"
        end

        receive do
          {:read_out, reader} ->
            Application.delete_env(:hal_c2, :pull_request_reader)
            link = Enum.find(links(thread), &(is_map(&1) and &1["number"] == n))
            send(test, {:first_read, {link["snapshot"], link["accessRefused"]}})
            send(reader, :answer)
        after
          30_000 ->
            Application.delete_env(:hal_c2, :pull_request_reader)
            send(test, {:first_read, :never_read})
        end

        settle()
      end)

    receive do
      {:first_read, shown} -> {shown, result}
    after
      0 -> raise "no first read was reported"
    end
  end

  # The thread's links as stored.
  defp links(thread) do
    stored = HalC2.StreamState.get(HalC2.Streams.state(thread), "thread")[thread]
    HalC2.Projection.PullRequests.stored(stored)
  end

  defp link_command(n),
    do:
      Map.merge(ref(n), %{
        "type" => "thread.pull-request.link",
        "url" => url(n),
        "source" => "manual"
      })

  def sweep do
    settle()
    quietly(fn -> :ok = HalC2.PullRequests.Sync.sweep() end)
  end

  # `k` sweeps in a row, as `k` minutes pass on a live MC, each on the rows the one
  # before wrote.
  def sweeps(k) do
    quietly(fn ->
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

  # What each thread's link shows once the rows are up to date: its state, whether it is
  # marked refused, for merge request 4 its checks, `{checksState, failedChecks}`, and for
  # an open GitHub pull request its mergeability.
  defp links_shown do
    settle()

    for thread <- @threads,
        Process.get({__MODULE__, thread}),
        %{} = link <- links(thread),
        into: %{} do
      %{"number" => n} = link
      snapshot = link["snapshot"] || %{}
      checks = if n == @gitlab, do: {snapshot["checksState"], snapshot["failedChecks"]}
      merges = if n in @github and snapshot["state"] == "open", do: snapshot["mergeability"]
      {{thread, n}, {snapshot["state"], link["accessRefused"] != nil, checks, merges}}
    end
  end

  # A member comments on pull request `n`.
  def comment(n) do
    Process.put({__MODULE__, :said}, Map.update(said_now(), n, 1, &(&1 + 1)))
    host(host_now())
    {[], [], nil}
  end

  def request(n) do
    settle()

    quietly(fn ->
      HalC2.PullRequests.Sync.request(spelled(n))

      flush_sync()
    end)
  end

  # Two requests in a row, the host answering each one its own: the rows follow their
  # threads a moment later, so most often the second comes before they show the first.
  def request_twice(n, first, second) do
    settle()

    quietly(fn ->
      for {answer, mergeable} <- [first, second] do
        if n in @github, do: mergeable_says(n, mergeable)
        host_says(n, answer)
        HalC2.PullRequests.Sync.request(spelled(n))
        flush_sync()
      end
    end)
  end

  # GitHub pull request `n` gains a comment and says `first` of its mergeability, a sweep;
  # then another, and `second`, and a sweep by the rows as they were before it all, as
  # they still are a moment after the first.
  def sweep_behind(n, first, second) do
    settle()
    made = for thread <- @threads, Process.get({__MODULE__, thread}), do: thread
    rows = for thread <- made, do: {thread, HalC2.Shell.row(node(), thread)}

    asked(fn ->
      comment(n)
      mergeable_says(n, first)
      :ok = HalC2.PullRequests.Sync.sweep()
      settle()
      for {thread, row} <- rows, do: HalC2.Shell.put_row(thread, row)
      :sys.get_state(HalC2.Shell)
      flush_sync()

      comment(n)
      mergeable_says(n, second)
      :ok = HalC2.PullRequests.Sync.sweep()

      # A write to each brings its row up to date, also when the sweep wrote none.
      for thread <- made do
        title = "#{thread} #{System.unique_integer([:positive])}"

        {:ok, _} =
          HalC2.Streams.commit(thread, :thread, [
            {"thread", thread, %{"s" => %{"title" => title}}}
          ])
      end
    end)
  end

  # The busy thread's links, all removed and handed over again with `n` as the first and so
  # the oldest: the one its row leaves out.
  def busy(n) do
    ensure_thread(@busy)
    settle()

    asked(fn ->
      for link <- links(@busy),
          do:
            {:ok, _} =
              dispatch(@busy, Map.put(ref(link["number"]), "type", "thread.pull-request.unlink"))

      for number <- [n | @carried] do
        {:ok, %{"linked" => true}} =
          dispatch(
            @busy,
            Map.merge(link_command(number), %{
              "automatic" => true,
              "snapshot" => %{
                "state" => "closed",
                "title" => "PR",
                "headBranch" => "feature",
                "baseBranch" => "main",
                "isDraft" => false,
                "updatedAt" => "2026-01-01T00:00:00.000Z",
                "closedAt" => "2026-01-01T00:00:00.000Z",
                "mergedAt" => nil
              }
            })
          )
      end

      settle()
    end)
  end

  def request_left_out(n), do: request(n)

  def seen(n, seen) do
    settle()

    quietly(fn ->
      HalC2.PullRequests.Sync.seen([Map.put(spelled(n), "state", seen)])

      flush_sync()
    end)
  end

  # GitHub's reply to an action, asked for after every read and reply so far or before
  # them all.
  def follow(n, says, updated, read) do
    settle()
    last = Process.get({__MODULE__, :asked}, 0)
    now = max(System.system_time(:millisecond), last) + 1
    Process.put({__MODULE__, :asked}, now)
    ended = iso(now - 3_500_000)

    reply = %{
      "state" => Atom.to_string(says),
      "isDraft" => false,
      "updatedAt" => updated,
      "mergedAt" => if(says == :merged, do: ended),
      "closedAt" => if(says != :open, do: ended),
      "headSha" => nil,
      "autoMergeEnabled" => false
    }

    quietly(fn ->
      HalC2.PullRequests.Sync.follow(spelled(n), reply, if(read == :before, do: now, else: 0))
      flush_sync()
    end)
  end

  def told(n, seen) do
    settle()

    quietly(fn ->
      HalC2.PullRequests.Sync.told(Map.put(spelled(n), "state", seen))
      flush_sync()
    end)
  end

  # The time since the last read of every pull request passes 15 minutes, and since every
  # state told of one.
  def minutes_pass do
    settle()
    now = System.system_time(:millisecond)

    quietly(fn ->
      :sys.replace_state(HalC2.PullRequests.Sync, fn state ->
        %{
          state
          | last_synced: Map.new(state.last_synced, fn {key, _at} -> {key, now - @slow - 1} end),
            told: Map.new(state.told, fn {said, _at} -> {said, now - @slow - 1} end)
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

  def archive(thread) do
    settle()

    asked(fn ->
      {:ok, _} = dispatch(thread, %{"type" => "thread.archive"})
      settle()
    end)
  end

  def unarchive(thread) do
    asked(fn ->
      {:ok, _} = dispatch(thread, %{"type" => "thread.unarchive"})
      settle()
    end)
  end

  # `steps`, `{command, arguments}`, one after another: what each returned.
  def together(steps), do: for({name, args} <- steps, do: apply(__MODULE__, name, args))

  # The thread's stored links gain one that is not an object, as a damaged record
  # carries (hal-c2#2581); its row counts it as left out.
  def damage(thread) do
    ensure_thread(thread)
    settle()

    asked(fn ->
      {:ok, _} =
        HalC2.Streams.commit(thread, :thread, [
          {"thread", thread, %{"s" => %{"pullRequests" => links(thread) ++ [7]}}}
        ])

      settle()
    end)
  end

  # The thread's links are stored with their repository written another way, as an MC from
  # before `HalC2.RepositoryKey` did: each is the link it was, the same as another
  # thread's, so nothing is read for it. The busy thread's row only says that the link it
  # leaves out is stored another way, which has a client read again.
  def respell(thread) do
    ensure_thread(thread)
    settle()
    told = if thread == @busy, do: &asked/1, else: &quietly/1

    told.(fn ->
      links =
        for link <- links(thread) do
          if is_map(link), do: Map.put(link, "repository", respelled(link)), else: link
        end

      {:ok, _} =
        HalC2.Streams.commit(thread, :thread, [
          {"thread", thread, %{"s" => %{"pullRequests" => links}}}
        ])

      settle()
    end)
  end

  defp respelled(%{"number" => n}), do: spelled(n)["repository"]

  defp ref(n) when n in @github or n in @left_out or n in @carried,
    do: %{"host" => "github.com", "repository" => "acme/app", "number" => n}

  defp ref(@gitlab),
    do: %{"host" => "gitlab.com", "repository" => "acme/lab", "number" => @gitlab}

  defp ref(n), do: %{"host" => "bitbucket.org", "repository" => "acme/shop", "number" => n}

  # The same pull request, its repository written as a page or a remote may have it.
  defp spelled(n),
    do: Map.update!(ref(n), "repository", &String.replace(&1, "acme/", "Acm%65/"))

  defp url(n) when n in @github or n in @left_out or n in @carried,
    do: "https://github.com/acme/app/pull/#{n}"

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
    made = for thread <- [@busy | @threads], Process.get({__MODULE__, thread}), do: thread
    for thread <- made, do: HalC2.Streams.flush_shell(thread)
    :sys.get_state(HalC2.Shell)
    flush_sync()
    for thread <- made, do: HalC2.Streams.flush_shell(thread)

    :sys.get_state(HalC2.Shell)
    flush_sync()
  end

  defp flush_sync do
    for _ <- 1..3, do: :sys.get_state(HalC2.PullRequests.Sync)
    :ok
  end

  # The numbers the fake hosts were asked about while `fun` ran, in order, one per read,
  # the comments whose text GitHub was asked for, in order, and what the links show once
  # it is done (`links_shown/0`).
  defp asked(fun) do
    client_shows()
    before = File.stat!(log()).size
    served = length(HalC2.Test.FakeHttp.requests(http_log()))
    fun.()
    Process.put({__MODULE__, :told}, client_shows())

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
     |> Enum.sort(), links_shown()}
  end

  # As `asked/1`, of a `fun` that changes nothing a client is told of. The one exception is
  # a write to a thread with a damaged link (`damage/1`): it leaves that link out, so the
  # linked threads, refused until then, are there to read, and a client is told once.
  defp quietly(fun) do
    damaged = damaged()
    result = asked(fun)
    told = Process.get({__MODULE__, :told})
    healed = length(damaged -- damaged())

    if told > healed,
      do: raise("a client was told #{told} times to read again, #{healed} of them for a reason")

    result
  end

  defp damaged do
    for thread <- @threads,
        Process.get({__MODULE__, thread}),
        not HalC2.Projection.PullRequests.readable?(links(thread)),
        do: thread
  end

  # Reads the linked threads again if the client was told to, and checks that it shows what
  # there is now either way. Returns how often it was told.
  defp client_shows do
    settle()
    :sys.get_state(HalC2.PullRequests.Refreshes)
    told = told_to_read(0)
    now = Map.new(@numbers ++ @left_out, &{&1, linked_threads(&1)})
    shown = if told > 0, do: now, else: Process.get({__MODULE__, :client}) || now
    if shown != now, do: raise("a client shows #{inspect(shown)}, not #{inspect(now)}")
    Process.put({__MODULE__, :client}, now)
    told
  end

  defp told_to_read(told) do
    receive do
      {:hal_c2_pull_request_refreshes, _mc, _revision} -> told_to_read(told + 1)
    after
      0 -> told
    end
  end

  # A damaged thread's links refuse the whole answer.
  defp linked_threads(n) do
    case HalC2.PullRequests.linked_threads(Map.put(spelled(n), "projectId", "demo")) do
      {:ok, %{"threads" => threads}} -> Enum.sort_by(threads, & &1["id"])
      {:error, %{"detail" => refused}} -> refused
    end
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

  defp bitbucket(:missing),
    do: answer({404, %{"type" => "error", "error" => %{"message" => "Not found."}}})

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
      answers
      |> Map.take(@github)
      |> Map.reject(fn {_n, answer} -> answer == :missing end)
      |> Map.merge(Map.new(@left_out, &{&1, :old_closed}))
      |> Map.new(fn {n, answer} ->
        {"acme/app##{n}",
         %{
           "number" => n,
           "title" => "PR #{n}",
           "url" => "https://github.com/acme/app/pull/#{n}",
           "state" => state(answer),
           "isDraft" => false,
           "mergeable" => mergeable_now()[n] || "UNKNOWN",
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

  defp gitlab(:missing, _now),
    do: %{
      "cmd" => "glab",
      "args" => [@gitlab_path],
      "exit" => 1,
      "stderr" => "glab: 404 Not found (HTTP 404)\n"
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
