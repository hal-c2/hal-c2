defmodule HalC2.VcsWatchPropTest do
  @moduledoc """
  A state machine over one watched checkout (`HalC2.Vcs.Watch`): branches checked out, the
  git index locked and unlocked by another git, and the watcher told that the checkout
  changed or that a turn ended. After each command the watcher is read back:

  - the status it shows names the branch the checkout was on at the last read git
    could give, and a read refused for the index lock leaves the last one standing;
  - the branch its pull request was looked up for follows the checkout, so a pull
    request found for one branch is never held for another;
  - opening the branch list (`vcs.listRefs` with no search) reads the checkout like a
    refresh, so a branch switched in a terminal shows; searching it reads nothing;
  - the background fetch timer firing leaves the branch shown as it was, and looks up
    the pull request of the checkout's branch as the watcher's newest read (the checkout
    has no host, so it finds none and holds none);
  - reads of the pull request begun at any point (`HalC2.Vcs.Watch.stamp/0`) and answered
    in any order, as `vcs.refreshStatus` publishing or a turn's lookup finding: the one
    held is always that of the latest read begun, so a slow read landing late never
    hides a newer one's answer, and a lookup's answer for a branch left is never held.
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
        home = HalC2.Prop.scratch_home("vcs-watch")
        work = Path.join(home, "work")
        File.mkdir_p!(work)
        git(work, ~w(init -q -b main))
        git(work, ~w(-c user.email=p@example.com -c user.name=P commit -q --allow-empty -m one))

        HalC2.Prop.start_services([
          {Registry, keys: :unique, name: HalC2.Vcs.Registry},
          {DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one}
        ])

        Process.put(:cwd, work)
        HalC2.Vcs.Watch.subscribe(work, self(), nil)
        {history, state, result} = run_commands(__MODULE__, cmds)
        HalC2.Prop.stop_services()

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
      end
    end
  end

  # branch: the checkout's; shown: the branch the watcher's status names; locked: whether
  # another git holds the index. Reads of the pull request: next, the next one begun;
  # reads, each begun one's branch as the watcher held it; rank, where the read whose
  # answer the watcher holds began (read i at 2i + 1, the watcher's own reads between,
  # at 2 * next); pr, the read whose pull request is held (nil for none: the checkout has
  # no host to find one); pr_branch, the branch the watcher last read.
  def initial_state,
    do: %{
      branch: "main",
      shown: "main",
      locked: false,
      next: 0,
      reads: %{},
      rank: 0,
      pr: nil,
      pr_branch: "main"
    }

  def command(s) do
    frequency(
      [
        {3, {:call, __MODULE__, :refresh, []}},
        {2, {:call, __MODULE__, :turn_ended, []}},
        {2, {:call, __MODULE__, :open_branch_list, []}},
        {1, {:call, __MODULE__, :search_branch_list, [oneof(["feat", "main"])]}},
        {1, {:call, __MODULE__, :fetch_tick, []}},
        {1, {:call, __MODULE__, :lock, []}},
        {1, {:call, __MODULE__, :unlock, []}},
        {2, {:call, __MODULE__, :begin_read, [s.next]}}
      ] ++
        if(s.locked, do: [], else: [{3, {:call, __MODULE__, :checkout, [oneof(@branches)]}}]) ++
        if(s.reads == %{},
          do: [],
          else: [
            {3,
             {:call, __MODULE__, :answer, [oneof(Map.keys(s.reads)), oneof([:publish, :found])]}}
          ]
        )
    )
  end

  def precondition(s, {:call, _, :checkout, _}), do: not s.locked
  def precondition(s, {:call, _, :lock, _}), do: not s.locked
  def precondition(s, {:call, _, :unlock, _}), do: s.locked
  def precondition(s, {:call, _, :begin_read, [i]}), do: i == s.next
  def precondition(s, {:call, _, :answer, [i, _]}), do: Map.has_key?(s.reads, i)
  def precondition(_s, _call), do: true

  def next_state(s, _res, {:call, _, :checkout, [branch]}), do: %{s | branch: branch}
  def next_state(s, _res, {:call, _, :lock, _}), do: %{s | locked: true}
  def next_state(s, _res, {:call, _, :unlock, _}), do: %{s | locked: false}
  def next_state(s, _res, {:call, _, :search_branch_list, _}), do: s

  # The fetch reads the pull request itself, as the watcher's newest read.
  def next_state(s, _res, {:call, _, :fetch_tick, _}),
    do: %{s | pr_branch: s.branch, rank: 2 * s.next, pr: nil}

  def next_state(s, _res, {:call, _, :begin_read, [i]}),
    do: %{s | next: i + 1, reads: Map.put(s.reads, i, s.pr_branch)}

  # An answer lands when its read began after the one held; a lookup's only for the
  # branch it was begun for.
  def next_state(s, _res, {:call, _, :answer, [i, kind]}) do
    if 2 * i + 1 > s.rank and (kind == :publish or s.reads[i] == s.pr_branch),
      do: %{s | rank: 2 * i + 1, pr: i},
      else: s
  end

  # A refresh keeps what is held while the branch stays, and a switched branch holds
  # nothing read before it; a turn's end then looks it up afresh, newest of all.
  def next_state(s, _res, {:call, _, read, _})
      when read in [:refresh, :turn_ended, :open_branch_list] do
    s = if(s.locked, do: s, else: %{s | shown: s.branch})

    s =
      if s.branch == s.pr_branch,
        do: s,
        else: %{s | pr_branch: s.branch, rank: 2 * s.next, pr: nil}

    if read == :turn_ended, do: %{s | rank: 2 * s.next, pr: nil}, else: s
  end

  def postcondition(s, {:call, _, read, _} = call, {shown, pr_branch, pr})
      when read in [:refresh, :turn_ended, :open_branch_list] do
    shown == if(s.locked, do: s.shown, else: s.branch) and pr_branch == s.branch and
      pr == next_state(s, nil, call).pr
  end

  def postcondition(s, {:call, _, :fetch_tick, _}, {shown, pr_branch, pr}),
    do: shown == s.shown and pr_branch == s.branch and pr == nil

  def postcondition(s, {:call, _, :search_branch_list, _}, {shown, _pr_branch, pr}),
    do: shown == s.shown and pr == s.pr

  def postcondition(s, {:call, _, :answer, _} = call, pr), do: pr == next_state(s, nil, call).pr

  def postcondition(_s, _call, _result), do: true

  def checkout(branch), do: git(Process.get(:cwd), ["checkout", "-q", "-B", branch])
  def lock, do: File.write!(Path.join(Process.get(:cwd), ".git/index.lock"), "")
  def unlock, do: File.rm!(Path.join(Process.get(:cwd), ".git/index.lock"))
  def refresh, do: read(&HalC2.Vcs.Watch.refresh/1)
  def turn_ended, do: read(&HalC2.Vcs.Watch.turn_ended/1)
  def open_branch_list, do: read(&list_refs(%{"cwd" => &1}))
  def search_branch_list(query), do: read(&list_refs(%{"cwd" => &1, "query" => query}))

  # The fetch timer fires; the watcher has handled it once it answers.
  def fetch_tick do
    pid = watcher()
    send(pid, :fetch)
    shown(:sys.get_state(pid))
  end

  # A read of the pull request begins: its stamp, and the branch it is for.
  def begin_read(i) do
    Process.put({:read, i}, {HalC2.Vcs.Watch.stamp(), :sys.get_state(watcher()).pr_branch})
  end

  # Read `i` answers that it found pull request `i`: as `vcs.refreshStatus` publishes
  # what it read, or as a turn's lookup does; the pull request held after.
  def answer(i, kind) do
    {read_at, branch} = Process.get({:read, i})
    pid = watcher()
    state = :sys.get_state(pid)
    remote = Map.put(state.remote || %{}, "pr", %{"number" => i})

    case kind do
      :publish -> HalC2.Vcs.Watch.publish(Process.get(:cwd), state.local, remote, read_at)
      :found -> GenServer.cast(pid, {:pr_found, branch, remote, read_at})
    end

    pr(:sys.get_state(pid))
  end

  # What the watcher shows once it has handled the news: a call behind the cast sees it,
  # and a turn's lookup has answered.
  defp read(tell) do
    tell.(Process.get(:cwd))
    pid = watcher()

    case :sys.get_state(pid) do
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

  defp shown(state), do: {state.local["refName"], state.pr_branch, pr(state)}
  defp pr(state), do: get_in(state, [:remote, "pr", "number"])

  defp watcher do
    [{pid, _}] = Registry.lookup(HalC2.Vcs.Registry, Process.get(:cwd))
    pid
  end

  defp list_refs(input), do: {:ok, _} = HalC2.Rpc.handle("vcs.listRefs", input)

  defp git(cwd, args), do: {_, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)
end
