defmodule HalC2.CodexRollbackPropTest do
  @moduledoc """
  A state machine over which native thread one Codex thread (`HalC2.Codex.ThreadRuntime`)
  goes on in, on the fake app-server in `test/support/fake_codex.py` with its sessions
  on: turns Codex answers ("where are we", which says the native thread the turn ran in
  and whether it was handed the conversation), turns that start a fresh session, as a
  scheduled task's may, which go on in a new native thread, rewinds to the end of a kept
  turn (`checkpoint.rollback`, `HalC2.Orchestration.Rollback`), and Codex losing an older
  native thread (its rollout archived or deleted).

  The promise (#3415): a rewind goes back to the native thread the turn ran in, resuming
  it when the thread has gone on in another since, and drops only that native thread's
  own later turns, cutting before the first of them; the next turn goes on there without
  being handed the conversation. A native thread Codex no longer has gives way to a new
  conversation, which the next turn hands the thread. Each turn records the native
  thread it ran in.

  A rewind asked to restore the files while git cannot save them first (#3181) changes
  nothing: not the files, git's refs, the thread or Codex. The conversation alone rewinds
  in that state as in any other.

  A rewind whose last step, recording it, fails (#3738) is finished once: the store refuses
  the record (`unrecorded/2`), or the MC's effects stop (`cut/3`) before the rewind's first
  step, while Codex is asked, or before the record, and start again; the user edits the
  files meanwhile. The thread's next message or rewind, or the next start, records what
  Codex did without asking it again; where nobody can know, the thread says so and stays as
  it was. No edit is lost, and git keeps the files the rewind replaced until it is settled.

  The fake keeps a rollout for each thread it starts, and none for the copy a rewind
  makes, which it names `native-thread-1-before-<turn>`: once the thread goes on
  elsewhere, Codex no longer has that copy.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.Effects
  alias HalC2.Test.Machines

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "codex-rollback-thread"
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @wait_ms 15_000
  @env ~w(CODEX_HOME FAKE_SESSIONS FAKE_CODEX_LOG FAKE_CODEX_PROCESS_TURN_IDS
          FAKE_CODEX_HOLD_REVERT)
  @copy "native-thread-1-before-"
  @undo "refs/hal-c2/orchestration-v2/rewind-undo"
  @notes "the user's notes\n"

  setup_all do
    HalC2.Prop.trap_real_clis(codex_command: ["python3", "-u", @fake_codex])
  end

  property "a Codex rewind goes on in the native thread its turn ran in",
    numtests: HalC2.Prop.numtests(60),
    max_size: 14 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            saved = Map.new(@env, &{&1, System.get_env(&1)})
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            for {name, value} <- saved,
                do: if(value, do: System.put_env(name, value), else: System.delete_env(name))

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp start do
    home = HalC2.Prop.scratch_home("codex-rollback")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    File.mkdir_p!(Path.join(home, "codex"))
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])
    System.put_env("CODEX_HOME", Path.join(home, "codex"))
    System.put_env("FAKE_SESSIONS", "1")
    # Codex's turn ids never repeat, a new app-server's (a fresh session's) included.
    System.put_env("FAKE_CODEX_PROCESS_TURN_IDS", "1")
    System.put_env("FAKE_CODEX_LOG", Path.join(home, "codex-requests.log"))
    Process.put(:log, Path.join(home, "codex-requests.log"))
    Process.put(:work, work)
    hold = Path.join(home, "hold")
    File.mkdir_p!(hold)
    System.put_env("FAKE_CODEX_HOLD_REVERT", hold)
    Process.put(:hold, hold)
    HalC2.Prop.put_env(:effect_retry_ms, 0)

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      Effects,
      HalC2.Orchestration.TurnWatch,
      HalC2.Mcp,
      {Registry, keys: :unique, name: HalC2.Codex.Registry},
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Claude.Registry},
        id: :claude_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Acp.Registry},
        id: :acp_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Pi.Registry},
        id: :pi_registry
      ),
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
      HalC2.Settings
    ])

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Codex",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })
  end

  # --- model ---------------------------------------------------------------------

  # turns: the kept turns, newest first, each as its command saw it (its native thread
  #   and turn, and its run's ordinal); current: the native thread the next turn goes on
  #   in, as an expression over what the commands saw (`current/1`; nil: a new one);
  #   seen: every native thread a turn ran in so far; older: the kept turns from before
  #   the last fresh session, which ran in another native thread; lost: turns whose
  #   native thread Codex lost; n: a counter.
  # And for a rewind whose last step fails: left: nil, or whether the rewind Codex made and
  #   the thread does not show yet restored the files; hidden: the turns the thread still
  #   shows then; same: the turns known to have run in the current native thread, one the
  #   fake keeps a rollout for, newest first; cold: whether Codex restarted since it last
  #   opened a thread; edit: the command that last edited the files; notices: how many the
  #   thread shows.
  def initial_state,
    do: %{
      turns: [],
      current: nil,
      seen: [],
      older: [],
      lost: [],
      n: 1,
      left: nil,
      hidden: [],
      same: [],
      cold: false,
      edit: nil,
      notices: 0
    }

  def command(state) do
    frequency(
      [
        {3, {:call, __MODULE__, :answer, [state.n]}},
        {if(state.turns == [], do: 1, else: 2), {:call, __MODULE__, :fresh, [state.n]}}
      ] ++
        if(state.turns == [],
          do: [],
          else: [
            {4, {:call, __MODULE__, :rewind, [rewind_to(state), saveable(state)]}},
            {2, {:call, __MODULE__, :refused, [rewind_to(state), unsaveable(state)]}},
            {3, {:call, __MODULE__, :unrecorded, [rewind_to(state), boolean()]}},
            {2, {:call, __MODULE__, :cut, [rewind_to(state), boolean(), :before]}},
            {if(state.left == nil, do: 1, else: 4), {:call, __MODULE__, :restart, [boolean()]}}
          ]
        ) ++
        if(state.turns == [] or state.left != nil,
          do: [],
          else: [{2, {:call, __MODULE__, :cut, [rewind_to(state), boolean(), :noted]}}]
        ) ++
        if(length(state.same) < 2,
          do: [],
          else: [{3, {:call, __MODULE__, :cut, [oneof(tl(state.same)), boolean(), :asked]}}]
        ) ++
        if(state.older == [],
          do: [],
          else: [{2, {:call, __MODULE__, :forget, [oneof(state.older)]}}]
        )
    )
  end

  # Why git cannot save the files as they are: more repositories with no commit in the
  # worktree than a capture looks through, or a file where the snapshot's ref needs a
  # folder (one no unsettled rewind has a snapshot in). Neither depends on who runs the MC.
  defp unsaveable(%{left: nil}), do: oneof([:nested, :ref])
  defp unsaveable(_state), do: :nested
  defp saveable(state), do: frequency([{3, :saveable}, {1, unsaveable(state)}])

  # Mostly when it matters: to a turn from before the last fresh session, above all one
  # whose native thread Codex lost.
  defp rewind_to(state) do
    lost = Enum.filter(state.lost, &(&1 in state.turns))

    frequency(
      [{1, oneof(state.turns)}] ++
        if(state.older == [], do: [], else: [{2, oneof(state.older)}]) ++
        if(lost == [], do: [], else: [{3, oneof(lost)}])
    )
  end

  # Shrinking must not leave a rewind to a turn no longer kept.
  def precondition(state, {:call, _, kind, [turn, files]}) when kind in [:rewind, :refused],
    do: turn in state.turns and (state.left == nil or files != :ref)

  def precondition(state, {:call, _, :unrecorded, [turn, _]}), do: turn in state.turns
  def precondition(state, {:call, _, :cut, [turn, _, :before]}), do: turn in state.turns

  def precondition(state, {:call, _, :cut, [turn, _, :noted]}),
    do: turn in state.turns and state.left == nil

  def precondition(state, {:call, _, :cut, [turn, _, :asked]}),
    do: turn in Enum.drop(state.same, 1)

  def precondition(_state, {:call, _, :restart, _}), do: true
  def precondition(state, {:call, _, :forget, [turn]}), do: turn in state.older
  def precondition(state, {:call, _, _, [n]}), do: n == state.n

  def next_state(state, seen, {:call, _, kind, [_n]}) when kind in [:answer, :fresh] do
    state = settled(state)

    same =
      cond do
        kind == :fresh or state.turns == [] -> [seen]
        state.same == [] -> []
        true -> [seen | state.same]
      end

    %{
      state
      | turns: [seen | state.turns],
        current: {:ran, seen},
        seen: [seen | state.seen],
        older: if(kind == :fresh, do: state.turns, else: state.older),
        same: same,
        cold: false,
        n: state.n + 1
    }
  end

  def next_state(state, _seen, {:call, _, :refused, _}), do: settled(state)

  def next_state(state, _seen, {:call, _, :rewind, [turn, _]}),
    do: state |> settled() |> rewound(turn)

  def next_state(state, _seen, {:call, _, :restart, [taken]}),
    do: if(taken, do: settled(state), else: state)

  def next_state(state, _seen, {:call, _, :forget, [turn]}),
    do: %{state | lost: [turn | state.lost]}

  # The rewind before it, still to record, is as far as this one gets.
  def next_state(%{left: left} = state, seen, {:call, _, :unrecorded, _}) when left != nil,
    do: %{state | edit: seen}

  def next_state(state, seen, {:call, _, :unrecorded, [turn, restore]}) do
    later = later(state, turn)
    %{rewound(state, turn) | left: restore, hidden: later, edit: seen}
  end

  # One that restores files and left no note is not run again, but told of.
  def next_state(state, seen, {:call, _, :cut, [_turn, true, point]}) when point != :noted do
    state = settled(state)

    %{
      state
      | edit: seen,
        notices: state.notices + 1,
        cold: state.cold or point == :asked
    }
  end

  def next_state(state, seen, {:call, _, :cut, [turn, _, _]}),
    do: %{(state |> settled() |> rewound(turn)) | edit: seen}

  defp settled(state), do: %{state | left: nil, hidden: []}
  defp later(state, turn), do: Enum.take_while(state.turns, &(&1 != turn))

  defp rewound(state, turn) do
    kept = Enum.drop_while(state.turns, &(&1 != turn))

    %{
      state
      | turns: kept,
        current: {:rewound, turn, Enum.reverse(later(state, turn)), state.current, state.lost},
        older: Enum.filter(state.older, &(&1 in kept)),
        same: [],
        cold: false
    }
  end

  # Besides what each command promises, the thread shows the turns it kept (and, until a
  # rewind is recorded, those it will hide), the files hold the user's last edit, and git
  # keeps the files a rewind replaced for as long as it is unsettled.
  def postcondition(state, {:call, _, kind, _} = call, seen) do
    next = next_state(state, seen, call)

    held?(state, call, seen) and
      (kind == :forget or
         (seen.now.shown == Enum.sort(Enum.map(next.hidden ++ next.turns, & &1.ordinal)) and
            seen.now.edit == (next.edit && next.edit.edited) and
            seen.now.saved == if(next.left, do: [@notes], else: []) and
            length(seen.now.notices) == next.notices))
  end

  defp held?(_state, {:call, _, :forget, _}, seen), do: seen == :ok

  defp held?(state, {:call, _, :answer, _}, seen) do
    ran?(seen) and
      case current(state.current) do
        nil -> new?(state, seen) and seen.history == (state.turns != [])
        thread -> seen.thread == thread and not seen.history
      end
  end

  # A fresh session goes on in a new native thread, handed nothing.
  defp held?(state, {:call, _, :fresh, _}, seen),
    do: ran?(seen) and new?(state, seen) and not seen.history

  # An earlier rewind is finished first, which is all that changes then.
  defp held?(state, {:call, _, :refused, _}, seen) do
    match?({:error, "The files were not restored: " <> _}, seen.reply) and seen.calls == [] and
      seen.changed -- if(state.left == nil, do: [], else: [:refs, :thread]) == []
  end

  defp held?(state, {:call, _, :rewind, [turn, _]} = call, seen) do
    match?({:ok, _}, seen.reply) and seen.calls == calls(state, turn) and
      seen.recorded == current(next_state(state, seen, call).current)
  end

  # The thread is as it was, and Codex asked once, or not at all while an earlier rewind
  # is still to be recorded.
  defp held?(state, {:call, _, :unrecorded, [turn, restore]}, seen) do
    {:error, message} = seen.reply
    files? = if state.left == nil, do: restore, else: state.left

    seen.calls == if(state.left == nil, do: calls(state, turn), else: []) and
      seen.recorded == seen.before and message =~ "could not be recorded: the disk is full" and
      message =~ "git restore --source=" == files?
  end

  defp held?(_state, {:call, _, :restart, _}, seen), do: seen.calls == []

  defp held?(state, {:call, _, :cut, [turn, restore, point]} = call, seen) do
    calls = calls(state, turn)
    notice = List.last(seen.now.notices)

    case {point, restore} do
      {:before, true} ->
        seen.calls == [] and notice =~ "Nothing was changed"

      {:asked, true} ->
        seen.calls == calls and notice =~ "cannot tell whether the agent's conversation" and
          seen.offered == [@notes]

      # The conversation alone is rewound again, which cutting before a turn allows.
      {:asked, false} ->
        seen.calls == calls ++ calls(%{state | cold: true}, turn)

      _ ->
        seen.calls == calls
    end and
      ((restore and point != :noted) or
         seen.recorded == current(next_state(state, seen, call).current))
  end

  # What a rewind to `turn` asks of Codex.
  defp calls(state, turn) do
    current = current(state.current)
    own = state |> later(turn) |> Enum.reverse() |> Enum.filter(&(&1.thread == turn.thread))

    cut =
      case own do
        [] -> []
        [first | _] -> [{"thread/revert", turn.thread, first.turn}]
      end

    cond do
      turn.thread == current and (cut == [] or not state.cold) ->
        cut

      gone?(turn.thread, state.lost) ->
        [{"thread/resume", turn.thread, nil}, {"thread/start", nil, nil}]

      true ->
        [{"thread/resume", turn.thread, nil} | cut]
    end
  end

  # Where the next turn goes on, from what the commands saw: where the last turn ran,
  # or where the last rewind left it (`Rollback`): in the turn's native thread, its copy
  # cut before the first of that thread's own later turns, or nowhere when Codex no
  # longer has the thread.
  defp current(nil), do: nil
  defp current({:ran, seen}), do: seen.thread

  defp current({:rewound, turn, later, before, lost}) do
    own = Enum.filter(later, &(&1.thread == turn.thread))

    cond do
      turn.thread != current(before) and gone?(turn.thread, lost) -> nil
      own != [] -> @copy <> hd(own).turn
      true -> turn.thread
    end
  end

  # Codex has no rollout for a thread it lost, nor for the fake's rewound copies.
  defp gone?(thread, lost),
    do: String.starts_with?(thread, @copy) or thread in Enum.map(lost, & &1.thread)

  # The turn completed, and records the native thread it ran in.
  defp ran?(seen), do: seen.status == "completed" and seen.recorded == seen.thread

  defp new?(state, seen), do: seen.thread not in Enum.map(state.seen, & &1.thread)

  # --- commands ------------------------------------------------------------------

  # A turn Codex answers with the native thread it ran in.
  def answer(n), do: turn(n, %{})

  # A turn that starts a fresh session (`freshSession`, `Handoff.fresh_session/6`).
  def fresh(n), do: turn(n, %{"freshSession" => true})

  # Rewinds to the end of `turn`, keeping the files, as the thread's revert does.
  def rewind(turn, files), do: seen(with_files(files, fn -> rollback(turn, false) end))

  # Asks for the files too while git cannot save them, and names what that changed.
  def refused(turn, why) do
    with_files(why, fn ->
      before = everything()
      seen = rollback(turn, true)
      now = everything()
      Map.put(seen, :changed, for({key, was} <- before, now[key] != was, do: key))
    end)
    |> seen()
  end

  # A rewind the store refuses to record however often it is tried. It takes changes again
  # after, by when the user has edited the files.
  def unrecorded(turn, restore) do
    before = native_thread()

    with_files(:saveable, fn ->
      Machines.refuse_changes(@tid)
      seen = rollback(turn, restore)
      Machines.refuse_changes(nil)
      Map.merge(seen, %{before: before, edited: edit()})
    end)
    |> seen()
  end

  # The MC's effects stop and start again, the store taking changes then or not.
  def restart(taken) do
    {_, calls} =
      calls_of(fn ->
        unless taken, do: Machines.refuse_changes(@tid)
        HalC2.Prop.restart_service(Effects)
        :ok = Effects.drain(@tid)
        Machines.refuse_changes(nil)
      end)

    seen(%{calls: calls})
  end

  # A rewind the MC's effects stop during, at `point`, and find when they start again; the
  # user has edited the files by then. A notice's saved files are read, then dropped, as a
  # user done with them would.
  def cut(turn, restore, point) do
    with_files(:saveable, fn ->
      {_, calls} =
        calls_of(fn ->
          stop_at(point, fn ->
            Task.async(fn ->
              try do
                Orchestration.dispatch(command(turn, restore))
              catch
                :exit, _ -> :stopped
              end
            end)
          end)
        end)

      edited = edit()

      {_, more} =
        calls_of(fn ->
          HalC2.Prop.start_service(Effects)
          :ok = Effects.drain(@tid)
        end)

      offered = saved()
      for ref <- undo_refs(), do: git(["update-ref", "-d", ref])
      %{calls: calls ++ more, edited: edited, offered: offered, recorded: native_thread()}
    end)
    |> seen()
  end

  # Runs `ask` until its rewind is at `point`, and stops the effects there.
  defp stop_at(:before, ask) do
    Application.put_env(:hal_c2, :effects_hook, {__MODULE__, :hold, [self()]})
    asked = ask.()
    receive do: (:rewind_held -> :ok), after: (@wait_ms -> raise("the rewind never ran"))
    HalC2.Prop.stop_service(Effects)
    Application.delete_env(:hal_c2, :effects_hook)
    Task.await(asked)
  end

  # Codex has rewound, the first try to record it has failed, and the next never comes.
  defp stop_at(:noted, ask) do
    Application.put_env(:hal_c2, :effects_timer, {__MODULE__, :clock, [self()]})
    Machines.refuse_changes(@tid)
    asked = ask.()

    receive do: ({:clock, {:retry, _}} -> :ok),
            after: (@wait_ms -> raise("the rewind was not tried again"))

    HalC2.Prop.stop_service(Effects)
    Application.delete_env(:hal_c2, :effects_timer)
    Machines.refuse_changes(nil)
    Task.await(asked)
  end

  # Codex rewinds only once nothing hears its answer, and stops too, as it does with the MC.
  defp stop_at(:asked, ask) do
    hold = Process.get(:hold)
    [notify, gate] = fifos = for name <- ~w(notify gate), do: Path.join(hold, name)
    for fifo <- fifos, do: {_, 0} = System.cmd("mkfifo", [fifo])
    cat = System.find_executable("cat")
    port = Port.open({:spawn_executable, cat}, [:binary, :exit_status, args: [notify]])
    asked = ask.()

    receive do: ({^port, {:data, "held\n"}} -> :ok),
            after: (@wait_ms -> raise("Codex was not asked"))

    HalC2.Prop.stop_service(Effects)
    File.write!(gate, "go\n")
    settle_runtime()
    HalC2.Prop.restart_service(HalC2.Codex.Supervisor)
    for fifo <- fifos, do: File.rm!(fifo)
    Task.await(asked)
  end

  @doc false
  def hold(test, :execute, %{"type" => "provider-thread.rollback"}) do
    send(test, :rewind_held)
    # The worker's stop ends this process.
    receive do: (:never -> :ok), after: (60_000 -> raise("the worker was never stopped"))
  end

  def hold(_test, _stage, _effect), do: :ok

  @doc false
  def clock(test, _ms, message), do: send(test, {:clock, message})

  # What the user writes once a rewind failed.
  defp edit do
    text = "edit #{System.unique_integer([:positive])}\n"
    File.write!(edit_path(), text)
    text
  end

  defp edit_path, do: Path.join(Process.get(:work), "edit.txt")

  # `seen` with how things stand once the command is done.
  defp seen(seen) do
    state = current_state()

    shown =
      for run <- StreamState.list(state, "run"), run["status"] == "completed", do: run["ordinal"]

    notices =
      state
      |> StreamState.list("turn-item")
      |> Enum.filter(&(&1["type"] == "system_notice"))
      |> Enum.sort_by(& &1["ordinal"])
      |> Enum.map(& &1["message"])

    edit =
      case File.read(edit_path()) do
        {:ok, text} -> text
        {:error, :enoent} -> nil
      end

    Map.put(seen, :now, %{shown: Enum.sort(shown), edit: edit, saved: saved(), notices: notices})
  end

  # The user's notes in each snapshot git keeps.
  defp saved, do: for(ref <- undo_refs(), do: git(["show", ref <> ":notes.txt"]))
  defp undo_refs, do: String.split(git(["for-each-ref", "--format=%(refname)", @undo]))

  defp git(args) do
    {out, 0} = System.cmd("git", args, cd: Process.get(:work))
    out
  end

  defp everything do
    work = Process.get(:work)

    %{
      files:
        for(
          path <- Path.wildcard(Path.join(work, "**"), match_dot: true),
          File.regular?(path) and not String.starts_with?(path, Path.join(work, ".git/")),
          do: {path, File.read!(path)}
        ),
      refs: System.cmd("git", ["for-each-ref"], cd: work, stderr_to_stdout: true),
      thread: current_state()
    }
  end

  # Runs `fun` with uncommitted work of the user's in the worktree, which git can save or
  # not, and takes it away again.
  defp with_files(files, fun) do
    work = Process.get(:work)
    File.write!(Path.join(work, "notes.txt"), @notes)
    refs = Path.join(work, ".git/refs/hal-c2/orchestration-v2/rewind-undo")

    case files do
      :saveable ->
        :ok

      :nested ->
        for i <- 1..65 do
          git = Path.join(work, "nested/#{i}/.git")
          for dir <- ~w(objects refs), do: File.mkdir_p!(Path.join(git, dir))
          File.write!(Path.join(git, "HEAD"), "ref: refs/heads/main\n")
        end

      :ref ->
        File.rm_rf!(refs)
        File.mkdir_p!(Path.dirname(refs))
        File.write!(refs, "")
    end

    try do
      fun.()
    after
      if files == :ref, do: File.rm!(refs)
      File.rm_rf!(Path.join(work, "nested"))
      File.rm_rf!(Path.join(work, "notes.txt"))
    end
  end

  defp rollback(turn, restore) do
    {reply, calls} = calls_of(fn -> Orchestration.dispatch(command(turn, restore)) end)
    %{reply: reply, calls: calls, recorded: native_thread()}
  end

  defp command(turn, restore) do
    scope = HalC2.Checkpoint.scope_id(@tid)

    %{
      "type" => "checkpoint.rollback",
      "commandId" => "rollback-#{System.unique_integer([:positive])}",
      "threadId" => @tid,
      "scopeId" => scope,
      "checkpointId" => HalC2.Checkpoint.checkpoint_id(scope, turn.ordinal),
      "restoreFiles" => restore
    }
  end

  # What `fun` answers, and what Codex was asked about its threads meanwhile.
  defp calls_of(fun) do
    mark = length(log())
    answer = fun.()

    calls =
      for %{"method" => method, "params" => params} <- Enum.drop(log(), mark),
          method in ~w(thread/start thread/resume thread/revert thread/rollback),
          do: {method, params["threadId"], params["beforeTurnId"]}

    {answer, calls}
  end

  # Codex loses the native thread `turn` ran in: its rollout is gone.
  def forget(turn) do
    pattern = ["sessions", "*", "*", "*", "rollout-*-#{turn.thread}.jsonl"]
    Enum.each(Path.wildcard(Path.join([System.fetch_env!("CODEX_HOME") | pattern])), &File.rm!/1)
  end

  # --- the real side ---------------------------------------------------------------

  defp turn(n, extra) do
    text = "where are we #{n}"

    {:ok, _} =
      Orchestration.dispatch(
        Map.merge(
          %{
            "type" => "message.dispatch",
            "threadId" => @tid,
            "messageId" => "message:#{n}",
            "text" => text,
            "attachments" => [],
            "dispatchMode" => %{"type" => "queue_after_active"}
          },
          extra
        )
      )

    run = await_run("message:#{n}")
    # Its checkpoint is taken.
    :ok = Effects.drain(@tid)
    state = current_state()

    reply =
      for %{"type" => "assistant_message"} = item <- StreamState.list(state, "turn-item"),
          item["runId"] == run["id"],
          do: item["text"]

    [_, thread, history] =
      Regex.run(~r/^on (\S+) history (True|False)/, List.last(reply) || "") || [nil, nil, nil]

    provider_turn =
      state
      |> StreamState.list("provider-turn")
      |> Enum.find(%{}, &(&1["ordinal"] == run["ordinal"]))

    %{
      status: run["status"],
      ordinal: run["ordinal"],
      thread: thread,
      history: history == "True",
      turn: get_in(provider_turn, ["nativeTurnRef", "nativeId"]),
      recorded: get_in(provider_turn, ["nativeThreadRef", "nativeId"])
    }
    |> seen()
  end

  # The native thread the provider thread records, which the next turn goes on in.
  defp native_thread do
    case StreamState.list(current_state(), "provider-thread") do
      [thread] -> get_in(thread, ["nativeThreadRef", "nativeId"])
      [] -> nil
    end
  end

  defp log do
    case File.read(Process.get(:log)) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      {:error, :enoent} -> []
    end
  end

  # The run of message `id` once it ended, and the runtime has settled after it.
  defp await_run(id, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + @wait_ms

    run =
      Enum.find(
        StreamState.list(current_state(), "run"),
        &(&1["userMessageId"] == id or &1["messageId"] == id)
      )

    if run != nil and run["status"] in ~w(completed failed interrupted cancelled) do
      settle_runtime()
      run
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await_run(id, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> run || %{}
      end
    end
  end

  defp settle_runtime do
    case Registry.lookup(HalC2.Codex.Registry, @tid) do
      [{pid, _}] -> GenServer.call(pid, :settle)
      [] -> :ok
    end
  catch
    :exit, _ -> :ok
  end

  defp current_state, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
end
