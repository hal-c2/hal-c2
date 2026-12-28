defmodule HalC2.StorageCleanupLivePropTest do
  @moduledoc """
  `HalC2.StorageCleanup` deciding on a live thread's worktree, against a plain model
  of the rules. Each case is one worktree in a clone of a repository, with a thread
  of some idle age and settled time, something open in it or not (a terminal, a
  provider session, a running turn), files of every kind the "Keep worktrees with
  local changes" choice may count, an unpublished commit or not, and a rule set
  (idle days, settled days, merged, unchanged; the choice, one of them unknown). An idle
  thread may have stopped on a usage limit, set to resume or snoozed until a reset that
  has not come, snoozed past a reset that has, or set to resume after a reset that came
  since it stopped, which is resumed only within a day of it; or be armed to do neither,
  with the user's own snooze (which waits for the reset like the recovery's) or awake.
  The host may answer the branch's pull request merged at its head: in the remote's own
  repository, or in another with the same branches and commits.

  A worktree is removed only when a rule applies, nothing is open or running, the
  choice counts nothing in it, no usage limit's reset waits to resume it, and its
  thread did not settle in the last minute; the unchanged rule waits for the thread to
  settle; the merged rule believes the remote's own repository only;
  with no rule on nothing happens; every kept worktree carries a reason. The thread's
  branch survives a removal, except one its own repository merged while the rule for
  merged branches is on, and then the thread gets the worktree back at the same commit.
  What the preview foretold right before is what the sweep then did, for the same reason,
  and foretelling it changed nothing.
  """

  use ExUnit.Case, async: false
  use PropCheck

  @moduletag timeout: :infinity

  @day 86_400
  @kinds [:tracked_edit, :untracked, :ignored, :dependency]
  @choices ["any-local-files", "uncommitted-changes", "tracked-changes", "uncommited"]
  @files %{
    tracked_edit: {"a.txt", "edit\n"},
    untracked: {"notes.txt", "mine\n"},
    ignored: {".env", "SECRET=1\n"},
    dependency: {"node_modules/pkg/index.js", "dep\n"}
  }

  property "a live thread's worktree goes only by a rule, with nothing to lose and nothing open",
    numtests: HalC2.Prop.numtests(40) do
    forall s <- scenario() do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            result =
              try do
                run(s)
              rescue
                error -> {:crashed, Exception.format(:error, error, __STACKTRACE__)}
              catch
                kind, reason -> {:crashed, Exception.format(kind, reason, __STACKTRACE__)}
              after
                end_case()
              end

            (is_map(result) and agrees?(s, result))
            |> when_fail(
              IO.puts(
                :stderr,
                "scenario: #{inspect(s, pretty: true)}\nresult: #{inspect(result)}"
              )
            )
          end,
          fn -> %{s: s} end
        )
      end
    end
  end

  # A limited thread mostly has nothing else that keeps its worktree, so what the limit
  # says decides. So does the host's answer where there is one: mostly nothing else keeps
  # the worktree or lets it go.
  defp scenario do
    let {activity, settled, status, open, kinds, commit, rules, choice, limit, only_limit?,
         answer, only_answer?, branches} <-
          {oneof([5, 2 * @day, 10 * @day]), oneof([nil, 10, 3 * @day]),
           frequency([{4, "idle"}, {1, "running"}]),
           frequency([{4, nil}, {1, :terminal}, {1, :session}]), subset(@kinds), boolean(),
           {oneof([nil, 1, 5]), oneof([nil, 1, 5]), boolean(), boolean()}, oneof(@choices),
           frequency([
             {3, nil},
             {1, :auto},
             {1, :snoozed},
             {1, :over},
             {1, :auto_over},
             {3, :by_hand},
             {1, :by_hand_over},
             {1, :awake}
           ]), frequency([{3, true}, {1, false}]), frequency([{2, nil}, {1, :own}, {1, :other}]),
           frequency([{3, true}, {1, false}]), boolean()} do
      only_answer? = answer != nil and only_answer?
      limit = if only_answer?, do: nil, else: limit
      only_limit? = only_answer? or (limit != nil and only_limit?)

      %{
        activity: activity,
        settled: settled,
        status: if(only_limit?, do: "idle", else: status),
        open: if(only_limit?, do: nil, else: open),
        kinds: if(only_limit?, do: [], else: kinds),
        commit: commit,
        rules: if(only_answer?, do: {nil, nil, true, false}, else: rules),
        choice: choice,
        limit: limit,
        answer: answer,
        branches: branches
      }
    end
  end

  defp subset(items), do: let(keep <- vector(length(items), boolean()), do: pick(items, keep))
  defp pick(items, keep), do: for({item, true} <- Enum.zip(items, keep), do: item)

  # --- model ------------------------------------------------------------------

  defp enabled?(%{rules: {idle, settled, merged, unchanged}}),
    do: idle != nil or settled != nil or merged or unchanged

  defp counted(choice) do
    case choice do
      "tracked-changes" -> [:tracked_edit]
      "uncommitted-changes" -> [:tracked_edit, :untracked]
      _ -> [:tracked_edit, :untracked, :ignored]
    end
  end

  # :untouched, :kept or :removed
  defp expected(s) do
    {idle, settled, merged, unchanged} = s.rules
    last = if s.settled, do: min(s.settled, s.activity)

    cond do
      not enabled?(s) -> :untouched
      s.status != "idle" or s.open != nil -> :kept
      s.limit in [:auto, :snoozed, :by_hand] -> :kept
      s.limit == :auto_over and auto_over_reset(s) < @day -> :kept
      Enum.any?(s.kinds, &(&1 in counted(s.choice))) -> :kept
      last != nil and last < 60 -> :kept
      idle != nil and s.activity > idle * @day -> :removed
      settled != nil and last != nil and last >= settled * @day -> :removed
      # Upstream #35941: the unchanged rule waits for the thread to settle.
      unchanged and not s.commit and last != nil -> :removed
      merged and s.answer == :own -> :removed
      true -> :kept
    end
  end

  defp agrees?(s, %{exists: exists, entry: entry, head: head} = result) do
    foretold? = result.untouched and foretold?(result.foretold, entry)

    case expected(s) do
      :untouched ->
        exists and entry == nil and result.branch == head and result.untouched

      :kept ->
        exists and kept?(entry) and result.branch == head and foretold?

      :removed ->
        merged_branch = s.branches and s.answer == :own

        not exists and removed?(entry) and foretold? and result.restored == head and
          result.branch == if(merged_branch, do: nil, else: head)
    end
  end

  defp foretold?(%{"outcome" => outcome, "reason" => reason}, %{"reason" => reason} = entry),
    do: {outcome, entry["outcome"]} in [{"remove", "removed"}, {"keep", "kept"}]

  defp foretold?(_, _), do: false

  defp kept?(%{"outcome" => "kept", "reason" => reason}), do: is_binary(reason) and reason != ""
  defp kept?(_), do: false

  defp removed?(%{"outcome" => "removed", "reason" => reason}), do: is_binary(reason)
  defp removed?(_), do: false

  # --- the world --------------------------------------------------------------

  defp run(s) do
    home = HalC2.Prop.scratch_home("storage-cleanup-live")
    Application.put_env(:hal_c2, :storage_cleanup_first_ms, nil)

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Settings,
      HalC2.WorkspaceLease,
      {Registry, keys: :unique, name: HalC2.Codex.Registry},
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Claude.Registry},
        id: :claude_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Acp.Registry},
        id: :acp_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Vcs.Registry},
        id: :vcs_registry
      ),
      {HalC2.PullRequests.Branches,
       fetch: fn cwd, branch -> {:ok, answer(s.answer, cwd, branch)} end,
       fetch_open: fn _cwd, _host, _repository -> {:ok, %{pulls: [], complete: true}} end},
      HalC2.StorageCleanup
    ])

    origin = Path.join(home, "origin.git")
    seed = Path.join(home, "seed")
    repo = Path.join(home, "repo")
    git(home, ~w(init -q --bare -b main) ++ [origin])
    git(home, ~w(init -q -b main) ++ [seed])
    File.write!(Path.join(seed, "a.txt"), "a\n")
    File.write!(Path.join(seed, ".gitignore"), ".env\nnode_modules/\n")
    git(seed, ~w(add .))
    git(seed, ~w(-c user.name=t -c user.email=t@t commit -q -m first))
    git(seed, ["push", "-q", origin, "main"])
    git(home, ["clone", "-q", origin, repo])
    git(repo, ~w(remote set-url origin git@github.com:acme/repo.git))
    serve(home, origin)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "p1",
        "title" => "Repo",
        "workspaceRoot" => repo
      })

    {:ok, %{"worktree" => %{"path" => path}}} =
      HalC2.Vcs.create_worktree(%{"cwd" => repo, "refName" => "main", "newRefName" => "hal-c2/t"})

    if s.commit do
      File.write!(Path.join(path, "c.txt"), "c\n")
      git(path, ~w(add c.txt))
      git(path, ~w(-c user.name=t -c user.email=t@t commit -q -m unpublished))
    end

    for kind <- s.kinds do
      {name, content} = @files[kind]
      file = Path.join(path, name)
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, content)
    end

    open(s.open, path)
    thread(s, path)

    {idle, settled, merged, unchanged} = s.rules

    cleanup = %{
      "worktreeAfterDays" => idle,
      "worktreeSettledAfterDays" => settled,
      "worktreeOnMerge" => merged,
      "worktreeUnchanged" => unchanged,
      "branchOnMerge" => s.branches,
      "worktreeKeepWhen" => s.choice
    }

    limited = %{
      "autoResumeLimitedThreads" => s.limit in [:auto, :auto_over],
      "snoozeLimitedThreads" => s.limit in [:snoozed, :over]
    }

    head = commit(path, "HEAD")
    before = {files(path), commit(repo, "refs/heads/hal-c2/t")}

    # Held, so that the preview comes before the sweep the changed policy starts.
    :sys.suspend(HalC2.StorageCleanup)
    {_, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(Map.put(limited, "storageCleanup", cleanup), version)

    {foretold, _total} = HalC2.StorageCleanup.preview("p1", 0, 1)
    untouched = before == {files(path), commit(repo, "refs/heads/hal-c2/t")}
    :sys.resume(HalC2.StorageCleanup)

    # The changed policy sweeps on its own; a call queued behind that returns when it is
    # done, and its report is the one read (a second sweep would find the worktree gone).
    _ = :sys.get_state(HalC2.StorageCleanup, :infinity)

    entry = Enum.find(HalC2.StorageCleanup.report(), &(&1["threadId"] == "t"))
    exists = File.dir?(path)
    branch = commit(repo, "refs/heads/hal-c2/t")

    restored =
      unless exists do
        :ok = HalC2.Orchestration.restore_worktree("t")
        commit(path, "refs/heads/hal-c2/t")
      end

    %{
      exists: exists,
      entry: entry,
      branch: branch,
      head: head,
      foretold: List.first(foretold),
      untouched: untouched,
      restored: restored
    }
  end

  defp commit(cwd, ref) do
    case System.cmd("git", ["rev-parse", "--verify", "-q", ref], cd: cwd) do
      {commit, 0} -> String.trim(commit)
      _ -> nil
    end
  end

  defp files(path) do
    for file <- Path.wildcard(Path.join(path, "**"), match_dot: true),
        File.regular?(file),
        do: {file, File.read!(file)}
  end

  # Every ssh address is served from `origin`, so nothing leaves this machine.
  defp serve(home, origin) do
    ssh = Path.join(home, "fake-ssh")
    File.write!(ssh, "#!/bin/sh\nexec git upload-pack '#{origin}'\n")
    File.chmod!(ssh, 0o755)
    System.put_env("GIT_SSH_COMMAND", ssh)
  end

  defp answer(nil, _cwd, _branch), do: nil

  defp answer(whose, cwd, branch) do
    {head, 0} = System.cmd("git", ~w(rev-parse HEAD), cd: cwd)
    repository = if whose == :own, do: "acme/repo", else: "other/repo"

    %{
      "number" => 4,
      "title" => "t",
      "url" => "https://github.com/#{repository}/pull/4",
      "state" => "merged",
      "baseRef" => "main",
      "headRef" => branch,
      "headSha" => String.trim(head),
      "isDraft" => false
    }
  end

  defp open(nil, _path), do: :ok
  # Its own process, since registering links to the registry the case stops.
  defp open(:session, _path) do
    me = self()

    pid =
      spawn(fn ->
        {:ok, _} = Registry.register(HalC2.Codex.Registry, "t", nil)
        send(me, :registered)
        Process.sleep(:infinity)
      end)

    receive do
      :registered -> Process.put(:hub, pid)
    end
  end

  # A stand-in for the terminal hub, answering what the sweep asks it.
  defp open(:terminal, path) do
    pid =
      spawn(fn ->
        loop = fn loop ->
          receive do
            {:"$gen_call", from, :summaries} ->
              GenServer.reply(from, [%{"status" => "running", "worktreePath" => path}])
              loop.(loop)
          end
        end

        loop.(loop)
      end)

    Process.register(pid, HalC2.Terminal.Hub)
    Process.put(:hub, pid)
  end

  defp thread(s, path) do
    ago = fn seconds ->
      DateTime.utc_now() |> DateTime.add(-seconds) |> DateTime.to_iso8601()
    end

    settled = if s.settled, do: %{"settledAt" => ago.(s.settled)}, else: %{}

    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Streams.commit("t", :thread, [
        {"thread", "t",
         %{
           "s" =>
             Map.merge(settled, %{
               "id" => "t",
               "projectId" => "p1",
               "title" => "t",
               "branch" => "hal-c2/t",
               "worktreePath" => path,
               "createdAt" => ago.(s.activity)
             })
         }}
      ])

    receive do
      {:hal_c2_shell, {:rows, _, [{"t", _}]}} -> :ok
    after
      5_000 -> raise "the thread's row never reached the shell"
    end

    if s.limit, do: limit(s, ago)

    # A turn in progress is a run, from which the row gets its `activeRunId`.
    if s.status == "running" do
      at = ago.(0)

      run = %{
        "id" => "run-1",
        "threadId" => "t",
        "ordinal" => 1,
        "providerInstanceId" => "codex",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "status" => "running",
        "requestedAt" => at,
        "startedAt" => at
      }

      {:ok, _} = HalC2.Streams.commit("t", :thread, [{"run", "run-1", %{"s" => run}}])
      :ok = HalC2.Streams.flush_shell("t")
    end
  end

  # How long ago `:auto_over`'s reset came: after the turn stopped, well clear of a day.
  defp auto_over_reset(s), do: div(s.activity * 3, 4)

  # The thread's last turn failed on a usage limit; the row reads its reset from the
  # error item. `:over`'s and `:auto_over`'s resets came after the turn stopped and
  # before now.
  defp limit(s, ago) do
    at = ago.(s.activity)

    reset =
      case s.limit do
        over when over in [:over, :by_hand_over] -> ago.(div(s.activity, 2))
        :auto_over -> ago.(auto_over_reset(s))
        _ -> DateTime.utc_now() |> DateTime.add(@day) |> DateTime.to_iso8601()
      end

    run = %{
      "id" => "run-0",
      "threadId" => "t",
      "ordinal" => 0,
      "providerInstanceId" => "codex",
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "rootNodeId" => "node-run-0",
      "status" => "failed",
      "requestedAt" => at,
      "startedAt" => at,
      "completedAt" => at
    }

    item = %{
      "id" => "error-0",
      "threadId" => "t",
      "runId" => "run-0",
      "nodeId" => "node-run-0",
      "type" => "error",
      "status" => "failed",
      "ordinal" => 1,
      "failure" => %{"class" => "usage_limit", "message" => "limit", "resetAt" => reset},
      "startedAt" => at,
      "completedAt" => at,
      "updatedAt" => at
    }

    {:ok, _} =
      HalC2.Streams.commit("t", :thread, [
        {"run", "run-0", %{"s" => run}},
        {"turn-item", "error-0", %{"s" => item}},
        {"thread", "t", %{"s" => armed(s.limit, reset)}}
      ])

    :ok = HalC2.Streams.flush_shell("t")
  end

  # Armed to neither resume nor snooze: snoozed by hand for an hour more, or awake.
  defp armed(limit, reset) when limit in [:by_hand, :by_hand_over, :awake] do
    until = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()

    %{
      "snoozedUntil" => if(limit != :awake, do: until),
      "limitRecovery" => %{
        "runId" => "run-0",
        "resetAt" => reset,
        "autoResume" => false,
        "snooze" => false
      }
    }
  end

  defp armed(_limit, _reset), do: %{}

  defp end_case do
    if pid = Process.delete(:hub), do: Process.exit(pid, :kill)
    HalC2.Prop.stop_services()
    Application.delete_env(:hal_c2, :storage_cleanup_first_ms)
    System.delete_env("GIT_SSH_COMMAND")
  end

  defp git(cwd, args), do: {_, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)
end
