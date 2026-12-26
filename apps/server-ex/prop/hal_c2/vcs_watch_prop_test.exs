defmodule HalC2.VcsWatchPropTest do
  @moduledoc """
  A state machine over one watched checkout (`HalC2.Vcs.Watch`): branches checked out, the
  git index locked and unlocked by another git, and the watcher told that the checkout
  changed or that a turn ended. After each command the watcher is read back:

  - the status it shows names the branch the checkout was on at the last read: a refresh
    reads HEAD first, even while another git holds the index, and runs the rest of the
    read off the watcher (upstream #36072); a full read refused for the index lock leaves
    the rest of the last one standing;
  - a branch switch (`HalC2.Vcs.Watch.switched/1`) returns with the new branch already
    shown (upstream #28575);
  - the branch its pull request was looked up for follows the checkout, so a pull
    request found for one branch is never held for another;
  - nor are the upstream and counts read on one branch shown for another: a switched branch
    shows none, from the moment it shows, until a read of it lands;
  - the threads in the checkout are told to follow its branch once when the watcher starts
    and once each time the branch it shows changes, never for a branch it already shows
    and never for one a slow read would have put back (upstream #31599);
  - opening the branch list (`vcs.listRefs` with no search) reads the checkout like a
    refresh, so a branch switched in a terminal shows; searching it reads nothing;
  - the background fetch timer firing fetches off the watcher (`fetch_begin`, held at the
    network until `fetch_end`): meanwhile the watcher answers, and a refresh or a switch
    shows HEAD's branch at once; once fetched it reads the checkout like a refresh, HEAD's
    branch even while another git holds the index, and looks up the pull request of the
    checkout's branch as the watcher's newest read (the checkout's remote is no host, so it
    finds none and holds none); the full reads asked for meanwhile land after it;
  - reads begun at any point (`HalC2.Vcs.Watch.stamp/0`) and answered in any order, as
    `vcs.refreshStatus` publishing what it read or a turn's lookup finding a pull request:
    the local status and counts held are always those of the latest read begun, the
    watcher's own included, so a slow read landing late never puts back a branch switched
    away from (hal-c2#2854); the pull request held is always that of the latest read of it
    begun, so a slow read never hides a newer one's answer, and an answer for a branch
    left is never held;
  - after every command the pull request held was read on the branch the watcher holds it
    for, so a refresh on that branch keeps it: the newest read showing a new branch moves
    the watcher to it, with its pull request (hal-c2#2861);
  - a turn's end reads the checkout like a refresh, and looks the pull request up afresh
    only when the checkout is on the ended thread's own branch and that is not the default
    branch; a thread on another branch, or with a newer turn already running (its own
    branch then counts as no one's), leaves the pull request held as a refresh does
    (legacy RunFinalizationService observerLive);
  - a refresh while git stops answering (a stuck credential helper, an fsmonitor): the
    watcher still answers a client that opens the checkout meanwhile, with what it held,
    and once the read has run past its time limit it holds and shows what it did before,
    pull request and counts included (hal-c2#3312); the next read shows the checkout.
  - a merge begun or concluded in the checkout (`MERGE_HEAD`) shows as `mergeInProgress`
    once a full read lands, so a clean tree mid-merge can still be committed (hal-c2#3548):
    a read refused for the index lock, or waiting behind a held fetch, leaves the one
    shown standing, and a published read shows the merge as it was when it began.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @branches ~w(main feature/a feature/b)

  property "the watched status follows the checkout and survives a locked index",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("vcs-watch")
            work = Path.join(home, "work")
            origin = Path.join(home, "origin.git")
            File.mkdir_p!(work)
            git(home, ["init", "-q", "--bare", "-b", "main", origin])
            git(work, ~w(init -q -b main))

            git(
              work,
              ~w(-c user.email=p@example.com -c user.name=P commit -q --allow-empty -m one)
            )

            # Every branch tracks its own on the remote, so each has one to fetch.
            git(work, ["remote", "add", "origin", origin])
            for branch <- tl(@branches), do: git(work, ["branch", branch])
            git(work, ~w(push -q -u origin) ++ @branches)
            git(work, ~w(remote set-head origin main))

            # The fetch is held at the network until `fetch_end/0` lets it go.
            HalC2.Prop.put_env(:vcs_status_fetch_wait, :infinity)
            test = self()

            held = fn _cwd, _remote ->
              send(test, {:fetching, self()})
              receive(do: (:go -> :ok))
            end

            HalC2.Prop.start_services([
              {Registry, keys: :unique, name: HalC2.Vcs.Registry},
              {DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one},
              {HalC2.Vcs.Fetches, run: held}
            ])

            # Git that never answers, put in place for one `hung_refresh/0`.
            hanging = Path.join(home, "git-hangs")
            File.write!(hanging, "#!/bin/sh\nexec sleep 120\n")
            File.chmod!(hanging, 0o755)
            Process.put(:hanging_git, hanging)

            Process.put(:cwd, work)
            Process.delete(:fetch)
            follows = {__MODULE__, make_ref()}
            event = [:hal_c2, :vcs, :branch_followed]
            :telemetry.attach(follows, event, &__MODULE__.followed/4, self())
            HalC2.Vcs.Watch.subscribe(work, self(), nil)
            :sys.get_state(watcher())
            started = follows()
            {history, state, result} = run_commands(__MODULE__, cmds)
            :telemetry.detach(follows)
            HalC2.Prop.stop_services()
            result = if(started == ["main"], do: result, else: {:started_following, started})

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # branch: the checkout's; shown: the branch the watcher's status names; locked: whether
  # another git holds the index. Reads begun: next, the next one; reads, each begun one's
  # `{branch the watcher held its pull request for, branch the checkout was on}`. Ranks
  # order reads by when they began (read i at 2i + 1, the watcher's own reads between, at
  # 2 * next): read_rank, the read whose local status is held; counts_rank, the read
  # whose counts are held (read i's are 1000 + i, the watcher's own below 1000), behind
  # read_rank while a refresh's full read waits on a held fetch, and nil when that refresh
  # showed another branch, whose counts nothing has read; rank, the read whose pull
  # request is held; pr, that read (nil for none: the checkout's remote is no host to find
  # one); pr_branch, the branch the watcher holds its pull request for: the one it last
  # read itself, or the newest published read's; fetching, whether a fetch is held.
  def initial_state,
    do: %{
      branch: "main",
      shown: "main",
      locked: false,
      next: 0,
      reads: %{},
      read_rank: 0,
      counts_rank: 0,
      rank: 0,
      pr: nil,
      pr_branch: "main",
      fetching: false,
      merging: false,
      merge_shown: false,
      read_merges: %{}
    }

  # A checkout ends a merge (git drops `MERGE_HEAD`), so none runs during one.
  def command(s) do
    frequency(
      [
        {3, {:call, __MODULE__, :refresh, []}},
        {2, {:call, __MODULE__, :turn_ended, [oneof([nil | @branches])]}},
        {2, {:call, __MODULE__, :open_branch_list, []}},
        {1, {:call, __MODULE__, :search_branch_list, [oneof(["feat", "main"])]}},
        {1, {:call, __MODULE__, :hung_refresh, []}},
        if(s.fetching,
          do: {3, {:call, __MODULE__, :fetch_end, []}},
          else: {1, {:call, __MODULE__, :fetch_begin, []}}
        ),
        {1, {:call, __MODULE__, :lock, []}},
        {1, {:call, __MODULE__, :unlock, []}},
        {1, {:call, __MODULE__, if(s.merging, do: :merge_end, else: :merge_begin), []}},
        {if(s.branch == s.pr_branch, do: 2, else: 6), {:call, __MODULE__, :begin_read, [s.next]}}
      ] ++
        if(s.locked or s.merging,
          do: [],
          else: [
            {3, {:call, __MODULE__, :checkout, [oneof(@branches)]}},
            {2, {:call, __MODULE__, :switched, [oneof(@branches)]}}
          ]
        ) ++
        answers(s)
    )
  end

  # A checkout the watcher has not read yet leans toward a read beginning there, and that
  # read, when it is the newest, toward being published: the sequence that moves the
  # watcher to a new branch with its pull request (hal-c2#2861), which a uniform draw
  # rarely builds within the default 100 cases (hal-c2#2863).
  defp answers(%{reads: reads}) when reads == %{}, do: []

  defp answers(s) do
    newest = s.next - 1
    {_, branch} = s.reads[newest]
    moves = if(branch != s.pr_branch and 2 * newest + 1 > s.read_rank, do: 6, else: 1)

    [
      {3, {:call, __MODULE__, :answer, [oneof(Map.keys(s.reads)), oneof([:publish, :found])]}},
      {moves, {:call, __MODULE__, :answer, [newest, :publish]}}
    ]
  end

  def precondition(s, {:call, _, :checkout, _}), do: not (s.locked or s.merging)
  def precondition(s, {:call, _, :switched, _}), do: not (s.locked or s.merging)
  def precondition(s, {:call, _, :merge_begin, _}), do: not s.merging
  def precondition(s, {:call, _, :merge_end, _}), do: s.merging
  def precondition(s, {:call, _, :lock, _}), do: not s.locked
  def precondition(s, {:call, _, :unlock, _}), do: s.locked
  def precondition(s, {:call, _, :begin_read, [i]}), do: i == s.next
  def precondition(s, {:call, _, :answer, [i, _]}), do: Map.has_key?(s.reads, i)
  def precondition(s, {:call, _, :fetch_begin, _}), do: not s.fetching
  def precondition(s, {:call, _, :fetch_end, _}), do: s.fetching
  def precondition(_s, _call), do: true

  def next_state(s, _res, {:call, _, :checkout, [branch]}), do: %{s | branch: branch}

  # A switch is a checkout the watcher is told of as a refresh.
  def next_state(s, res, {:call, mod, :switched, [branch]}),
    do: next_state(%{s | branch: branch}, res, {:call, mod, :refresh, []})

  def next_state(s, _res, {:call, _, :merge_begin, _}), do: %{s | merging: true}
  def next_state(s, _res, {:call, _, :merge_end, _}), do: %{s | merging: false}
  def next_state(s, _res, {:call, _, :lock, _}), do: %{s | locked: true}
  def next_state(s, _res, {:call, _, :unlock, _}), do: %{s | locked: false}
  def next_state(s, _res, {:call, _, :search_branch_list, _}), do: s

  # A read past its time limit changes nothing. While a fetch is held, the full read asked
  # for waits behind it and lands with it, git answering again by then.
  def next_state(s, _res, {:call, _, :hung_refresh, _}), do: s

  def next_state(s, _res, {:call, _, :fetch_begin, _}), do: %{s | fetching: true}

  # Once fetched, the watcher reads HEAD, the rest of the checkout and the pull request
  # itself, as its newest read; the full reads asked for meanwhile land after it.
  def next_state(s, _res, {:call, _, :fetch_end, _}) do
    newest = 2 * s.next

    %{
      s
      | shown: s.branch,
        pr_branch: s.branch,
        read_rank: newest,
        counts_rank: newest,
        rank: newest,
        pr: nil,
        fetching: false,
        merge_shown: if(s.locked, do: s.merge_shown, else: s.merging)
    }
  end

  def next_state(s, _res, {:call, _, :begin_read, [i]}),
    do: %{
      s
      | next: i + 1,
        reads: Map.put(s.reads, i, {s.pr_branch, s.branch}),
        read_merges: Map.put(s.read_merges, i, s.merging)
    }

  # A published read newer than the status held replaces it and moves the watcher to its
  # branch, and its pull request lands when newer than the one held; one held from a newer
  # read stays only on the branch it is held for. An older one's pull request lands only
  # when newer than the one held and read on the branch it is held for; a lookup's, only
  # for the branch it was begun for.
  def next_state(s, _res, {:call, _, :answer, [i, kind]}) do
    {pr_branch, branch} = s.reads[i]
    at = 2 * i + 1

    cond do
      kind == :publish and at > s.read_rank ->
        pr =
          cond do
            at > s.rank -> i
            branch == s.pr_branch -> s.pr
            true -> nil
          end

        %{
          s
          | shown: branch,
            read_rank: at,
            counts_rank: at,
            pr_branch: branch,
            rank: max(at, s.rank),
            pr: pr,
            merge_shown: s.read_merges[i]
        }

      at > s.rank and
          ((kind == :publish and branch == s.pr_branch) or
             (kind == :found and pr_branch == s.pr_branch)) ->
        %{s | rank: at, pr: i}

      true ->
        s
    end
  end

  # A refresh shows HEAD's branch, locked index or not. It keeps what is held while the
  # branch stays, and a switched branch holds nothing read before it; a turn's end on its
  # thread's own branch, not the default one ("main", the remote's), then looks it up
  # afresh, newest of all. While a fetch is held the full read waits behind it: the counts
  # held stay with their branch, and another branch has none yet.
  def next_state(s, _res, {:call, _, read, args})
      when read in [:refresh, :turn_ended, :open_branch_list] do
    counts_rank =
      cond do
        not s.fetching -> 2 * s.next
        s.branch == s.shown -> s.counts_rank
        true -> nil
      end

    s = %{s | shown: s.branch, read_rank: 2 * s.next, counts_rank: counts_rank}
    s = if(s.fetching or s.locked, do: s, else: %{s | merge_shown: s.merging})

    s =
      if s.branch == s.pr_branch,
        do: s,
        else: %{s | pr_branch: s.branch, rank: 2 * s.next, pr: nil}

    if read == :turn_ended and args == [s.branch] and s.branch != "main",
      do: %{s | rank: 2 * s.next, pr: nil},
      else: s
  end

  # The branch shown changing, and only that, tells the checkout's threads to follow it.
  def postcondition(s, call, result) do
    after_call = next_state(s, nil, call)
    shown = after_call.shown

    follows() == if(shown == s.shown, do: [], else: [shown]) and holds?(s, call, result) and
      merge_held() == after_call.merge_shown
  end

  # Whether the status the watcher holds says a merge is in progress.
  defp merge_held,
    do: Map.get(:sys.get_state(watcher()).local, "mergeInProgress", false)

  # As the switch returns, its full read may have landed or not: the counts shown are that
  # read's, or those held on the same branch, or none on another.
  defp holds?(s, {:call, _, :switched, [branch]} = call, {{early, counts}, result}) do
    held = %{s | shown: branch, counts_rank: if(branch == s.shown, do: s.counts_rank)}

    early == branch and (counts?(held, counts) or counts?(%{held | counts_rank: 0}, counts)) and
      holds?(%{s | branch: branch}, put_elem(call, 2, :refresh), result)
  end

  defp holds?(s, {:call, _, read, _} = call, {shown, pr_branch, pr, counts} = result)
       when read in [:refresh, :turn_ended, :open_branch_list, :fetch_end] do
    shown == s.branch and pr_branch == s.branch and
      number(pr) == next_state(s, nil, call).pr and counts?(next_state(s, nil, call), counts) and
      pr_belongs?(result)
  end

  # The client that opened the checkout meanwhile was shown what the watcher held.
  defp holds?(s, {:call, _, :hung_refresh, _} = call, {answered, kept?, result}),
    do:
      answered == s.shown and kept? and
        holds?(s, put_elem(call, 2, :search_branch_list), result)

  # The watcher answers while its fetch is held, and shows what it did.
  defp holds?(s, {:call, _, read, _}, {shown, _, pr, counts} = result)
       when read in [:search_branch_list, :fetch_begin],
       do: shown == s.shown and number(pr) == s.pr and counts?(s, counts) and pr_belongs?(result)

  defp holds?(s, {:call, _, :answer, _} = call, {shown, pr_branch, pr, counts} = result) do
    s = next_state(s, nil, call)

    shown == s.shown and pr_branch == s.pr_branch and number(pr) == s.pr and counts?(s, counts) and
      pr_belongs?(result)
  end

  defp holds?(_s, _call, _result), do: true

  # The watcher's follows, reported as it makes them: each command waits on the watcher, so
  # a follow it made is already in the mailbox.
  def followed(_event, _measurements, %{branch: branch}, test),
    do: send(test, {:followed, branch})

  defp follows do
    receive do
      {:followed, branch} -> [branch | follows()]
    after
      0 -> []
    end
  end

  # The pull request held was read on the branch the watcher holds it for.
  defp pr_belongs?({_shown, pr_branch, pr, _counts}),
    do: pr == nil or match?({_number, ^pr_branch}, pr)

  defp number({number, _branch}), do: number
  defp number(nil), do: nil

  # The counts held are the read's whose counts are held, with the upstream that read
  # counted against: the watcher's own reads name the one the branch shown tracks.
  defp counts?(%{counts_rank: nil}, counts), do: counts == {0, nil}

  defp counts?(s, counts) when rem(s.counts_rank, 2) == 1 do
    ahead = 1000 + div(s.counts_rank, 2)
    counts == {ahead, "upstream-#{ahead}"}
  end

  defp counts?(s, {ahead, upstream}), do: ahead < 1000 and upstream == "origin/#{s.shown}"

  def checkout(branch), do: git(Process.get(:cwd), ["checkout", "-q", "-B", branch])
  def lock, do: File.write!(Path.join(Process.get(:cwd), ".git/index.lock"), "")

  # A merge stopped before its commit, as `git merge --no-commit` leaves one: MERGE_HEAD
  # names the commit merged in. Concluding or aborting it removes MERGE_HEAD.
  def merge_begin do
    cwd = Process.get(:cwd)
    {head, 0} = System.cmd("git", ~w(rev-parse HEAD), cd: cwd)
    File.write!(Path.join(cwd, ".git/MERGE_HEAD"), head)
  end

  def merge_end, do: File.rm!(Path.join(Process.get(:cwd), ".git/MERGE_HEAD"))
  def unlock, do: File.rm!(Path.join(Process.get(:cwd), ".git/index.lock"))
  def refresh, do: read(&HalC2.Vcs.Watch.refresh/1)

  # A branch switched as `vcs.switchRef` does: what the watcher shows when `switched/1`
  # returns, before its full read lands, and once it has.
  def switched(branch) do
    checkout(branch)
    :ok = HalC2.Vcs.Watch.switched(Process.get(:cwd))
    early = :sys.get_state(watcher())
    {{early.local["refName"], counts(early)}, read(fn _cwd -> :ok end)}
  end

  # The turn of a thread on `thread_branch` ends (nil: on no branch, or a newer turn of it
  # already running).
  def turn_ended(thread_branch),
    do: read(&HalC2.Vcs.Watch.turn_ended(&1, fn branch -> branch == thread_branch end))

  def open_branch_list, do: read(&list_refs(%{"cwd" => &1}))
  def search_branch_list(query), do: read(&list_refs(%{"cwd" => &1, "query" => query}))

  # The checkout changes as git stops answering, and the watcher is told; a client opens
  # the checkout while its read waits on git. The branch that client was shown, whether it
  # and the watcher, once the read has run past its limit (or waits behind a held fetch),
  # hold the local status from before, and what the watcher shows.
  def hung_refresh do
    cwd = Process.get(:cwd)
    before = :sys.get_state(watcher()).local
    File.write!(Path.join(cwd, "hung.txt"), "#{System.unique_integer()}\n")
    HalC2.Prop.put_env(:vcs_status_limits, timeout: 200)
    HalC2.Prop.put_env(:git_command, Process.get(:hanging_git))
    :ok = HalC2.Vcs.Watch.refresh(cwd)
    answered = Task.await(Task.async(fn -> HalC2.Vcs.Watch.subscribe(cwd, self()) end))

    state =
      if Process.get(:fetch),
        do: :sys.get_state(watcher()),
        else: HalC2.Test.VcsWatch.settle(watcher())

    Application.delete_env(:hal_c2, :git_command)
    Application.delete_env(:hal_c2, :vcs_status_limits)
    kept? = answered["local"] == before and state.local == before
    {answered["local"]["refName"], kept?, shown(state)}
  end

  # The fetch timer fires, and the fetch it starts is held at the network; what the
  # watcher shows meanwhile.
  def fetch_begin do
    send(watcher(), :fetch)

    receive do
      {:fetching, fetch} -> Process.put(:fetch, fetch)
    after
      30_000 -> raise "the fetch timer started no fetch"
    end

    shown(:sys.get_state(watcher()))
  end

  # The held fetch lets go; what the watcher shows once it, and the reads asked for
  # meanwhile, have landed.
  def fetch_end do
    send(Process.delete(:fetch), :go)
    shown(HalC2.Test.VcsWatch.settle(watcher()))
  end

  # A read begins: its stamp, the branch the watcher holds a pull request for, and the
  # checkout's local status read after the stamp, as `vcs.refreshStatus` reads it.
  def begin_read(i) do
    read_at = HalC2.Vcs.Watch.stamp()
    pr_branch = :sys.get_state(watcher()).pr_branch
    Process.put({:read, i}, {read_at, pr_branch, HalC2.Vcs.local_status(Process.get(:cwd))})
  end

  # Read `i` answers with counts 1000 + i and pull request `i`, headed by the branch it
  # was read on: as `vcs.refreshStatus` publishes what it read on the checkout's branch,
  # or as a turn's lookup finds for the branch it was begun for (its counts, 2000 + i, are
  # never held); what the watcher shows after. Each names the upstream its counts are
  # against after the count, so `counts?/2` sees one kept with another's.
  def answer(i, kind) do
    {read_at, pr_branch, local} = Process.get({:read, i})
    pid = watcher()
    remote = %{"hasUpstream" => false, "behindCount" => 0}
    pr = &%{"number" => i, "headBranch" => &1}

    case kind do
      :publish ->
        remote = Map.merge(counted(remote, 1000 + i), %{"pr" => pr.(local["refName"])})
        HalC2.Vcs.Watch.publish(Process.get(:cwd), local, remote, read_at)

      :found ->
        remote = Map.merge(counted(remote, 2000 + i), %{"pr" => pr.(pr_branch)})
        GenServer.cast(pid, {:pr_found, pr_branch, remote, read_at})
    end

    shown(:sys.get_state(pid))
  end

  # What the watcher shows once it has handled the news: a call behind the cast sees it,
  # its full read has landed (or waits behind a held fetch), and a turn's lookup has
  # answered.
  defp read(tell) do
    tell.(Process.get(:cwd))
    pid = watcher()

    state =
      if Process.get(:fetch),
        do: :sys.get_state(pid),
        else: HalC2.Test.VcsWatch.settle(pid)

    case state do
      %{lookup: {_ref, _again?, lookup}} ->
        down = Process.monitor(lookup)

        receive do
          {:DOWN, ^down, :process, _, _} -> :ok
        after
          30_000 -> raise "the turn's pull request lookup never ended"
        end

      _ ->
        :ok
    end

    shown(:sys.get_state(pid))
  end

  defp counted(remote, ahead),
    do: Map.merge(remote, %{"aheadCount" => ahead, "upstreamRef" => "upstream-#{ahead}"})

  defp shown(state), do: {state.local["refName"], state.pr_branch, pr(state), counts(state)}

  # The commits ahead that are shown, and the upstream they are counted against.
  defp counts(%{remote: remote}), do: {remote["aheadCount"], remote["upstreamRef"]}

  defp pr(state) do
    case get_in(state, [:remote, "pr"]) do
      %{"number" => number, "headBranch" => branch} -> {number, branch}
      nil -> nil
    end
  end

  defp watcher do
    [{pid, _}] = Registry.lookup(HalC2.Vcs.Registry, Process.get(:cwd))
    pid
  end

  defp list_refs(input), do: {:ok, _} = HalC2.Rpc.handle("vcs.listRefs", input)

  defp git(cwd, args), do: {_, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)
end
