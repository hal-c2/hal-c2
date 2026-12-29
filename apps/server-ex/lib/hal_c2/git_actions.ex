defmodule HalC2.GitActions do
  @moduledoc """
  `git.runStackedAction`: commit, push, and open a pull request, in any stacked
  combination, reporting `GitActionProgressEvent`s as each phase runs.

  A missing commit message is written by a coding agent (`HalC2.TextGeneration`), as
  is a feature branch name when one is asked for, in the project's writing style
  (`HalC2.TextGeneration.Style`). Pull requests are GitHub's, via the `gh` CLI: an
  open one for the branch is reused, otherwise one is created with a generated
  title and body that follow the repository's pull request template.

  `start/2` runs an action in its own process and sends each event to the
  subscriber as `{:hal_c2_git_action, action_id, event}`.

  An action has its checkout to itself while it runs (`HalC2.Vcs.CheckoutLock`): a
  branch switch or another action there waits for it, and it for them. It stays on the
  branch it started on: one that moved anyway (a git outside the MC) stops it before it
  commits, pushes or opens a pull request there.
  """

  alias HalC2.Projection.PullRequests, as: Links
  alias HalC2.{Git, GitHub, Paths, PullRequests, Scratch, TextGeneration, Vcs, Workspace}
  alias HalC2.Vcs.CheckoutLock
  alias HalC2.SourceControl.{ChangeRequests, Forgejo, HostError, MergeRequests}
  alias HalC2.TextGeneration.Style

  # Paths from the repository's top, whatever the user's `diff.relative` says.
  @top_relative ~w(-c diff.relative=false)

  # The pseudorefs of an operation in progress, and what it is called.
  @operations [
    {"MERGE_HEAD", "merge"},
    {"CHERRY_PICK_HEAD", "cherry-pick"},
    {"REVERT_HEAD", "revert"}
  ]

  @commit_actions ~w(commit commit_push commit_push_pr)
  # A commit and a push run the repository's hooks, which may run a project's tests, and
  # a push sends its objects (LFS ones too) over whatever link there is: they get half
  # an hour (`:git_hook_timeout`), enough for that and still an end to one that hangs.
  @hook_timeout 1_800_000
  # How much of a thread's history a pull request writer is given.
  @thread_history_chars 8_000

  @doc "Runs the action (`GitRunStackedActionInput`) in a new process."
  def start(%{"actionId" => action_id} = input, subscriber) do
    {:ok, _} =
      Task.start(fn ->
        emit = fn event ->
          send(subscriber, {:hal_c2_git_action, action_id, event_base(input) |> Map.merge(event)})
        end

        run(input, emit)
      end)

    :ok
  end

  defp event_base(input),
    do: %{"actionId" => input["actionId"], "cwd" => input["cwd"], "action" => input["action"]}

  @doc "Runs the action, calling `emit` with each progress event; returns the result or an error."
  def run(%{"cwd" => cwd} = input, emit) do
    # The phase running when an error is thrown, for the failure event.
    Process.put(:git_action_phase, nil)
    Process.put(:git_action_thread, input["threadId"])

    try do
      result = CheckoutLock.run(cwd, "git.runStackedAction", fn -> bounded(input, emit) end)
      link_created(input["threadId"], result["pr"])
      emit.(%{"kind" => "action_finished", "result" => result})
      {:ok, result}
    catch
      {:git_action_error, message, fields} ->
        emit.(
          Map.merge(fields, %{
            "kind" => "action_failed",
            "phase" => Process.get(:git_action_phase),
            "message" => message
          })
        )

        {:error, message}
    after
      # A pull request it opened or pushed to is asked about again, not held.
      HalC2.PullRequests.Branches.forget(cwd)
      HalC2.PullRequests.turn_finished(cwd)
      Vcs.Watch.refresh(cwd)
    end
  end

  # The pull request an action opened or found is linked to the thread it ran beside
  # (`source: "created"`). The action has already succeeded, so a link that cannot be
  # made is only logged.
  defp link_created(thread_id, %{"status" => status, "url" => url})
       when is_binary(thread_id) and status in ["created", "opened_existing"] do
    with %{} = key <- HalC2.Projection.PullRequests.parse_change_request_url(url),
         {:ok, _} <-
           HalC2.Orchestration.dispatch(
             Map.merge(Map.take(key, [:host, :repository, :number]) |> stringify(), %{
               "type" => "thread.pull-request.link",
               "commandId" => "server:pr-created-link:#{HalC2.Environment.uuid4()}",
               "threadId" => thread_id,
               "url" => url,
               "source" => "created"
             })
           ) do
      :ok
    else
      other ->
        require Logger
        Logger.warning("failed to link created pull request to #{thread_id}: #{inspect(other)}")
    end
  end

  defp link_created(_thread_id, _pr), do: :ok

  # Every git the action runs gets a checkout's limit (`Vcs.worktree_timeout/0`, as
  # staging runs the clean filters) unless it names its own, as the commit and the
  # push do; one past it fails the action, naming the git.
  defp bounded(input, emit) do
    case Git.bounded(Vcs.worktree_timeout(), fn -> run_action(input, emit) end) do
      {:ok, result} -> result
      {:error, reason} -> fail!(reason)
    end
  end

  defp hook_timeout, do: Application.get_env(:hal_c2, :git_hook_timeout, @hook_timeout)

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  # `cta` (`GitActionFailureCta`) is what the user can do about it, for a failure
  # with a known remedy.
  defp fail!(message, cta \\ nil),
    do: throw({:git_action_error, message, if(cta, do: %{"cta" => cta}, else: %{})})

  # A code host's refusal (`HalC2.SourceControl.HostError`): its fixed sentence, and
  # whether trying again could help.
  defp fail_host!(%{message: message, retryable: retryable}),
    do: throw({:git_action_error, message, %{"retryable" => retryable}})

  defp phase!(emit, phase, label) do
    Process.put(:git_action_phase, phase)
    emit.(%{"kind" => "phase_started", "phase" => phase, "label" => label})
  end

  defp run_action(%{"cwd" => cwd, "action" => action} = input, emit) do
    with true <- action in @commit_actions,
         message when is_binary(message) <- Vcs.lock_error(cwd) do
      fail!(message)
    end

    status = Map.merge(Vcs.local_status(cwd), Vcs.remote_status(cwd) || %{})
    branch = status["refName"]
    commit? = action in @commit_actions
    feature? = input["featureBranch"] == true

    # A pull request needs its head published: a branch with no upstream, commits
    # its upstream lacks, or an upstream that is its base rather than itself (cut
    # from another branch, even one it is level with) is pushed first.
    remote_name = input["remoteName"]

    # A branch level with its upstream is still published where git pushes it when
    # that is not where its upstream lives (a `pushRemote`, or a `pushurl` beside the
    # fetch URL) and the branch is not there yet.
    republish =
      if remote_name == nil and action in ~w(push create_pr) and status["hasUpstream"] and
           status["aheadCount"] == 0 and status["behindCount"] == 0,
         do: republish_target(cwd, branch)

    push? =
      action in ~w(push commit_push commit_push_pr) or
        (action == "create_pr" and
           (not status["hasUpstream"] or status["aheadCount"] > 0 or
              not tracks_itself?(cwd, branch) or republish != nil))

    pr? = action in ~w(create_pr commit_push_pr)
    host_off = if pr? and status["isRepo"], do: host_plugin_refusal(cwd)

    cond do
      not status["isRepo"] ->
        fail!("#{cwd} is not a git repository.")

      feature? and not commit? ->
        fail!("Feature-branch checkout is only supported for commit actions.")

      not feature? and (push? or pr?) and branch == nil ->
        fail!("Cannot #{if pr?, do: "create a pull request", else: "push"} from detached HEAD.")

      # Ahead of all that asks the host, and of the commit and the push before a pull request.
      host_off ->
        fail!(host_off)

      # A merge is not on the branch until it is committed. `commit_push_pr` commits it
      # first; ahead of the rule below, which a merge with changed files fails too.
      action == "create_pr" and status["mergeInProgress"] == true ->
        fail!("Commit the merge before creating a PR.")

      # The pull request is the branch's commits; changed files beside them stay as they
      # are. With none, the changes are what it was wanted for.
      action == "create_pr" and status["hasWorkingTreeChanges"] and
          not own_commits?(cwd, branch) ->
        fail!("Commit local changes before creating a PR.")

      remote_name != nil and remote_name not in Git.remotes(cwd) ->
        fail!("Cannot push to #{remote_name}: no such git remote.")

      pr? and not feature? ->
        refuse_base_branch!(cwd, branch, remote_name, push?)

      true ->
        :ok
    end

    phases =
      for {wanted, phase} <- [
            {feature?, "branch"},
            {commit?, "commit"},
            {push?, "push"},
            {pr?, "pr"}
          ],
          wanted,
          do: phase

    emit.(%{"kind" => "action_started", "phases" => phases})

    {branch_step, branch, suggestion} =
      if feature? do
        phase!(emit, "branch", "Preparing feature branch...")
        feature_branch(cwd, branch, input)
      else
        {%{"status" => "skipped_not_requested"}, branch, nil}
      end

    commit_step =
      if commit?,
        do: commit(cwd, branch, input, suggestion, emit),
        else: %{"status" => "skipped_not_requested"}

    push_step =
      if push? do
        phase!(emit, "push", "Pushing...")
        on_branch!(cwd, branch)

        if remote_name,
          do: publish(cwd, branch, remote_name),
          else: push(cwd, branch, republish)
      else
        %{"status" => "skipped_not_requested"}
      end

    pr_step =
      if pr? do
        phase!(emit, "pr", "Preparing PR...")
        on_branch!(cwd, branch)
        pull_request(cwd, branch, push_step["status"] == "pushed", republish != nil)
      else
        %{"status" => "skipped_not_requested"}
      end

    result = %{
      "action" => action,
      "branch" => branch_step,
      "commit" => commit_step,
      "push" => push_step,
      "pr" => pr_step
    }

    Map.put(result, "toast", toast(cwd, result, input))
  end

  # --- steps ----------------------------------------------------------------------

  # The checkout is still on the branch the action works on (nil: a detached HEAD).
  defp on_branch!(cwd, branch) do
    case Git.current_branch(cwd) do
      ^branch ->
        :ok

      now ->
        fail!(
          "The checkout moved from #{branch || "a detached HEAD"} to " <>
            "#{now || "a detached HEAD"} while the action ran, so it stopped there."
        )
    end
  end

  defp feature_branch(cwd, branch, input) do
    suggestion =
      suggestion(cwd, branch, input, true) ||
        fail!("Cannot create a feature branch because there are no changes to commit.")

    existing =
      case Git.ok(cwd, ~w(branch --list --no-column --format=%\(refname:short\))) do
        {:ok, out} -> out |> String.split("\n", trim: true) |> MapSet.new(&String.downcase/1)
        _ -> MapSet.new()
      end

    # The writer's own `fix/…` namespace stays; `feature/` goes on a name without one.
    name =
      unique_branch(existing, suggestion["branch"] || feature_branch_name(suggestion["subject"]))

    # `checkout -b` can end a merge, cherry-pick or revert in progress; pointing HEAD
    # at a new branch at the same commit keeps its state and what it staged. Outside
    # one `checkout -b` also works on an unborn branch.
    if operation(cwd) do
      git!(cwd, ["branch", "--no-track", name])
      git!(cwd, ["symbolic-ref", "-m", "feature branch #{name}", "HEAD", "refs/heads/#{name}"])
    else
      git!(cwd, ["checkout", "-b", name])
    end

    {%{"status" => "created", "name" => name}, name, suggestion}
  end

  defp commit(cwd, branch, input, suggestion, emit) do
    if suggestion == nil and blank?(input["commitMessage"]),
      do: phase!(emit, "commit", "Generating commit message...")

    case suggestion || suggestion(cwd, branch, input, false) do
      nil ->
        %{"status" => "skipped_no_changes"}

      %{"subject" => subject, "body" => body, "picks" => picks} ->
        phase!(emit, "commit", "Committing...")
        on_branch!(cwd, branch)
        args = ["commit", "-m", subject] ++ if(body == "", do: [], else: ["-m", body])

        case commit_picks(cwd, picks, &traced_commit(cwd, args, &1, emit)) do
          {0, _err, _sha} ->
            {:ok, sha} = Git.ok(cwd, ~w(rev-parse HEAD))
            %{"status" => "created", "commitSha" => String.trim(sha), "subject" => subject}

          {_status, err, _sha} ->
            fail!("git commit failed: #{last_lines(err)}")
        end
    end
  end

  # Runs `commit`, given the environment its git needs, on what `suggestion/4` staged.
  # Picked files (`:only`) are committed from a copy of the index that holds them and
  # nothing else: another git can stage a file, or commit, at any moment, and the
  # checkout's own index is read only when `git commit` starts (hal-c2#3777).
  # `git commit --only` is not used: it commits a file made again under a picked
  # rename's old name, and Git before 2.25 takes its paths only as arguments.
  defp commit_picks(cwd, {:only, paths, moved}, commit) do
    base =
      with {:ok, sha} <- Git.ok(cwd, ~w(rev-parse -q --verify HEAD)),
           do: [String.trim(sha)],
           else: (_ -> [])

    with_index_copy(cwd, fn _scratch, env ->
      unstage_unpicked!(cwd, paths, moved, env)
      staged = write_tree!(cwd, env)
      {status, _err, sha} = committed = commit.(env)
      if status == 0, do: settle_index!(cwd, base, staged, sha || "HEAD")
      committed
    end)
  end

  defp commit_picks(_cwd, _picks, commit), do: commit.([])

  # Takes what is staged beside the picked files out of the index `env` names.
  defp unstage_unpicked!(cwd, paths, moved, env) do
    unstage_mc!(cwd, Workspace.git_scope(cwd).held, env)
    picked = picked(paths)

    cwd
    |> staged_paths!(["--ignore-submodules=none"], env)
    |> Enum.reject(&(covered?(&1, picked) or &1 in moved))
    |> then(&unstage!(cwd, &1, env))

    remove!(cwd, Enum.reject(moved, &covered?(&1, picked)), env)
  end

  # After the commit `sha` was made from a copy of the index that held the tree `staged`:
  # what its hooks staged or committed is put in the checkout's index as it was
  # committed. A commit made on one another git added since the copy (HEAD was `base`
  # then) undoes that one's changes, so it is taken back and the action fails.
  defp settle_index!(cwd, base, staged, sha) do
    {:ok, out} = Git.ok(cwd, ~w(log -1 --no-show-signature --format=%H%n%P) ++ [sha])
    [ours | parents] = String.split(out)

    if parents != [] and parents != base do
      git!(cwd, ["update-ref", "-m", "commit: taken back", "HEAD", hd(parents), ours])

      fail!(
        "Another commit was made in this checkout at the same moment, so this one was taken back. Try again."
      )
    end

    # The commit stands even when another git holds the index now: its hooks' files then
    # show as staged back.
    with {:ok, out} <-
           Git.ok(cwd, ~w(diff-tree -r -z --name-only --no-renames) ++ [staged, "HEAD"]),
         :ok <- unstage(cwd, String.split(out, <<0>>, trim: true), []) do
      :ok
    else
      {:error, reason} ->
        require Logger
        Logger.warning("the index was not updated after a commit in #{cwd}: #{inspect(reason)}")
    end
  end

  defp write_tree!(cwd, env) do
    case Git.ok(cwd, ~w(write-tree), env: env) do
      {:ok, tree} -> String.trim(tree)
      {:error, reason} -> fail!("git write-tree failed: #{inspect(reason)}")
    end
  end

  # Runs `git commit` with its trace2 events on the pipe its stderr goes to (fd 3, a
  # copy of stderr), so hooks are reported as they start and finish (`hook_started`,
  # `hook_finished`) around the output lines they print (`hook_output`). A hook prints to that pipe too, so its start, its output and its
  # exit arrive in the order they happened; a trace file read beside the pipe could
  # show the exit first. Not fd 2: a git a hook runs inherits the target, and would
  # write its trace into output the hook reads. Returns `{exit status, stderr without
  # the trace, the commit}`, the last as git's own summary abbreviates it (a hook's
  # output is on stderr), nil when it printed none.
  # A commit past `hook_timeout/0` is stopped, the hook it was running with it.
  defp traced_commit(cwd, args, env, emit) do
    git = Application.get_env(:hal_c2, :git_command, "git")
    argv = HalC2.Git.env_prefix() ++ ["sh", "-c", ~s(exec "$0" "$@" 3>&2), git | args]
    place = Git.Contained.place(cwd)

    # The sandbox is inside what stops the commit, whose notes are the MC's own files.
    {argv, env} = contained!(place, cwd, args, argv, [{"GIT_TRACE2_EVENT", "3"} | env])

    streamed =
      Git.stopping(argv, hook_timeout(), fn argv, run_env ->
        argv
        |> Exile.stream(
          cd: cwd,
          env: HalC2.Subprocess.Env.overlay(run_env ++ env),
          stderr: :consume,
          ignore_epipe: true
        )
        |> Enum.reduce(
          {nil, %{sid: nil, hook: nil, children: %{}, err: [], sha: nil, pending: %{}}},
          fn
            {:exit, {:status, status}}, {_, trace} -> {status, trace}
            {:exit, _}, {_, trace} -> {1, trace}
            {stream, data}, {status, trace} -> {status, trace_chunk(emit, trace, stream, data)}
          end
        )
        |> then(&{:ok, &1})
      end)

    {status, trace} =
      case streamed do
        {:ok, {:ok, traced}} -> traced
        {:exit, reason} -> fail!("git commit exited: #{inspect(reason)}")
        :timeout -> fail!("git commit timed out after #{hook_timeout()} ms")
      end

    trace =
      Enum.reduce(trace.pending, trace, fn {stream, rest}, trace ->
        trace_line(emit, trace, stream, rest)
      end)

    if trace.hook,
      do: hook_finished(emit, trace.hook, nil)

    err = trace.err |> Enum.reverse() |> Enum.join("\n")
    {status, if(place && status != 0, do: Git.Contained.signing(err), else: err), trace.sha}
  end

  defp contained!(nil, _cwd, _args, argv, env), do: {argv, env}

  defp contained!(place, cwd, args, argv, env) do
    with {:ok, place} <- place,
         {:ok, argv, env} <- Git.Contained.wrap(place, cwd, args, argv, env) do
      {argv, env}
    else
      {:error, reason} -> fail!(reason)
    end
  end

  defp trace_chunk(emit, trace, stream, data) do
    buffer = Map.get(trace.pending, stream, "") <> IO.iodata_to_binary(data)
    [rest | lines] = buffer |> String.split("\n") |> Enum.reverse()
    trace = Enum.reduce(Enum.reverse(lines), trace, &trace_line(emit, &2, stream, &1))
    put_in(trace.pending[stream], rest)
  end

  # A line of this git's trace, of the trace of a git a hook runs (skipped), or one
  # printed by git or a hook. A hook's output without a final newline runs into the
  # record after it, so a record is looked for where it starts, not only at the start.
  defp trace_line(emit, trace, :stderr, line) do
    {output, record} =
      line
      |> :binary.matches(~s({"event":"))
      |> Enum.find_value({line, nil}, fn {at, _} -> split_record(trace, line, at) end)

    trace =
      if output != "" or record == nil, do: output_line(emit, trace, :stderr, output), else: trace

    case record do
      # A git a hook runs traces there too.
      {:nested, _} -> trace
      {:ok, record} -> trace_event(emit, %{trace | sid: trace.sid || record["sid"]}, record)
      nil -> trace
    end
  end

  defp trace_line(emit, trace, stream, line), do: output_line(emit, trace, stream, line)

  # The output before a record starting at `at`, and the record: this git's (its first
  # record names the session) or a nested git's, whose session is under it. Nil when
  # no record starts there.
  defp split_record(trace, line, at) do
    {output, json} = :erlang.split_binary(line, at)

    with {:ok, %{"event" => _, "sid" => sid} = record} when is_binary(sid) <- JSON.decode(json) do
      cond do
        trace.sid == nil and not String.contains?(sid, "/") -> {output, {:ok, record}}
        sid == trace.sid -> {output, {:ok, record}}
        trace.sid && String.starts_with?(sid, trace.sid <> "/") -> {output, {:nested, record}}
        true -> nil
      end
    else
      _ -> nil
    end
  end

  defp output_line(emit, trace, stream, line) do
    if (text = String.trim(line)) != "" do
      emit.(%{
        "kind" => "hook_output",
        "hookName" => trace.hook && trace.hook.name,
        "stream" => Atom.to_string(stream),
        "text" => text
      })
    end

    cond do
      stream == :stderr ->
        %{trace | err: [line | trace.err]}

      # `[main 1a2b3c4] subject`
      sha = Regex.run(~r/^\[[^\]]+ ([0-9a-f]{4,})\] /, line) ->
        %{trace | sha: trace.sha || List.last(sha)}

      true ->
        trace
    end
  end

  defp trace_event(emit, trace, %{"event" => "child_start", "child_class" => "hook"} = record) do
    hook = %{name: record["hook_name"], started: System.monotonic_time(:millisecond)}
    emit.(%{"kind" => "hook_started", "hookName" => hook.name})
    %{trace | hook: hook, children: Map.put(trace.children, record["child_id"], hook.name)}
  end

  # The exit of a hook names its child, not the hook.
  defp trace_event(emit, trace, %{"event" => "child_exit", "child_id" => child} = record)
       when is_map_key(trace.children, child) do
    {name, children} = Map.pop(trace.children, child)
    trace = %{trace | children: children}

    if trace.hook && trace.hook.name == name do
      hook_finished(emit, trace.hook, record["code"])
      %{trace | hook: nil}
    else
      trace
    end
  end

  # Git without child events for hooks still ends the hook's region.
  defp trace_event(emit, %{hook: %{name: name} = hook} = trace, %{
         "event" => "region_leave",
         "category" => "hook",
         "label" => name
       }) do
    hook_finished(emit, hook, nil)
    %{trace | hook: nil}
  end

  defp trace_event(_emit, trace, _record), do: trace

  defp hook_finished(emit, hook, code) do
    emit.(%{
      "kind" => "hook_finished",
      "hookName" => hook.name,
      "exitCode" => code,
      "durationMs" => System.monotonic_time(:millisecond) - hook.started
    })
  end

  # Stages the chosen files (or everything) and writes the message, with what was
  # staged as `"picks"` for `commit_picks/3`; nil when there is nothing to commit, and
  # an error when files were named, as the action would go on to push or open a pull
  # request the user meant for them (hal-c2#3776). Picked paths are relative to the
  # repository's top, as status
  # lists them, whichever folder of it the project is (upstream #20175); a picked
  # rename brings the path it left (`moved_from/2`). The files are staged in a scratch
  # copy of the index first, and in the real one only once there is something to commit
  # and a message for it: a writer that fails, or picked files without a change, leave
  # the user's staging as it was (upstream #15532).
  defp suggestion(cwd, branch, input, include_branch) do
    paths = with [_ | _] = paths <- input["filePaths"], do: paths, else: (_ -> nil)
    refuse_conflict_markers!(cwd, paths)
    moved = if paths, do: moved_from(cwd, paths), else: []
    whole? = paths != nil and refuse_partial!(cwd, paths ++ moved)
    picks = paths && if(whole?, do: {:whole, paths ++ moved}, else: {:only, paths, moved})

    suggestion =
      case custom_message(input["commitMessage"]) do
        {subject, body} ->
          suggestion = %{"subject" => subject, "body" => body}

          suggestion =
            if include_branch,
              do: Map.put(suggestion, "branch", feature_branch_name(subject)),
              else: suggestion

          # Everything is staged at once: finding nothing leaves the index as it was.
          if paths == nil or with_scratch_index(cwd, &staged(cwd, picks, &1)),
            do: staged(cwd, picks, []) && suggestion

        nil ->
          generated =
            with_scratch_index(cwd, fn env ->
              if summary = staged(cwd, picks, env),
                do: write_message(cwd, branch, summary, include_branch, env)
            end)

          if generated, do: stage!(cwd, picks, [])
          generated
      end

    cond do
      suggestion -> Map.put(suggestion, "picks", picks)
      paths -> fail!("None of the chosen files has changes to commit, so the action stopped.")
      true -> nil
    end
  end

  # Stages `picks` and tells what is staged then (`staged_summary/2`); nil when there is
  # nothing to commit.
  defp staged(cwd, picks, env) do
    stage!(cwd, picks, env)
    summary = staged_summary(cwd, env)
    if committable?(cwd, summary), do: summary
  end

  # Something to commit: a staged change, or a merge, which records its second
  # parent even when it was resolved to HEAD's tree (upstream #35778).
  defp committable?(_cwd, summary) when summary != "", do: true
  defp committable?(cwd, ""), do: ref?(cwd, "MERGE_HEAD")

  # Stages everything, or the picked paths alone. During a merge, cherry-pick or
  # revert (`:whole`) the picked paths are every changed file, and those with
  # changes the index lacks are staged as they are;
  # otherwise (`:only`) the index is first reset to HEAD, and the paths the picked
  # renames left are taken out of it. The real index is reset with
  # `git reset`; a scratch one (`env` names it) with `read-tree`, which leaves the
  # repository's state files (`SQUASH_MSG`, `MERGE_MSG`) alone.
  # None of it takes in the MC's own files (`HalC2.Workspace.git_scope/1`), which no
  # client was shown.
  defp stage!(cwd, nil, env) do
    scope = Workspace.git_scope(cwd)
    unstage_mc!(cwd, scope.held, env)
    git!(cwd, ["add", "-A", "--" | scope.all], env: env)
  end

  defp stage!(cwd, {:whole, paths}, env) do
    unstage_mc!(cwd, Workspace.git_scope(cwd).held, env)
    picked = picked(paths)

    update!(
      cwd,
      for({[_x, y], path} <- changes(cwd, env), y != ?\s, covered?(path, picked), do: path),
      env
    )
  end

  defp stage!(cwd, {:only, paths, moved}, env) do
    cond do
      env != [] ->
        git!(cwd, ["read-tree", if(committed?(cwd), do: "HEAD", else: "--empty")], env: env)

      true ->
        # A reset that fails (another git holds the index lock) stops the commit:
        # carrying on could commit files the user left out.
        case Git.run(cwd, ["reset"]) do
          {:ok, %{status: 0}} -> :ok
          {:ok, %{err: err}} -> fail!("git reset failed: #{last_lines(err)}")
          {:error, reason} -> fail!("git reset failed: #{reason}")
        end
    end

    remove!(cwd, moved, env)
    update!(cwd, paths, env)
  end

  # Stages `paths` as the working tree has them. `git add` refuses a path in neither the
  # index nor the working tree, and another git can stage a deletion at any moment before
  # it runs, so what is gone from disk is taken out of the index by name instead, which
  # holds whether or not it is still there. A path in neither (a file staged as new and
  # deleted since, which status lists) has nothing to stage.
  # sobelow_skip ["Traversal.FileModule"]
  defp update!(cwd, paths, env) do
    top = top(cwd)

    {gone, there} =
      Enum.split_with(paths, fn path ->
        match?({:error, why} when why in [:enoent, :enotdir], File.lstat(Path.join(top, path)))
      end)

    remove!(cwd, deleted(cwd, gone, env), env)
    add!(cwd, there, env)
  end

  # The files in the index that `paths`, files or folders gone from disk, name: without
  # the MC's own, and without those a sparse checkout leaves out.
  defp deleted(_cwd, [], _env), do: []

  defp deleted(cwd, paths, env) do
    exclude = Workspace.git_scope(cwd).exclude

    paths
    |> Enum.map(&top_literal/1)
    |> batches()
    |> Enum.flat_map(
      &listed!(cwd, ~w(ls-files -z --deleted --full-name --) ++ &1 ++ exclude, env)
    )
  end

  # Puts the MC's own files someone staged by hand back to HEAD's in the index. One
  # staged as deleted stays so, which is how a tracked one is taken out of the
  # repository, and so does what a merge in progress brings.
  defp unstage_mc!(_cwd, [], _env), do: :ok

  defp unstage_mc!(cwd, held, env) do
    merged =
      for {ref, _name} <- @operations,
          ref?(cwd, ref),
          path <-
            listed!(cwd, ~w(ls-tree -r -z --name-only --full-tree) ++ [ref, "--" | held], env),
          into: MapSet.new(),
          do: path

    cwd
    |> staged_paths!(["--diff-filter=d", "--" | held], env)
    |> Enum.reject(&MapSet.member?(merged, &1))
    |> then(&unstage!(cwd, &1, env))
  end

  # Puts `paths` back to HEAD's in the index `env` names (the checkout's own for `[]`).
  defp unstage(_cwd, [], _env), do: :ok

  defp unstage(cwd, paths, env) do
    paths
    |> Enum.map(&top_literal/1)
    |> batches()
    |> Enum.find_value(:ok, fn specs ->
      with {:ok, _} <- Git.ok(cwd, ["reset", "-q", "--" | specs], env: env), do: nil
    end)
  end

  defp unstage!(cwd, paths, env) do
    with {:error, reason} <- unstage(cwd, paths, env),
         do: fail!("git reset failed: #{inspect(reason)}")
  end

  # The staged paths, from the repository's top, both of a rename; `args` go to git diff.
  defp staged_paths!(cwd, args, env),
    do: listed!(cwd, @top_relative ++ ~w(diff --cached --name-only -z --no-renames) ++ args, env)

  defp listed!(cwd, args, env) do
    case Git.run(cwd, args, env: env) do
      {:ok, %{status: 0, truncated: false, out: out}} -> String.split(out, <<0>>, trim: true)
      _ -> fail!("Cannot commit: the staged files could not be read.")
    end
  end

  # The path each picked rename left. Status lists a rename as its new path, and that
  # one alone would commit a copy. Read before the index is reset, which ends the
  # rename, and as status reads it: with `diff.renames` off both paths are listed, and
  # picked, on their own, and a file that left the MC's own is listed as a new one.
  defp moved_from(cwd, paths) do
    args =
      ~w(-c diff.relative=false diff HEAD --name-status -z --diff-filter=R --) ++
        Workspace.git_scope(cwd).all

    with true <- committed?(cwd),
         {:ok, %{status: 0, truncated: false, out: out}} <- Git.run(cwd, args) do
      picked = picked(paths)

      for [_score, old, new] <- out |> String.split(<<0>>, trim: true) |> Enum.chunk_every(3),
          covered?(new, picked),
          do: old
    else
      false -> []
      {:ok, %{status: 0}} -> fail!("Too many renamed files to commit some of them.")
      {:ok, %{err: err}} -> fail!("git diff failed: #{last_lines(err)}")
      {:error, reason} -> fail!("git diff failed: #{reason}")
    end
  end

  # Whether the branch has a commit yet.
  defp committed?(cwd), do: match?({:ok, _}, Git.ok(cwd, ~w(rev-parse -q --verify HEAD)))

  # Takes exactly `paths` out of the index. `git add` of one would add what is there
  # now: a new file of that name, or every file of a new folder.
  defp remove!(_cwd, [], _env), do: :ok

  defp remove!(cwd, paths, env) do
    git!(top(cwd), ~w(update-index -z --force-remove --stdin),
      env: env,
      input: Enum.map(paths, &(&1 <> <<0>>))
    )
  end

  # `git add -A` of `paths`, given on stdin: thousands of them passed as arguments
  # pass the system's limit (E2BIG, upstream #35128). Git before 2.25 has no
  # `--pathspec-from-file` and they go as arguments, a bounded batch at a time
  # (upstream #28850).
  defp add!(_cwd, [], _env), do: :ok

  defp add!(cwd, paths, env) do
    specs = Enum.map(paths, &top_literal/1)
    exclude = Workspace.git_scope(cwd).exclude
    args = ~w(add -A --pathspec-from-file=- --pathspec-file-nul)

    case Git.run(cwd, args, env: env, input: Enum.map(specs ++ exclude, &(&1 <> <<0>>))) do
      {:ok, %{status: 0}} ->
        :ok

      {:ok, %{err: err}} ->
        if err =~ "pathspec-from-file",
          do:
            Enum.each(batches(specs), &git!(cwd, ["add", "-A", "--"] ++ &1 ++ exclude, env: env)),
          else: fail!("git add failed: #{last_lines(err)}")

      {:error, reason} ->
        fail!("git add failed: #{reason}")
    end
  end

  # `specs` in runs of at most 100 kB, well inside any system's argument limit.
  defp batches(specs) do
    Enum.chunk_while(
      specs,
      {[], 0},
      fn spec, {run, size} ->
        if size + byte_size(spec) > 100_000 and run != [],
          do: {:cont, Enum.reverse(run), {[spec], byte_size(spec)}},
          else: {:cont, {[spec | run], size + byte_size(spec)}}
      end,
      fn {run, _size} -> {:cont, Enum.reverse(run), {[], 0}} end
    )
  end

  defp top_literal(path), do: ":(top,literal)" <> path

  # The picked paths as a set for `covered?/2`. A folder status collapsed (`new/`,
  # its untracked files past the listing's bound) is the folder.
  defp picked(paths), do: MapSet.new(paths, &String.trim_trailing(&1, "/"))

  # Whether `path` (from the repository's top) is one of `picked`, or inside one.
  defp covered?(path, picked) do
    MapSet.member?(picked, path) or
      (String.contains?(path, "/") and covered?(Path.dirname(path), picked))
  end

  # What the writer reads covers the whole repository: a user's `diff.relative` would
  # leave out what changed outside a project's subfolder.
  @whole_diff ~w(-c diff.relative=false diff)

  defp staged_summary(cwd, env) do
    scope = Workspace.git_scope(cwd).all

    {:ok, summary} =
      Git.ok(cwd, @whole_diff ++ ~w(--cached --name-status --) ++ scope, env: env)

    String.trim(summary)
  end

  defp write_message(cwd, branch, summary, include_branch, env) do
    {:ok, %{out: patch}} =
      Git.run(
        cwd,
        @whole_diff ++
          ~w(--no-ext-diff --no-textconv --cached --patch --minimal --) ++
          Workspace.git_scope(cwd).all,
        max_bytes: 200_000,
        env: env
      )

    policy = Style.policy(cwd)

    case TextGeneration.commit_message(cwd, branch, summary, patch, include_branch,
           policy: policy
         ) do
      {:ok, generated} -> generated
      {:error, reason} -> fail!("Could not write a commit message: #{reason}")
    end
  end

  # Runs `fun` with the environment of a copy of the checkout's index
  # (`with_index_copy/2`) and an object directory of its own that reads the
  # repository's (`GIT_OBJECT_DIRECTORY`), so the files staged there leave nothing
  # in the repository when no commit follows (upstream #34595).
  # sobelow_skip ["Traversal.FileModule"]
  defp with_scratch_index(cwd, fun) do
    [objects] = git_paths(cwd, ["objects"])

    # The repository's own alternates are named here, deepest first, rather than
    # reached through its objects: that would take one level more of git's five,
    # and git past them reads a repository with missing objects and exits 0.
    alternates = Enum.reverse(alternates(cwd)) ++ [c_quoted(objects)]

    with_index_copy(cwd, fn scratch, env ->
      File.mkdir!(Path.join(scratch, "objects"))

      fun.([
        {"GIT_OBJECT_DIRECTORY", Path.join(scratch, "objects")},
        {"GIT_ALTERNATE_OBJECT_DIRECTORIES", Enum.join(alternates, ":")} | env
      ])
    end)
  end

  # Runs `fun` with a private folder of the MC's scratch (`HalC2.Scratch`), removed
  # afterwards whatever happens, and the environment of a copy of the checkout's index
  # in it (`GIT_INDEX_FILE`).
  # sobelow_skip ["Traversal.FileModule"]
  defp with_index_copy(cwd, fun) do
    [index] = git_paths(cwd, ["index"])

    Scratch.with_dir("hal-c2-index", fn scratch ->
      copy = Path.join(scratch, "index")
      # No index yet is an empty one.
      File.cp(index, copy)
      fun.(scratch, [{"GIT_INDEX_FILE", copy}])
    end)
  end

  # Every alternate object directory the repository reads, in the order git links
  # them, C-quoted: a `:` would split it otherwise (git 2.11.1 and later read them).
  defp alternates(cwd) do
    case Git.ok(cwd, ~w(count-objects -v)) do
      {:ok, out} ->
        for "alternate: " <> path <- String.split(out, "\n"),
            do: if(String.starts_with?(path, ~s(")), do: path, else: c_quoted(path))

      _ ->
        []
    end
  end

  defp c_quoted(path), do: ~s(") <> String.replace(path, ["\\", ~s(")], &("\\" <> &1)) <> ~s(")

  # The absolute paths of `names` in the repository's git directory, each read on its
  # own: a path may hold a newline. Git gives them relative to the physical folder,
  # which a project opened through a symlink is not (upstream 49b858b8), so they are
  # asked from the top it names.
  defp git_paths(cwd, names) do
    top = top(cwd)

    for name <- names do
      {:ok, path} = Git.ok(top, ["rev-parse", "--git-path", name])
      Path.expand(String.replace_suffix(path, "\n", ""), top)
    end
  end

  defp top(cwd) do
    {:ok, top} = Git.ok(cwd, ~w(rev-parse --show-toplevel))
    String.replace_suffix(top, "\n", "")
  end

  # The merge, cherry-pick or revert in progress, or nil. `git reset` ends any of
  # them, and committing part of one drops the rest of it (upstream #24744, #35120).
  # A cherry-pick or revert of several commits keeps the rest in the sequencer,
  # also when one stopped with `--no-commit` and wrote no head (upstream #28912).
  # sobelow_skip ["Traversal.FileModule"]
  defp operation(cwd) do
    Enum.find_value(@operations, fn {ref, name} -> ref?(cwd, ref) && name end) ||
      with [sequencer] <- git_paths(cwd, ["sequencer"]),
           true <- File.dir?(sequencer) do
        todo = File.read(Path.join(sequencer, "todo"))
        if match?({:ok, "revert " <> _}, todo), do: "revert", else: "cherry-pick"
      else
        _ -> nil
      end
  end

  # Whether the pseudoref `name` (`MERGE_HEAD`) is there; a branch or tag of that
  # name is not it.
  defp ref?(cwd, name) do
    Git.ok(
      cwd,
      ~w(-c core.warnAmbiguousRefs=false rev-parse -q --verify --symbolic-full-name) ++ [name]
    ) ==
      {:ok, name <> "\n"}
  end

  # With an operation in progress the picked paths must hold every changed file:
  # refused before the index changes when one is left out. True when one is in
  # progress, so the picked paths are staged without the reset. They still bound
  # what is staged, so a file another writer changes after the check stays out.
  defp refuse_partial!(cwd, paths) do
    case operation(cwd) do
      nil ->
        false

      op ->
        if left_out?(cwd, paths),
          do:
            fail!(
              "A #{op} must be committed whole: include every changed file to finish the #{op}."
            )

        true
    end
  end

  # Whether any file changed anywhere in the repository (untracked included, and a
  # submodule whatever `diff.ignoreSubmodules` says) is not among `paths`, which are
  # relative to the repository's top.
  defp left_out?(cwd, paths) do
    picked = picked(paths)
    Enum.any?(changes(cwd, []), fn {_xy, path} -> not covered?(path, picked) end)
  end

  # Every changed path of the repository (untracked included, and a submodule
  # whatever `diff.ignoreSubmodules` says, unless for an MC's own files alone) from its
  # top, with its two status letters (`[index, working tree]`). A listing cut at git's output bound would
  # hide the paths past it, so it refuses instead.
  defp changes(cwd, env) do
    args =
      ~w(status --porcelain -z --untracked-files=all --ignore-submodules=none --no-renames --) ++
        with([] <- Workspace.git_scope(cwd).all, do: [":(top)"])

    case Git.run(cwd, args, env: env) do
      {:ok, %{status: 0, truncated: false, out: out}} ->
        Vcs.Submodules.changes(cwd, out, env)

      {:ok, %{status: 0}} ->
        fail!("Too many changed files to commit some of them: commit every file instead.")

      {:ok, %{err: err}} ->
        fail!("git status failed: #{last_lines(err)}")

      {:error, reason} ->
        fail!("git status failed: #{reason}")
    end
  end

  # Staging marks an unmerged path resolved, so a file still holding a conflict would
  # be committed as it is and git's own refusal never fires. Checked before the
  # staging (and before the reset of a picked-files commit, which would drop the
  # unmerged state), for the paths being committed.
  defp refuse_conflict_markers!(cwd, paths) do
    # Every unmerged path, the picked ones kept here rather than named to git: there
    # may be more of them than fit in its arguments. A listing cut at git's output
    # bound could hide a picked one, so it refuses instead.
    picked = paths && picked(paths)
    scope = Workspace.git_scope(cwd)
    args = @top_relative ++ ~w(diff --name-only -z --diff-filter=U --)

    if scope.held != [] and Git.ok(cwd, args ++ scope.held) != {:ok, ""},
      do:
        fail!(
          "Cannot commit: a file of the MC's own is in conflict. Resolve it with git in a terminal first."
        )

    out =
      case Git.run(cwd, args ++ scope.all) do
        {:ok, %{status: 0, truncated: false, out: out}} ->
          out

        {:ok, %{status: 0}} ->
          fail!("Cannot commit: too many unmerged files to check them for conflict markers.")

        {:ok, %{err: err}} ->
          fail!("git diff failed: #{last_lines(err)}")

        {:error, reason} ->
          fail!("git diff failed: #{reason}")
      end

    with true <- out != "",
         {:ok, tree} <- Git.ok(cwd, ~w(hash-object -t tree /dev/null)) do
      tree = String.trim(tree)

      unresolved =
        out
        |> String.split(<<0>>, trim: true)
        |> Enum.uniq()
        |> Enum.filter(&(picked == nil or covered?(&1, picked)))
        |> Enum.filter(&unresolved?(cwd, tree, &1))

      if unresolved != [],
        do:
          fail!(
            "Cannot commit: #{Enum.join(unresolved, ", ")} still #{if match?([_], unresolved), do: "has", else: "have"} unresolved conflict markers. Resolve the conflicts first."
          )
    end
  end

  # The unmerged `path` (from the repository's top) as git reads it: its diff from
  # the empty tree, so a `working-tree-encoding` such as UTF-16 and clean filters
  # are applied as they are to what would be committed (upstream #36817). Scanned
  # as it arrives, so a large file costs a chunk of memory, not its size. A file
  # deleted on one side and not restored has no lines.
  defp unresolved?(cwd, tree, path) do
    caller = self()
    ref = make_ref()

    # `on_stdout` runs in the process reading git; it keeps its scan there.
    scan_chunk = fn chunk ->
      with {_rest, _want} = state <- Process.get(ref, {"", :opening}) do
        case scan(chunk, state, :diff) do
          {:cont, state} ->
            Process.put(ref, state)

          {:halt, found} ->
            Process.put(ref, :done)
            if found, do: send(caller, {ref, :unresolved})
        end
      end
    end

    Git.run(
      cwd,
      ~w(-c diff.relative=false diff --no-color --no-ext-diff --no-textconv --text) ++
        [tree, "--", top_literal(path)],
      on_stdout: scan_chunk
    )

    receive do
      {^ref, :unresolved} -> true
    after
      0 -> false
    end
  end

  @doc """
  Whether `text` (a binary, or an enumerable of chunks of one) holds a conflict
  block git left: an opening `<<<<<<<` line and a closing `>>>>>>>` line after it.
  A lone `=======` line, as under a Markdown heading, is not one. Stops at the
  closing line, and keeps no more than a line's first bytes between chunks.
  """
  def conflict_markers?(text) when is_binary(text), do: conflict_markers?([text])

  def conflict_markers?(chunks) do
    chunks
    |> Stream.concat([:eof])
    |> Enum.reduce_while({"", :opening}, &scan(&1, &2, :text))
  end

  # One chunk of text (`:text`), or of a diff whose lines are added (`:diff`: each
  # starts with `+`), scanned on from `{rest, want}`.
  defp scan(:eof, {rest, want}, mode),
    do: {:halt, want == :closing and marker_line(rest, mode) == :closing}

  defp scan(chunk, {rest, want}, mode),
    do: scan_lines(:binary.split(rest <> chunk, "\n", [:global]), want, mode)

  # The last piece has no newline yet; it carries over to the next chunk.
  defp scan_lines([rest], want, mode) do
    keep = if mode == :diff, do: 10, else: 9
    {:cont, {binary_part(rest, 0, min(byte_size(rest), keep)), want}}
  end

  defp scan_lines([line | lines], want, mode) do
    case {want, marker_line(line, mode)} do
      {:opening, :opening} -> scan_lines(lines, :closing, mode)
      {:closing, :closing} -> {:halt, true}
      _ -> scan_lines(lines, want, mode)
    end
  end

  defp marker_line(line, :text), do: marker_line(line)
  defp marker_line(<<"+", line::binary>>, :diff), do: marker_line(line)
  defp marker_line(_line, :diff), do: nil

  # Seven marker characters, then a space, the line's end, or a CR ending it. The
  # first nine bytes decide, which is all a carried-over line keeps.
  defp marker_line(<<"<<<<<<<", tail::binary>>), do: if(marker_tail?(tail), do: :opening)
  defp marker_line(<<">>>>>>>", tail::binary>>), do: if(marker_tail?(tail), do: :closing)
  defp marker_line(_), do: nil

  defp marker_tail?(tail), do: tail in ["", "\r"] or match?(<<" ", _::binary>>, tail)

  defp custom_message(nil), do: nil

  defp custom_message(message) do
    case message |> String.replace("\r\n", "\n") |> String.trim() |> String.split("\n") do
      [""] -> nil
      [subject | rest] -> {String.trim(subject), rest |> Enum.join("\n") |> String.trim()}
    end
  end

  # `republish` (`republish_target/2`) names where a branch level with its upstream
  # is published because git pushes it elsewhere; nil when it is not.
  defp push(cwd, branch, republish) do
    status = Vcs.remote_status(cwd) || %{}
    upstream = Git.upstream(cwd, branch)
    # An upstream whose remote-tracking ref is gone (its branch was deleted and pruned)
    # still has config; treat it as unset so the push publishes the branch again.
    upstream = upstream && upstream_ref_exists?(cwd, upstream) && upstream
    upstream_name = upstream && upstream_branch_name(upstream)

    # A local branch named after its upstream under a remote's prefix
    # ("upstream/effect-atom" tracking "origin/effect-atom") is that branch.
    same? = upstream_name && Git.same_branch?(cwd, branch, upstream_name)

    cond do
      upstream && same? && status["aheadCount"] == 0 && status["behindCount"] == 0 &&
          republish == nil ->
        %{"status" => "skipped_up_to_date", "branch" => branch, "upstreamBranch" => upstream.ref}

      # Pushed where git's settings send it (`push_destination/3`), named
      # explicitly: a plain push refuses an upstream of a different name
      # (push.default simple). The branch keeps tracking its upstream.
      upstream && upstream.remote && same? ->
        {remote, name} = push_destination(cwd, branch, upstream)
        push!(cwd, ["push", "--", remote, "HEAD:refs/heads/#{name}"], remote)
        %{"status" => "pushed", "branch" => branch, "upstreamBranch" => "#{remote}/#{name}"}

      # Cut from another branch: the upstream is its base, not its publish
      # target. Publish under its own name — to the configured push remote when
      # one is set, as git would, else to the base's remote — and remember the base.
      upstream && upstream.remote ->
        result = publish(cwd, branch, configured_push_remote(cwd, branch) || upstream.remote)

        # Publishing replaces the tracking that named the base, so remember
        # it as it was read: qualified with its remote when that is not the
        # primary one, or `base_branch/2` would take the primary remote's
        # branch of the same name instead.
        base =
          if upstream.remote == Git.primary_remote(cwd),
            do: upstream_name,
            else: upstream.ref

        remember_base(cwd, branch, base)
        result

      # Cut from a local branch: that branch is its base, as above, but it
      # names no remote to publish to, so the push remote fallback decides.
      upstream && is_nil(upstream.remote) && !same? ->
        remote =
          push_remote(cwd, branch) ||
            fail!("Cannot push because no git remote is configured for this repository.")

        result = publish(cwd, branch, remote)
        remember_base(cwd, branch, upstream_name)
        result

      remote = push_remote(cwd, branch) ->
        publish(cwd, branch, remote)

      true ->
        fail!("Cannot push because no git remote is configured for this repository.")
    end
  end

  # Where a branch that tracks itself on a remote is pushed, as `{remote, name}`:
  # under its upstream's name, to the configured push remote (`pushRemote`, then
  # `remote.pushDefault`) when one is set, as a plain `git push` would, else to
  # the upstream's remote. An alias ("upstream/effect-atom" tracking
  # "origin/effect-atom") always goes to its upstream's remote.
  defp push_destination(cwd, branch, upstream) do
    name = upstream_branch_name(upstream)

    remote =
      if name == branch,
        do: configured_push_remote(cwd, branch) || upstream.remote,
        else: upstream.remote

    {remote, name}
  end

  # Where a branch level with its upstream still has to be published, or nil:
  # git pushes it somewhere its remote-tracking ref does not show (a configured
  # push remote other than the upstream's, or a `pushurl` beside the remote's
  # fetch URL) and that repository does not hold HEAD. Asked with one
  # `git ls-remote`, only when the destination differs; an unanswered probe
  # publishes, and the push says what went wrong.
  defp republish_target(cwd, branch) do
    with %{remote: remote} = upstream when is_binary(remote) <- Git.upstream(cwd, branch),
         true <- Git.same_branch?(cwd, branch, upstream_branch_name(upstream)),
         {push_remote, name} = destination <- push_destination(cwd, branch, upstream),
         true <- push_remote != remote or push_url(cwd, remote) != Git.remote_url(cwd, remote),
         false <- remote_has_head?(cwd, push_url(cwd, push_remote), name) do
      destination
    else
      _ -> nil
    end
  end

  # Whether the repository at `url` has `refs/heads/<name>` at HEAD or ahead of it.
  defp remote_has_head?(cwd, url, name) do
    with {:present, sha} <- remote_holds?(cwd, url, name),
         {:ok, _} <- Git.ok(cwd, ["merge-base", "--is-ancestor", "HEAD", sha]),
         do: true,
         else: (_ -> false)
  end

  # Whether `branch`'s upstream is the branch itself on a remote, as opposed to
  # a branch it was cut from.
  defp tracks_itself?(_cwd, nil), do: false

  defp tracks_itself?(cwd, branch) do
    case Git.upstream(cwd, branch) do
      %{remote: remote} = upstream when is_binary(remote) ->
        Git.same_branch?(cwd, branch, upstream_branch_name(upstream))

      _ ->
        false
    end
  end

  # Remembers the base a branch was cut from, unless one is remembered already
  # (set by the user or `gh`), which still names the base it means.
  defp remember_base(cwd, branch, base) do
    key = "branch.#{branch}.gh-merge-base"

    with {:error, _} <- Git.ok(cwd, ["config", "--get", key]),
         do: Git.ok(cwd, ["config", key, base])
  end

  defp upstream_branch_name(%{remote: nil, ref: name}), do: name

  defp upstream_branch_name(%{remote: remote, ref: ref}),
    do: String.replace_prefix(ref, "#{remote}/", "")

  # Publishes `branch` on `remote` under its own name (a branch named after the
  # remote's branch loses the remote's prefix) and tracks it there.
  defp publish(cwd, branch, remote) do
    name = String.replace_prefix(branch, "#{remote}/", "")
    push!(cwd, ["push", "-u", "--", remote, "HEAD:refs/heads/#{name}"], remote)

    %{
      "status" => "pushed",
      "branch" => branch,
      "upstreamBranch" => "#{remote}/#{name}",
      "setUpstream" => true
    }
  end

  # The remote a first push goes to: the branch's pushRemote, the repository's
  # pushDefault, then the primary remote — as git's own settings name them.
  defp push_remote(cwd, branch),
    do: configured_push_remote(cwd, branch) || Git.primary_remote(cwd)

  # The push remote git's own settings name for `branch` (`branch.<name>.pushRemote`,
  # then `remote.pushDefault`), or nil when neither names a remote that exists.
  defp configured_push_remote(cwd, branch) do
    remotes = Git.remotes(cwd)

    configured =
      Enum.find_value(["branch.#{branch}.pushRemote", "remote.pushDefault"], fn key ->
        case Git.ok(cwd, ["config", "--get", key]) do
          {:ok, out} -> String.trim(out) |> then(&if(&1 == "", do: nil, else: &1))
          _ -> nil
        end
      end)

    if configured in remotes, do: configured
  end

  defp upstream_ref_exists?(cwd, %{remote: nil, ref: ref}),
    do: match?({:ok, _}, Git.ok(cwd, ["rev-parse", "--verify", "--quiet", "refs/heads/#{ref}"]))

  defp upstream_ref_exists?(cwd, %{ref: ref}),
    do: match?({:ok, _}, Git.ok(cwd, ["rev-parse", "--verify", "--quiet", "refs/remotes/#{ref}"]))

  # The open pull request for this branch, or a new one: on Forgejo and GitLab through
  # their APIs, anywhere else through `gh`. `pushed?` says this action's push step ran and
  # pushed, which is what makes a configured push remote the published one;
  # `republished?` that the push published a branch level with its upstream
  # (`republish_target/2`), whose open pull request may still be from where its
  # upstream lives. Below, `pushed?` is `:republished` for that push (truthy).
  defp pull_request(cwd, branch, pushed?, republished?) do
    pushed? = if pushed? and republished?, do: :republished, else: pushed?
    target = pr_target(cwd)

    case target do
      %{kind: "forgejo"} ->
        forgejo_pull_request(cwd, branch, target, pushed?)

      %{kind: "gitlab"} ->
        gitlab_merge_request(cwd, branch, target, pushed?)

      %{kind: kind} when kind not in ["unknown"] ->
        github_pull_request(cwd, branch, kind, target, pushed?)

      _ ->
        github_pull_request(cwd, branch, "github", target, pushed?)
    end
  end

  # Why no pull request is opened while the plugin of the host it would go to is off. A
  # host nothing tells the kind of is `gh`'s (`pull_request/4`).
  defp host_plugin_refusal(cwd) do
    with %{kind: kind} <- pr_target(cwd) do
      kind = if kind == "unknown", do: "github", else: kind
      PullRequests.host_plugin_refusal(kind, "a pull request cannot be created")
    end
  end

  # The repository pull requests are opened in (`PullRequests.parse_remote/1`, with the
  # remote's `:url`), or nil: on Forgejo the primary remote's, anywhere else the one `gh`
  # picks. In a fork's own checkout, `origin` is the fork and `gh` picks `upstream`
  # (upstream #35055).
  defp pr_target(cwd) do
    case target_at(cwd, Git.primary_remote(cwd)) do
      %{kind: "forgejo"} = target -> target
      %{} = target -> gh_base_repository(cwd, target)
      nil -> nil
    end
  end

  defp target_at(cwd, remote) do
    with true <- is_binary(remote),
         url when is_binary(url) <- Git.remote_url(cwd, remote),
         %{} = target <- PullRequests.parse_remote(url),
         do: Map.put(target, :url, url),
         else: (_ -> nil)
  end

  # `gh`'s base repository when it cannot ask: the one `gh repo set-default` marked, else
  # the first remote with `upstream`, `github` and `origin` ahead of the others.
  defp gh_base_repository(cwd, primary) do
    remotes =
      for name <- Enum.sort_by(Git.remotes(cwd), &gh_remote_rank/1),
          %{} = target <- [target_at(cwd, name)],
          target.host == primary.host,
          do: {name, target}

    Enum.find_value(remotes, &gh_default(cwd, &1)) ||
      case remotes do
        [{_name, target} | _] -> target
        [] -> primary
      end
  end

  defp gh_remote_rank(name),
    do: Enum.find_index(~w(upstream github origin), &(&1 == String.downcase(name))) || 3

  defp gh_default(cwd, {name, target}) do
    case Git.ok(cwd, ["config", "--get", "remote.#{name}.gh-resolved"]) do
      {:ok, mark} -> gh_marked(String.trim(mark), target)
      _ -> nil
    end
  end

  # The mark is `base` for the remote's own repository, or names another on its host.
  defp gh_marked("base", target), do: target

  defp gh_marked(mark, target) do
    if mark =~ ~r{^[^/\s]+/[^/\s]+$}, do: %{target | repository: mark}
  end

  # Whether the branch has commits the base of its pull request lacks.
  defp own_commits?(cwd, branch) do
    {_name, base} = pr_base(cwd, branch)

    case Git.ok(cwd, ~w(rev-list --count --end-of-options) ++ ["#{base_ref(cwd, base)}..HEAD"]) do
      {:ok, count} -> String.trim(count) != "0"
      _ -> false
    end
  end

  # A pull request from the base branch into itself cannot be opened, so it is refused
  # before the commit and the push that would land on the base. A fork's base branch is
  # another branch, and one with an open pull request into a third (a release) has that
  # one to show.
  defp refuse_base_branch!(cwd, branch, remote_name, push?) do
    {base, _qualified} = pr_base(cwd, branch)
    head = pr_head(cwd, branch)
    target = pr_target(cwd)

    if head == base and
         fork_at(
           cwd,
           remote_name || published_remote(cwd, branch, push?),
           target && target.repository
         ) == nil and
         not own_pull_request_open?(cwd, branch, head, target, push?),
       do: fail!("#{base} is the base branch. Work on another branch to open a pull request.")
  end

  defp own_pull_request_open?(cwd, branch, head, %{kind: "forgejo"} = target, push?),
    do: existing_forgejo_pull_request(cwd, branch, head, target, nil, push?) != []

  defp own_pull_request_open?(cwd, branch, head, %{kind: "gitlab"} = target, push?) do
    cwd
    |> gitlab_sources(branch, target, push?)
    |> Enum.any?(&match?({:ok, _ends, %{}}, gitlab_open(&1, target, head)))
  end

  defp own_pull_request_open?(cwd, _branch, head, target, _push?) do
    GitHub.asked(fn -> existing_github_pull_request(cwd, head, target_owners(target)) end) != nil
  end

  # For a lookup that a fork's branch of the same name must not answer.
  defp target_owners(nil), do: nil
  defp target_owners(%{repository: repository}), do: [repository |> String.split("/") |> hd()]

  # The user asked for this pull request: its reads and the create go through a pause.
  # `kind` is the remote's host, which decides the change request template the text follows;
  # a host `gh` is not known to serve (self-hosted) is treated as GitHub. `target` is
  # the base repository as the primary remote names it (or nil), against which a
  # fork the branch was published to is told apart.
  defp github_pull_request(cwd, branch, kind, target, pushed?),
    do: GitHub.asked(fn -> create_github_pull_request(cwd, branch, kind, target, pushed?) end)

  defp create_github_pull_request(cwd, branch, kind, target, pushed?) do
    HalC2.Executable.find(Application.get_env(:hal_c2, :gh_command, "gh")) ||
      fail!("Creating a PR needs the GitHub CLI (gh).")

    {base, base_qualified} = pr_base(cwd, branch)
    {head_branch, fork_owner} = github_head(cwd, branch, target, pushed?)
    lookup_owners = pr_lookup_owners(cwd, branch, fork_owner, pushed?)

    case existing_github_pull_request(cwd, head_branch, lookup_owners) do
      %{"url" => url} = pr ->
        %{
          "status" => "opened_existing",
          "url" => url,
          "number" => pr["number"],
          "baseBranch" => pr["baseRefName"],
          "headBranch" => pr["headRefName"],
          "title" => pr["title"]
        }

      _ ->
        %{"title" => title, "body" => body} =
          pr_content(cwd, base, base_qualified, branch, kind)

        head = if fork_owner, do: "#{fork_owner}:#{head_branch}", else: head_branch

        args = ["pr", "create", "--base", base, "--head", head, "--title", title]

        created =
          with_body_file(body, fn path ->
            GitHub.gh(cwd, args ++ ["--body-file", path], timeout: 120_000)
          end)

        case created do
          {:ok, out} ->
            found =
              case Regex.run(~r{https://\S+/pull/(\d+)}, out) do
                [url, number] ->
                  %{"url" => url, "number" => String.to_integer(number)}

                nil ->
                  owners = lookup_owners || target_owners(target)
                  existing_github_pull_request(cwd, head_branch, owners)
              end

            created(found, base, head_branch, title)

          {:error, {reason, detail}} ->
            case HostError.of_create_reason(reason) do
              %{} = host -> fail_host!(host)
              nil -> fail!("gh pr create failed: #{detail}")
            end
        end
    end
  end

  # The pull request the host has just opened. `found` is where, as the host's answer or
  # one look at its list says; nil when neither does, and it is reported as created
  # without a link: asking for it again could open a second one (upstream #23242).
  defp created(found, base, head_branch, title) do
    (found || %{})
    |> Map.take(["url", "number"])
    |> Map.merge(%{
      "status" => "created",
      "baseBranch" => base,
      "headBranch" => head_branch,
      "title" => title
    })
  end

  # Runs `fun` with a file that holds the written description, readable by its owner
  # alone, in a folder of the MC's scratch that is removed afterwards whatever happens.
  # sobelow_skip ["Traversal.FileModule"]
  defp with_body_file(body, fun) do
    Scratch.with_dir("pr-body", fn dir ->
      path = Path.join(dir, "body.md")
      Paths.create_private!(path)
      File.write!(path, body)
      fun.(path)
    end)
  rescue
    File.Error -> fail!("Failed to write pull request body temp file.")
  end

  # The head owners an existing pull request may be from, in the order to
  # take them: the fork owner's alone, or — for a branch whose repository
  # cannot be told apart (`published_repositories/3` names more than one) —
  # every candidate's owner. Nil keeps "the base repository's own branch".
  defp pr_lookup_owners(cwd, branch, fork_owner, pushed?) do
    case published_repositories(cwd, branch, pushed?) do
      [_one, _two | _] = repositories ->
        repositories
        |> Enum.map(&(String.split(&1, "/") |> hd()))
        |> Enum.uniq_by(&String.downcase/1)

      _ ->
        if fork_owner, do: [fork_owner]
    end
  end

  # The open pull request from `head_branch`, or nil. `gh pr list --head` takes
  # a branch name only (`<owner>:<branch>` is not supported there), so a list
  # for a fork's branch also holds same-named branches on the base repository
  # and other forks: for a fork, more are fetched and only a named owner's
  # is taken, the first owner that has one winning.
  defp existing_github_pull_request(cwd, head_branch, fork_owners) do
    limit = if fork_owners, do: "100", else: "1"

    args =
      ~w(pr list --state open --limit) ++
        [limit] ++
        ~w(--json number,title,url,baseRefName,headRefName,headRepositoryOwner --head) ++
        [head_branch]

    case gh_json(cwd, args) do
      prs when is_list(prs) ->
        case fork_owners do
          nil ->
            Enum.find(prs, &own_pull_request?(&1, nil))

          owners ->
            Enum.find_value(owners, fn owner ->
              Enum.find(prs, &own_pull_request?(&1, owner))
            end)
        end

      _ ->
        nil
    end
  end

  # Whether a listed pull request is the fork's: only one whose head owner
  # `gh` names as the fork's owner is (`gh` always returns the owner when
  # asked, so a reply naming none matches nothing).
  defp own_pull_request?(_pr, nil), do: true

  defp own_pull_request?(pr, fork_owner) do
    case get_in(pr, ["headRepositoryOwner", "login"]) do
      login when is_binary(login) -> String.downcase(login) == String.downcase(fork_owner)
      _ -> false
    end
  end

  # The branch the pull request is from, as its remote has it (`pr_head/2`),
  # and the owner of the fork it was published to — nil when that is the base
  # repository itself, as `forgejo_head/4` tells it.
  defp github_head(cwd, branch, target, pushed?) do
    fork = fork_repository(cwd, branch, target && target.repository, pushed?)
    {pr_head(cwd, branch), fork && fork |> String.split("/") |> hd()}
  end

  # The fork the branch was published to as `owner/name` (nil when that is the
  # base repository itself), read from the published remote's push URL: git
  # pushes to `pushurl` when one is set, whatever the fetch URL names.
  defp fork_repository(cwd, branch, base_repository, pushed?),
    do: fork_at(cwd, published_remote(cwd, branch, pushed?), base_repository)

  defp fork_at(cwd, remote, base_repository) do
    with true <- is_binary(remote),
         url when is_binary(url) <- push_url(cwd, remote),
         %{repository: repository} <- PullRequests.parse_remote(url),
         false <- same_repository?(repository, base_repository),
         [_owner, _name | _] <- String.split(repository, "/"),
         do: repository,
         else: (_ -> nil)
  end

  # The repositories the branch may already have a pull request from, in
  # the order to look in: where it was published (the published remote's
  # push URL, as `fork_repository/4` reads it), plus — when no push ran
  # and that remote fetches from a different repository than it pushes
  # to (`pushurl`) — the fetch repository. A push through `pushurl` and
  # a fetch update the same remote-tracking ref, so git's refs cannot
  # tell which repository an in-sync branch lives on; looking under
  # both finds its open pull request either way. Creating still uses
  # the push repository, as `fork_repository/4` tells it.
  # A republished branch (`pull_request/4`) was level with its upstream, so
  # its upstream's repository is a candidate after the push repository.
  defp published_repositories(cwd, branch, :republished) do
    {push_url, _fetch_url} = published_urls(cwd, branch, true) || {nil, nil}
    upstream = Git.upstream(cwd, branch)
    fetch_url = upstream && upstream.remote && Git.remote_url(cwd, upstream.remote)

    [repository_at(push_url), repository_at(fetch_url)]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(&String.downcase/1)
  end

  defp published_repositories(cwd, branch, pushed?) do
    case published_urls(cwd, branch, pushed?) do
      {push_url, fetch_url} -> repositories_at(push_url, fetch_url, pushed?)
      nil -> []
    end
  end

  # The published remote's push and fetch URLs, or nil when the branch has none.
  defp published_urls(cwd, branch, pushed?) do
    case published_remote(cwd, branch, pushed?) do
      remote when is_binary(remote) -> {push_url(cwd, remote), Git.remote_url(cwd, remote)}
      _ -> nil
    end
  end

  defp repositories_at(push_url, fetch_url, pushed?) do
    push = repository_at(push_url)
    fetch = repository_at(fetch_url)

    if !pushed? && push && fetch && !same_repository?(push, fetch),
      do: [push, fetch],
      else: Enum.reject([push], &is_nil/1)
  end

  # Whether the repository at `url` has `refs/heads/<name>`: `{:present, sha}`,
  # `:absent`, or `:unknown` when it did not answer. Git stops what it
  # started (ssh, credential helpers) if the action dies mid-probe, and
  # never prompts.
  defp remote_holds?(cwd, url, name) do
    case Git.run(cwd, ["ls-remote", "--exit-code", "--heads", "--", url, "refs/heads/#{name}"],
           timeout: 20_000,
           max_bytes: 64 * 1024,
           env: [{"GIT_TERMINAL_PROMPT", "0"}],
           stop_children: {__MODULE__, :ls_remote, cwd}
         ) do
      {:ok, %{status: 0, out: out}} -> {:present, out |> String.split() |> hd()}
      {:ok, %{status: 2}} -> :absent
      _ -> :unknown
    end
  end

  defp repository_at(url) when is_binary(url) do
    case PullRequests.parse_remote(url) do
      %{repository: repository} -> repository
      _ -> nil
    end
  end

  defp repository_at(_url), do: nil

  # Read from config, as `Git.remote_url/2` reads the fetch URL: `git remote
  # get-url --push` would first expand the checkout's `insteadOf` rewrites,
  # which name transport aliases (or local paths), not the repository.
  defp push_url(cwd, remote) do
    case Git.ok(cwd, ["config", "--get", "remote.#{remote}.pushurl"]) do
      {:ok, url} -> String.trim(url)
      _ -> Git.remote_url(cwd, remote)
    end
  end

  defp same_repository?(_repository, nil), do: false

  defp same_repository?(repository, base),
    do: String.downcase(repository) == String.downcase(base)

  # The remote the branch was published to, following `push/2`'s arms: an
  # alias is pushed to its upstream's remote by name, but every other push
  # honours the branch's push remote settings first — a same-named upstream
  # included, since a plain `git push` sends it to `pushRemote`. A configured
  # push remote is only the published one when the push ran (this action's,
  # or an earlier one the remote-tracking ref still shows): when publication
  # was skipped, the branch lives where its upstream says, however its push
  # settings are aimed.
  defp published_remote(cwd, branch, pushed?) do
    case Git.upstream(cwd, branch) do
      %{remote: remote} = upstream when is_binary(remote) ->
        name = upstream_branch_name(upstream)

        cond do
          name != branch and Git.same_branch?(cwd, branch, name) ->
            remote

          configured = configured_push_remote(cwd, branch) ->
            if pushed? || remote_branch?(cwd, configured, branch),
              do: configured,
              else: remote

          true ->
            remote
        end

      _ ->
        configured_push_remote(cwd, branch)
    end
  end

  # Whether `remote` is known to hold `branch` (under the name publishing
  # gives it there), from its remote-tracking ref.
  defp remote_branch?(cwd, remote, branch) do
    name = String.replace_prefix(branch, "#{remote}/", "")

    match?(
      {:ok, _},
      Git.ok(cwd, ["rev-parse", "--verify", "--quiet", "refs/remotes/#{remote}/#{name}"])
    )
  end

  # As the Forgejo provider's `createChangeRequest`: in the repository the primary
  # remote names, from `owner:branch` when the branch is pushed to a fork of it.
  defp forgejo_pull_request(cwd, branch, target, pushed?) do
    {base, base_qualified} = pr_base(cwd, branch)
    {head_branch, fork} = forgejo_head(cwd, branch, target, pushed?)
    owner = fork && fork |> String.split("/") |> hd()

    case existing_forgejo_pull_request(cwd, branch, head_branch, target, fork, pushed?) do
      [pr | _] ->
        %{
          "status" => "opened_existing",
          "url" => pr["url"],
          "number" => pr["number"],
          "baseBranch" => pr["baseRef"],
          "headBranch" => pr["headRef"],
          "title" => pr["title"]
        }

      [] ->
        %{"title" => title, "body" => body} =
          pr_content(cwd, base, base_qualified, branch, target.kind)

        request = %{
          "base" => base,
          "head" => if(owner, do: "#{owner}:#{head_branch}", else: head_branch),
          "title" => title,
          "body" => body
        }

        path = "repos/#{Forgejo.encode_repository(target.repository)}/pulls"

        case Forgejo.api(cwd, [repository: target.repository, remote_url: target.url], path,
               method: "POST",
               body: request
             ) do
          {:ok, out, _} ->
            found =
              case JSON.decode(out) do
                {:ok, %{"number" => number, "html_url" => url}} ->
                  %{"url" => url, "number" => number}

                _ ->
                  cwd
                  |> existing_forgejo_pull_request(branch, head_branch, target, fork, pushed?)
                  |> List.first()
              end

            created(found, base, head_branch, title)

          {:error, {_reason, detail}} ->
            fail!("Forgejo could not create the PR: #{detail}")
        end
    end
  end

  # Only a pull request from this branch's own repository is its pull
  # request: a fork can hold a branch of the same name. Where that
  # repository cannot be told apart (`published_repositories/3`), each
  # candidate is looked in, the push repository first.
  defp existing_forgejo_pull_request(cwd, branch, head_branch, target, fork, pushed?) do
    repositories =
      case published_repositories(cwd, branch, pushed?) do
        [_one, _two | _] = repositories -> repositories
        _ -> [fork || target.repository]
      end

    Enum.find_value(repositories, [], fn repository ->
      case ChangeRequests.forgejo_list(cwd, target, head_branch,
             state: "open",
             limit: 1,
             head_repository: repository
           ) do
        [] -> nil
        pulls -> pulls
      end
    end)
  end

  # The branch's open merge request, from any project it may be published in, or a new one
  # from the project it was pushed to (`MergeRequests`).
  defp gitlab_merge_request(cwd, branch, target, pushed?) do
    head = pr_head(cwd, branch)
    [{project, ends, _} | _] = looked = gitlab_looked(cwd, branch, head, target, pushed?)

    case Enum.find_value(looked, fn {_project, _ends, mr} -> mr end) do
      %{} = mr ->
        %{
          "status" => "opened_existing",
          "url" => mr["web_url"],
          "number" => mr["iid"],
          "baseBranch" => mr["target_branch"],
          "headBranch" => mr["source_branch"],
          "title" => mr["title"]
        }

      nil ->
        {base, base_qualified} = pr_base(cwd, branch)

        %{"title" => title, "body" => body} =
          pr_content(cwd, base, base_qualified, branch, target.kind)

        attrs = %{source_branch: head, target_branch: base, title: title, description: body}

        case MergeRequests.create(project, ends, attrs) do
          {:ok, answer} ->
            found = gitlab_found(answer) || gitlab_found(MergeRequests.open(project, ends, head))
            created(found, base, head, title)

          error ->
            fail_merge_request!(error)
        end
    end
  end

  # Every project looked in before anything is opened: one that cannot say whether it has
  # the merge request fails the action, or a second one could be opened.
  defp gitlab_looked(cwd, branch, head, target, pushed?) do
    for project <- gitlab_sources(cwd, branch, target, pushed?) do
      case gitlab_open(project, target, head) do
        {:ok, ends, mr} -> {project, ends, mr}
        error -> fail_merge_request!(error)
      end
    end
  end

  defp gitlab_open(project, target, head) do
    with {:ok, ends} <- MergeRequests.ends(project, target.repository),
         {:ok, mr} <- MergeRequests.open(project, ends, head),
         do: {:ok, ends, mr}
  end

  defp gitlab_sources(cwd, branch, target, pushed?) do
    repositories =
      case published_repositories(cwd, branch, pushed?) do
        [] -> [target.repository]
        repositories -> repositories
      end

    for repository <- repositories,
        do: %{root: cwd, host: target.host, repository: repository}
  end

  defp gitlab_found({:ok, mr}), do: gitlab_found(mr)
  defp gitlab_found(%{"iid" => number, "web_url" => url}), do: %{"url" => url, "number" => number}
  defp gitlab_found(_), do: nil

  defp fail_merge_request!({:error, {reason, detail}}) do
    case HostError.of_create_reason(reason) do
      %{} = host -> fail_host!(host)
      nil -> fail!("GitLab could not create the MR: #{detail}")
    end
  end

  # The branch the pull request is from, as its remote has it (`pr_head/2`),
  # and the fork it was published to as `owner/name` (nil when that is the
  # target repository itself) — as `github_head/4` tells them, from where the
  # branch was published (`published_remote/3`, `push_url/2`), not from the
  # upstream it tracks.
  defp forgejo_head(cwd, branch, target, pushed?),
    do: {pr_head(cwd, branch), fork_repository(cwd, branch, target.repository, pushed?)}

  # The branch name the pull request is from, as the remote has it: a local
  # alias of its upstream ("upstream/effect-atom" tracking "origin/effect-atom")
  # is published under the upstream's name, so that is its head. A branch cut
  # from another keeps its own name (its upstream is its base, not itself).
  defp pr_head(cwd, branch) do
    case Git.upstream(cwd, branch) do
      %{remote: remote} = upstream when is_binary(remote) ->
        name = upstream_branch_name(upstream)
        if Git.same_branch?(cwd, branch, name), do: name, else: branch

      _ ->
        branch
    end
  end

  # The base twice: as the host names it (its branch name, without the local
  # remote it was read from, which need not be the primary one) for `--base`,
  # and qualified with that remote for local git work, or the primary
  # remote's branch of the same name would be compared against instead.
  # The repository's default branch has no other to merge into, so its base is itself.
  defp pr_base(cwd, branch) do
    base = Git.base_branch(cwd, branch) || default_base(cwd, branch)

    name =
      Enum.find_value(Git.remotes(cwd), base, fn remote ->
        case String.replace_prefix(base, "#{remote}/", "") do
          ^base -> nil
          stripped -> stripped
        end
      end)

    {name, base}
  end

  defp default_base(cwd, branch) do
    Vcs.local_status(cwd)["defaultRefName"] ||
      if(Vcs.default_ref?(branch, nil), do: branch, else: "main")
  end

  # The title and body the text generator writes for the branch's commits
  # since `base`, compared against its qualified ref.
  defp pr_content(cwd, base, base_qualified, branch, kind) do
    base_ref = base_ref(cwd, base_qualified)
    range = "#{base_ref}...HEAD"

    # A user's `log.showSignature` would put gpg's lines among the commits.
    {:ok, commits} =
      Git.ok(
        cwd,
        ~w(log --oneline --no-decorate --no-show-signature --end-of-options) ++
          ["#{base_ref}..HEAD"]
      )

    scope = Workspace.own_scope(cwd).all

    {:ok, %{out: stat}} =
      Git.run(cwd, @whole_diff ++ ["--stat", "--end-of-options", range, "--" | scope],
        max_bytes: 100_000
      )

    {:ok, %{out: patch}} =
      Git.run(
        cwd,
        @whole_diff ++
          ~w(--no-ext-diff --no-textconv --patch --minimal --end-of-options) ++
          [range, "--" | scope],
        max_bytes: 200_000
      )

    case TextGeneration.pr_content(cwd, base, branch, commits, stat, patch,
           policy: Style.policy(cwd),
           template: Style.pr_template(cwd, base_ref, kind),
           thread_history: thread_history(Process.get(:git_action_thread))
         ) do
      {:ok, content} -> content
      {:error, reason} -> fail!("Could not write the PR description: #{reason}")
    end
  end

  # What the thread the action ran beside did, so the description can say which checks it
  # ran, including in the turn that is running it. The thread's runs that were rolled back are not part of it. A thread this MC does
  # not hold gives nothing. What a message's references captured (a terminal's output, a
  # review comment) is left out: the description is published, and that is not the
  # thread's work. A `/clear` cleared the agent's conversation, not the work before it.
  defp thread_history(thread_id) when is_binary(thread_id) do
    HalC2.Streams.read(
      thread_id,
      &HalC2.Orchestration.Handoff.transcript(&1, 1_000_000, 0, @thread_history_chars,
        running: true,
        captured: false,
        cleared: true
      )
    )
  end

  defp thread_history(_thread_id), do: nil

  defp base_ref(cwd, base) do
    remote = Git.primary_remote(cwd)

    if remote &&
         match?(
           {:ok, _},
           Git.ok(cwd, [
             "rev-parse",
             "--verify",
             "--quiet",
             "--end-of-options",
             "#{remote}/#{base}"
           ])
         ),
       do: "#{remote}/#{base}",
       else: base
  end

  defp gh_json(cwd, args) do
    case GitHub.gh(cwd, args) do
      {:ok, out} -> JSON.decode!(out)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # --- toast ----------------------------------------------------------------------

  defp toast(cwd, result, input) do
    %{"commit" => commit, "push" => push, "pr" => pr, "action" => action} = result
    default? = Vcs.local_status(cwd)["isDefaultRef"]
    sha = commit["commitSha"] && String.slice(commit["commitSha"], 0, 7)

    {title, description} =
      cond do
        pr["status"] in ["created", "opened_existing"] ->
          verb = if pr["status"] == "created", do: "Created", else: "Opened"
          number = if pr["number"], do: " #{Links.sigil(pr)}#{pr["number"]}"
          {"#{verb} PR#{number}", pr["title"]}

        push["status"] == "pushed" ->
          target = push["upstreamBranch"] || push["branch"]
          {"Pushed#{if sha, do: " #{sha}"}#{if target, do: " to #{target}"}", commit["subject"]}

        commit["status"] == "created" ->
          {if(sha, do: "Committed #{sha}", else: "Committed changes"), commit["subject"]}

        true ->
          {"Done", nil}
      end

    cta =
      cond do
        action == "commit" and commit["status"] == "created" and not behind_upstream?(cwd) ->
          %{"kind" => "run_action", "label" => "Push", "action" => %{"kind" => "push"}}

        pr["url"] ->
          %{"kind" => "open_pr", "label" => "View PR", "url" => pr["url"]}

        action in ~w(push commit_push) and push["status"] == "pushed" and not default? ->
          %{"kind" => "run_action", "label" => "Create PR", "action" => %{"kind" => "create_pr"}}

        true ->
          %{"kind" => "none"}
      end

    %{"title" => title, "cta" => cta}
    |> then(&if(description, do: Map.put(&1, "description", truncate(description)), else: &1))
    |> Map.merge(left_out(cwd, commit, input, description), fn _, text, note -> text <> note end)
  end

  # A commit of everything that left folders out as another MC's says which: a marker
  # someone else put there is all that told them from the user's files.
  defp left_out(cwd, %{"status" => "created"}, input, description) do
    with true <- input["filePaths"] in [nil, []],
         [_ | _] = homes <- Workspace.other_homes(cwd) do
      {named, more} = Enum.split(homes, 3)
      named = Enum.map_join(named, ", ", &Workspace.OtherHomes.named/1)
      more = if more != [], do: " and #{length(more)} more"
      note = "Left out as another MC's: #{named}#{more}."
      %{"description" => if(description, do: "\n" <> note, else: note)}
    else
      _ -> %{}
    end
  end

  defp left_out(_cwd, _commit, _input, _description), do: %{}

  # A push from behind its upstream cannot fast-forward, so the commit's result offers none.
  defp behind_upstream?(cwd), do: ((Vcs.remote_status(cwd) || %{})["behindCount"] || 0) > 0

  defp truncate(text) when byte_size(text) <= 72, do: text
  defp truncate(text), do: String.slice(text, 0, 69) |> String.trim_trailing() |> Kernel.<>("...")

  # --- helpers --------------------------------------------------------------------

  @doc "A branch name from free text, under `feature/` unless it names a namespace."
  def feature_branch_name(raw), do: TextGeneration.namespaced_branch(raw)

  # A name no branch has, and no branch sits on the path of: a branch `fix` blocks every
  # `fix/…`, so the namespace becomes `fix-2/…` (the next number that is free).
  defp unique_branch(existing, name) do
    taken? = &(MapSet.member?(existing, &1) or Git.branch_path_taken_by?(existing, &1))

    segments = String.split(name, "/")

    blocker =
      Enum.find(
        for(n <- 1..(length(segments) - 1)//1, do: segments |> Enum.take(n) |> Enum.join("/")),
        &MapSet.member?(existing, &1)
      )

    name =
      if blocker do
        rest = String.replace_prefix(name, blocker, "")

        Enum.find_value(Stream.iterate(2, &(&1 + 1)), fn n ->
          candidate = "#{blocker}-#{n}" <> rest
          not Git.branch_path_taken_by?(existing, candidate) && candidate
        end)
      else
        name
      end

    if taken?.(name),
      do:
        Enum.find_value(
          Stream.iterate(2, &(&1 + 1)),
          &(not taken?.("#{name}-#{&1}") && "#{name}-#{&1}")
        ),
      else: name
  end

  defp git!(cwd, args, opts \\ []) do
    case Git.run(cwd, args, [max_bytes: 256 * 1024] ++ opts) do
      {:ok, %{status: 0}} -> :ok
      {:ok, %{err: err}} -> fail!("git #{hd(args)} failed: #{last_lines(err)}")
      {:error, reason} -> fail!("git #{hd(args)} failed: #{reason}")
    end
  end

  defp push!(cwd, args, remote) do
    case Git.run(cwd, args, max_bytes: 256 * 1024, timeout: hook_timeout()) do
      {:ok, %{status: 0}} ->
        :ok

      {:ok, %{err: err}} ->
        {hint, cta} = push_refusal(err, remote_repository(cwd, remote))

        # A named refusal (the workflow scope cases above) keeps its hint; the host
        # refusing the sign-in, a rate limit or a missing request is named for what it
        # is; a plain rejection is said in fixed words, quoting none of the remote's
        # output.
        case {hint, HostError.classify(err), push_rejection(err)} do
          {"", %{} = host, _} -> fail_host!(host)
          {"", nil, message} when is_binary(message) -> fail!(message)
          _ -> fail!("git push failed: #{last_lines(err)}#{hint}", cta)
        end

      {:error, reason} ->
        fail!("git push failed: #{reason}")
    end
  end

  # The GitHub `owner/name` the remote pushes to, or nil.
  defp remote_repository(cwd, remote) do
    with {:ok, url} <- Git.ok(cwd, ["remote", "get-url", "--push", "--", remote]),
         %{kind: "github", repository: repository} <- HalC2.PullRequests.parse_remote(url),
         do: repository,
         else: (_ -> nil)
  end

  # What to say and offer (`GitActionFailureCta`, or nil) when GitHub refuses a push
  # changing a workflow, from git's stderr and the GitHub repository pushed to (nil when
  # it is not one); `{"", nil}` for any other refusal.
  #
  # The credential lacks the `workflow` scope: the GitHub CLI's sign-in when it was made
  # for SSH (see `HalC2.Git.use_gh_for_github/0`), which `gh auth refresh` widens, or a
  # token of the user's own, which it cannot. A GitHub App's token lacks the Workflows
  # permission instead, which no sign-in here changes: the App's installation has to
  # grant it, from the repository's GitHub Apps settings (which list the installations
  # whether a user or an organization owns it), or the user's own when the repository
  # is not known.
  defp push_refusal(err, repository) do
    cond do
      err =~ ~r/without `workflow` scope/ ->
        {" GitHub refused it because it changes a workflow file and the sign-in that " <>
           "pushed lacks the workflow scope. If this machine pushes with the GitHub " <>
           "CLI's sign-in, run `gh auth refresh -s workflow` here, then try again; a " <>
           "token of your own needs the workflow scope.",
         %{
           "kind" => "copy_command",
           "label" => "Copy command",
           "command" => "gh auth refresh -s workflow"
         }}

      err =~ ~r/without `workflows` permission/ ->
        {" GitHub refused it because it changes a workflow file and the GitHub App " <>
           "whose token pushed lacks the Workflows permission. Grant the App read and " <>
           "write access to Workflows in its installation settings, then try again.",
         %{
           "kind" => "open_url",
           "label" => "Grant Workflows permission",
           "url" =>
             if(repository,
               do: "https://github.com/#{repository}/settings/installations",
               else: "https://github.com/settings/installations"
             )
         }}

      true ->
        {"", nil}
    end
  end

  # Why the remote turned a push away, from git's own rejection lines, said in
  # fixed words: a hook's or the server's own output is never quoted. Only git's
  # per-ref status line is read ("! [rejected] a -> a (fetch first)"): its words are
  # not translated, unlike the hints and errors around it, so a git speaking another
  # language is understood too. "fetch first" is a non-fast-forward the checkout
  # has not fetched yet.
  defp push_rejection(err) do
    cond do
      err =~ ~r/\[rejected\].*\((non-fast-forward|fetch first)\)/ ->
        "The remote has commits this branch doesn't have. Pull or rebase, then push again."

      err =~ "[remote rejected]" ->
        "The remote rejected the push. Push this branch from a terminal to see the server's message."

      true ->
        nil
    end
  end

  defp last_lines(text),
    do: text |> String.trim() |> String.split("\n") |> Enum.take(-3) |> Enum.join(" ")

  defp blank?(nil), do: true
  defp blank?(text), do: String.trim(text) == ""
end
