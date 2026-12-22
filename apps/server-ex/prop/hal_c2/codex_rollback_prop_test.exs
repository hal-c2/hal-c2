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

  The fake keeps a rollout for each thread it starts, and none for the copy a rewind
  makes, which it names `native-thread-1-before-<turn>`: once the thread goes on
  elsewhere, Codex no longer has that copy.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "codex-rollback-thread"
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @wait_ms 15_000
  @env ~w(CODEX_HOME FAKE_SESSIONS FAKE_CODEX_LOG FAKE_CODEX_PROCESS_TURN_IDS)
  @copy "native-thread-1-before-"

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

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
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
  def initial_state, do: %{turns: [], current: nil, seen: [], older: [], lost: [], n: 1}

  def command(state) do
    frequency(
      [
        {3, {:call, __MODULE__, :answer, [state.n]}},
        {if(state.turns == [], do: 1, else: 2), {:call, __MODULE__, :fresh, [state.n]}}
      ] ++
        if(state.turns == [],
          do: [],
          else: [
            {4, {:call, __MODULE__, :rewind, [rewind_to(state), saveable()]}},
            {2, {:call, __MODULE__, :refused, [rewind_to(state), unsaveable()]}}
          ]
        ) ++
        if(state.older == [],
          do: [],
          else: [{2, {:call, __MODULE__, :forget, [oneof(state.older)]}}]
        )
    )
  end

  # Why git cannot save the files as they are: more repositories with no commit in the
  # worktree than a capture looks through, or a file where the snapshot's ref needs a
  # folder. Neither depends on who runs the MC.
  defp unsaveable, do: oneof([:nested, :ref])
  defp saveable, do: frequency([{3, :saveable}, {1, unsaveable()}])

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
  def precondition(state, {:call, _, kind, [turn, _]}) when kind in [:rewind, :refused],
    do: turn in state.turns

  def precondition(state, {:call, _, :forget, [turn]}), do: turn in state.older
  def precondition(state, {:call, _, _, [n]}), do: n == state.n

  def next_state(state, seen, {:call, _, kind, [_n]}) when kind in [:answer, :fresh],
    do: %{
      state
      | turns: [seen | state.turns],
        current: {:ran, seen},
        seen: [seen | state.seen],
        older: if(kind == :fresh, do: state.turns, else: state.older),
        n: state.n + 1
    }

  def next_state(state, _seen, {:call, _, :refused, _}), do: state

  def next_state(state, _seen, {:call, _, :rewind, [turn, _]}) do
    {later, kept} = Enum.split_while(state.turns, &(&1 != turn))

    %{
      state
      | turns: kept,
        current: {:rewound, turn, Enum.reverse(later), state.current, state.lost},
        older: Enum.filter(state.older, &(&1 in kept))
    }
  end

  def next_state(state, _seen, {:call, _, :forget, [turn]}),
    do: %{state | lost: [turn | state.lost]}

  def postcondition(_state, {:call, _, :forget, _}, seen), do: seen == :ok

  def postcondition(state, {:call, _, :answer, _}, seen) do
    ran?(seen) and
      case current(state.current) do
        nil -> new?(state, seen) and seen.history == (state.turns != [])
        thread -> seen.thread == thread and not seen.history
      end
  end

  # A fresh session goes on in a new native thread, handed nothing.
  def postcondition(state, {:call, _, :fresh, _}, seen),
    do: ran?(seen) and new?(state, seen) and not seen.history

  def postcondition(_state, {:call, _, :refused, _}, seen) do
    match?({:error, "The files were not restored: " <> _}, seen.reply) and seen.calls == [] and
      seen.changed == []
  end

  def postcondition(state, {:call, _, :rewind, [turn, _]} = call, seen) do
    {later, _kept} = Enum.split_while(state.turns, &(&1 != turn))
    current = current(state.current)
    own = later |> Enum.reverse() |> Enum.filter(&(&1.thread == turn.thread))

    cut =
      case own do
        [] -> []
        [first | _] -> [{"thread/revert", turn.thread, first.turn}]
      end

    expected =
      cond do
        turn.thread == current ->
          cut

        gone?(turn.thread, state.lost) ->
          [{"thread/resume", turn.thread, nil}, {"thread/start", nil, nil}]

        true ->
          [{"thread/resume", turn.thread, nil} | cut]
      end

    match?({:ok, _}, seen.reply) and seen.calls == expected and
      seen.recorded == current(next_state(state, seen, call).current)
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
  def rewind(turn, files), do: with_files(files, fn -> rollback(turn, false) end)

  # Asks for the files too while git cannot save them, and names what that changed.
  def refused(turn, why) do
    with_files(why, fn ->
      before = everything()
      seen = rollback(turn, true)
      now = everything()
      Map.put(seen, :changed, for({key, was} <- before, now[key] != was, do: key))
    end)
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
    File.write!(Path.join(work, "notes.txt"), "the user's notes\n")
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
        File.mkdir_p!(Path.dirname(refs))
        File.write!(refs, "")
    end

    try do
      fun.()
    after
      File.rm_rf!(refs)
      File.rm_rf!(Path.join(work, "nested"))
      File.rm_rf!(Path.join(work, "notes.txt"))
    end
  end

  defp rollback(turn, restore) do
    mark = length(log())
    scope = HalC2.Checkpoint.scope_id(@tid)

    reply =
      Orchestration.dispatch(%{
        "type" => "checkpoint.rollback",
        "commandId" => "rollback-#{System.unique_integer([:positive])}",
        "threadId" => @tid,
        "scopeId" => scope,
        "checkpointId" => HalC2.Checkpoint.checkpoint_id(scope, turn.ordinal),
        "restoreFiles" => restore
      })

    calls =
      for %{"method" => method, "params" => params} <- Enum.drop(log(), mark),
          method in ~w(thread/start thread/resume thread/revert thread/rollback),
          do: {method, params["threadId"], params["beforeTurnId"]}

    %{reply: reply, calls: calls, recorded: native_thread()}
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
