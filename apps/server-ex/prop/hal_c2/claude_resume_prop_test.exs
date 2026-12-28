defmodule HalC2.ClaudeResumePropTest do
  @moduledoc """
  A state machine over where one Claude thread (`HalC2.Claude.ThreadRuntime`) resumes
  its conversation, on the fake CLI in `test/support/fake_claude.py`: turns Claude
  answers ("where are we", which says the message its process resumed at), turns the
  user stops after Claude wrote part of its answer ("answer halfway") or before it
  wrote anything ("start and wait"), turns Claude cannot be started for, turns whose
  resume Claude rejects at startup for a reason other than the session being gone, turns whose run ended
  while Claude started for them (and the next turn that started meanwhile), rewinds to a message an earlier turn ended at (or to
  the thread's start, or to a message Claude cannot resume at, which ends its process
  at startup as a subagent's message does), native `/clear`, which goes on in a new
  Claude session, and the idle sweep letting go of the thread's Claude process.

  A rewind is played as the orchestration plays one: `ThreadRuntime.rollback/2`, and
  its patch on the provider thread; one to the thread's start rolls its runs back
  (`HalC2.Orchestration.Rollback`).

  The promise: a new Claude process resumes at the message the last rewind went back
  to, as long as no turn since had Claude write anything; once one did, it resumes
  the whole conversation. A live process keeps the conversation it has. A turn Claude cannot
  resume at the message for goes on in a new conversation handed the thread
  (`Handoff.fresh_start/2`), so the thread recovers by itself. A resume Claude rejects for
  another reason fails the turn and leaves the session and where to resume as they were, for
  the next turn to resume (Upstream #34762). A turn whose run ended before Claude
  got it leaves where to resume as it found it, unless a later turn started meanwhile.
  After a `/clear` the thread records the session Claude went on in, and a new process
  resumes that one whole, never the cleared one (Upstream #35054); the `/clear` turn
  records no message of the cleared one as where a rewind to it resumes, even one it
  started at after a rewind (#3320). A rewind to a turn from before a `/clear` resumes
  the session that turn's message is in, which its provider turn records, not the
  thread's new one (#3396).
  A turn stopped before Claude wrote leaves where to resume as it found it too, unless
  it went on in a new conversation: that one is resumed whole.
  The thread's folder may change between turns, as when its project moves: Claude, which
  looks a session up under the folder it runs in, copies the conversation to the new one,
  and the thread goes on in the copy. A turn Claude never got leaves the copy to be made.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Claude.ThreadRuntime

  @moduletag timeout: :infinity

  @tid "claude-resume-thread"
  @fake_claude Path.expand("../../test/support/fake_claude.py", __DIR__)
  @wait_ms 15_000

  setup_all do
    HalC2.Prop.trap_real_clis(claude_command: ["python3", "-u", @fake_claude])
  end

  property "a new Claude process resumes where the conversation was left",
    numtests: HalC2.Prop.numtests(100),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            System.delete_env("FAKE_CLAUDE_USAGE")
            System.delete_env("FAKE_CLAUDE_ARGV_LOG")
            System.delete_env("FAKE_SESSIONS")
            System.delete_env("CLAUDE_CONFIG_DIR")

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
    home = HalC2.Prop.scratch_home("claude-resume")
    work = folder(0)
    Application.put_env(:hal_c2, :claude_command, ["python3", "-u", @fake_claude])
    # Each result reports its usage, as Claude's do: without, the handoff's room counts
    # every turn's reserve as spent, and the message an unstarted turn leaves to hand
    # over soon no longer fits the conversation, which the run then replaces.
    System.put_env("FAKE_CLAUDE_USAGE", "1")
    # Every start's arguments, for how many resumed a session (`resumes/0`).
    System.put_env("FAKE_CLAUDE_ARGV_LOG", Path.join(home, "claude-argv.log"))

    # Transcripts by folder, which a moved thread's session is copied from.
    HalC2.Prop.put_system_env("CLAUDE_CONFIG_DIR", Path.join(home, "claude"))
    System.put_env("FAKE_SESSIONS", "1")

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      {Registry, keys: :unique, name: HalC2.Claude.Registry},
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Codex.Registry},
        id: :codex_registry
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
        "title" => "Claude",
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "claude-opus-4-6"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok
  end

  # The thread's folder after its `n`th move.
  defp folder(n) do
    folder = Path.join(Application.fetch_env!(:hal_c2, :home), "work-#{n}")
    File.mkdir_p!(folder)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: folder)
    folder
  end

  # --- model ----------------------------------------------------------------------

  # The fake cannot resume at a subagent's message, as Claude Code cannot, and exits.
  @broken "sub-uuid-1"

  # session: whether the thread's Claude process is up; resumed: the message that
  #   process resumed at (nil: the whole conversation, or a new one); turns: how many
  #   messages it has taken, which the fake numbers its answers by (uuid-N);
  #   pinned: the message a new process would resume at (@broken: one it cannot);
  #   heads: the turns Claude answered, which a rewind can go back to, each the message
  #   it ended at, the message it was sent as, and its result, whose `path` names the
  #   Claude session it was in; pinned_in: that result and path of the head a rewind
  #   pinned, or of the stopped turn that copied its session, which is the one a new
  #   process resumes; fresh: whether the provider thread
  #   holds no conversation yet (a rewind to the thread's start makes it fresh again);
  #   folder: how often the thread's folder changed; at: the same, when Claude last wrote
  #   in the session a new process resumes; copied: whether the process up copied its
  #   session to the folder as it started; empty: whether that session is one a `/clear`
  #   started, with nothing in it to resume; n: a counter.
  def initial_state,
    do: %{
      session: false,
      resumed: nil,
      turns: 0,
      pinned: nil,
      pinned_in: nil,
      heads: [],
      fresh: true,
      folder: 0,
      at: 0,
      copied: false,
      empty: false,
      n: 1
    }

  def command(%{n: n} = state) do
    # Mostly when it matters: a turn a new process starts at the message a rewind went
    # back to, which a later process must resume at again unless Claude wrote in it.
    pending = state.pinned != nil and not state.session

    frequency(
      [
        {4, {:call, __MODULE__, :answered, [n]}},
        {if(pending, do: 6, else: 2),
         {:call, __MODULE__, :stopped, [n, frequency([{1, :halfway}, {2, :silent}])]}},
        {if(pending, do: 3, else: 1), {:call, __MODULE__, :unstarted, [n]}},
        # Mostly when it matters too: a `/clear` the new process starts at the message.
        {cond do
           state.fresh -> 1
           pending -> 4
           true -> 2
         end, {:call, __MODULE__, :cleared, [n]}},
        {if(pending, do: 3, else: 1),
         {:call, __MODULE__, :abandoned, [n, frequency([{1, false}, {2, true}])]}},
        # Mostly when it matters: a live process with a message a new one would resume
        # at, or one that resumed at a message a new one must not resume at any more.
        {if(state.session and (state.pinned != nil or state.resumed != nil), do: 8, else: 1),
         {:call, __MODULE__, :release, []}},
        {2, {:call, __MODULE__, :moved, [state.folder + 1]}}
      ] ++
        if(state.n > 1,
          do: [{2, {:call, __MODULE__, :rewind, [rewind_to(state.heads)]}}],
          else: []
        ) ++
        if(state.heads != [], do: [{1, {:call, __MODULE__, :rewind, [@broken]}}], else: []) ++
        if(resumes?(state),
          do: [{if(pending, do: 4, else: 3), {:call, __MODULE__, :rejected, [n]}}],
          else: []
        )
    )
  end

  # Mostly to a message an earlier turn ended at, sometimes to the thread's start.
  defp rewind_to([]), do: nil
  defp rewind_to(heads), do: frequency([{1, nil}, {3, oneof(heads)}])

  # A rewind needs a provider thread, which the first turn makes.
  # Claude only resumes at a message, @broken included, in a conversation it has.
  # A rewind goes back to a message an earlier turn ended at (or the thread's start):
  # shrinking must not leave one pointing at a message no kept turn ended at.
  def precondition(state, {:call, _, :rewind, [@broken]}), do: state.heads != []
  def precondition(state, {:call, _, :rewind, [nil]}), do: state.n > 1
  def precondition(state, {:call, _, :rewind, [head]}), do: state.n > 1 and head in state.heads
  # A live process takes the message whatever its command is now.
  def precondition(state, {:call, _, :unstarted, _}), do: not state.session
  def precondition(state, {:call, _, :rejected, _}), do: resumes?(state)
  # `/clear` is Claude's own command in a conversation it has: one at a message it
  # cannot resume at goes on in a new conversation, where it is only text.
  # So does one in a session with nothing in it, which is not resumed.
  def precondition(state, {:call, _, :cleared, _}),
    do: not state.fresh and not broken?(state) and (state.session or not state.empty)

  # An overtaken turn starts a new conversation on a fresh thread, which releases the
  # held runtime first: the two turns then race to the fresh runtime, and the late
  # stale one may land after the live one. Production cannot reorder them (the first
  # turn's start was sent first, and the queue starts the next only once it ended),
  # so the model does not ask for that shape there.
  def precondition(state, {:call, _, :abandoned, [_n, true]}), do: not state.fresh
  # Shrinking leaves the moves out of step.
  def precondition(state, {:call, _, :moved, [folder]}), do: folder > state.folder
  def precondition(_state, _call), do: true

  def next_state(state, result, {:call, _, :answered, [n]}) do
    state = message(state)

    head = %{
      head: "uuid-#{state.turns}",
      msg: "m#{n}",
      result: result,
      path: [:session],
      at: state.at
    }

    %{state | pinned: nil, heads: [head | state.heads], fresh: false}
  end

  # A new process fails at startup on @broken, and the turn goes on in a new
  # conversation, where the user stops it.
  def next_state(state, _result, {:call, _, :stopped, [_n, :halfway]}),
    do: %{message(state) | pinned: nil, fresh: false}

  # Where to resume is as it was, in the copy when the turn's process made one.
  def next_state(state, result, {:call, _, :stopped, [_n, :silent]}) do
    state = %{message(state) | fresh: false}
    if state.copied, do: %{state | pinned_in: %{result: result, path: [:session]}}, else: state
  end

  # Claude never got the message: nothing about the conversation changed.
  def next_state(state, _result, {:call, _, :unstarted, [_n]}), do: %{state | n: state.n + 1}

  # Nor when Claude rejects the resume. At @broken it says the message is gone first, and
  # the turn goes on in a new conversation, which it answers.
  def next_state(state, result, {:call, _, :rejected, [n]}) do
    if broken?(state),
      do: next_state(state, result, {:call, __MODULE__, :answered, [n]}),
      else: %{state | n: state.n + 1}
  end

  # Nor here, but the runtime had a process started for the turn, at the pinned
  # message, unless it had one. A turn that started meanwhile is answered on it.
  def next_state(state, _result, {:call, _, :abandoned, [_n, false]}),
    do: opened(state)

  def next_state(state, result, {:call, _, :abandoned, [n, true]}) do
    state = message(opened(state))

    head = %{
      head: "uuid-#{state.turns}",
      msg: "m#{n}b",
      result: result,
      path: [:next, :session],
      at: state.at
    }

    %{state | pinned: nil, heads: [head | state.heads], fresh: false}
  end

  # Claude goes on in a new session, which a new process resumes whole: nothing in it to
  # go back to yet. The turns before it are still there to go back to, in the session
  # they were in.
  def next_state(state, _result, {:call, _, :cleared, [_n]}),
    do: %{message(state) | pinned: nil, empty: true}

  # Back at the thread's start, no earlier turn is left to go back to.
  def next_state(state, _result, {:call, _, :rewind, [nil]}),
    do: %{
      state
      | session: false,
        pinned: nil,
        pinned_in: nil,
        heads: [],
        fresh: true,
        empty: false
    }

  def next_state(state, _result, {:call, _, :rewind, [@broken]}),
    do: %{state | session: false, pinned: @broken, pinned_in: nil}

  def next_state(state, _result, {:call, _, :rewind, [head]}),
    do: %{
      state
      | session: false,
        pinned: head.head,
        pinned_in: Map.take(head, [:result, :path]),
        at: head.at,
        empty: false
    }

  def next_state(state, _result, {:call, _, :release, []}), do: %{state | session: false}

  # The process up stays in the folder it started in, so the next turn starts a new one.
  def next_state(state, _result, {:call, _, :moved, [folder]}),
    do: %{state | session: false, folder: folder}

  defp opened(%{session: true} = state), do: %{state | n: state.n + 1}
  defp opened(state), do: %{started(state) | turns: 0, n: state.n + 1}

  # A message reaches the live process, or a new one resuming at the pinned message. The
  # thread then goes on in that process's session.
  defp message(state) do
    state = if state.session, do: state, else: %{started(state) | turns: 0}
    %{state | turns: state.turns + 1, at: state.folder, empty: false, n: state.n + 1}
  end

  # A new process, which copies a session it resumes from another folder. One that cannot
  # resume at the pinned message exits, and another starts a new conversation.
  defp started(state) do
    resumed = if broken?(state), do: nil, else: state.pinned
    copied = resumes?(state) and not broken?(state) and state.at != state.folder
    %{state | session: true, resumed: resumed, pinned: resumed, copied: copied}
  end

  def postcondition(state, {:call, _, :answered, [_n]}, seen),
    do: answered?(state, seen) and (broken?(state) or in_pinned_session?(state, seen))

  # Where a new process would resume, as the provider thread says, is the model's.
  def postcondition(state, {:call, _, :stopped, _} = call, seen),
    do: seen.status == "interrupted" and seen.head == next_state(state, seen, call).pinned

  def postcondition(_state, {:call, _, :unstarted, _}, seen), do: seen.status == "failed"

  def postcondition(state, {:call, _, :rejected, _}, seen) do
    if broken?(state),
      do: answered?(state, seen),
      else:
        seen.status == "failed" and seen.resumed and seen.head == state.pinned and
          seen.session == seen.before
  end

  def postcondition(state, {:call, _, :abandoned, [_n, false]} = call, seen),
    do: seen.status == "interrupted" and seen.head == next_state(state, seen, call).pinned

  def postcondition(state, {:call, _, :abandoned, [_n, true]}, seen),
    do: seen.status == "interrupted" and answered?(opened(state), seen.next)

  def postcondition(_state, {:call, _, :cleared, _}, seen),
    do:
      seen.status == "completed" and is_binary(seen.session) and seen.session != seen.before and
        seen.head == nil and seen.turn_head == nil

  def postcondition(_state, {:call, _, :rewind, _}, seen), do: seen == :ok
  def postcondition(_state, {:call, _, :release, []}, seen), do: seen == :ok
  def postcondition(_state, {:call, _, :moved, _}, seen), do: seen == :ok

  defp broken?(state), do: not state.session and state.pinned == @broken

  # A new process at the message a rewind went back to resumes the session the message
  # is in: the one the thread was in when its turn ended.
  defp in_pinned_session?(%{session: false, pinned: head, pinned_in: %{} = at}, seen)
       when is_binary(head),
       # By its transcript's path when that is in another folder.
       do: Path.basename(seen.resume || "", ".jsonl") == get_in(at.result, at.path)

  defp in_pinned_session?(_state, _seen), do: true

  # A new process resumes the thread's session: it has one with something in it, and no
  # process is up.
  defp resumes?(state), do: not state.session and not state.fresh and not state.empty

  defp answered?(state, seen) do
    %{resumed: resumed, copied: copied} = message(state)
    # A rewind here leaves the turns it went back past in place, so a new conversation
    # takes them as history: what it carries is not this model's to say.
    seen.status == "completed" and
      String.starts_with?(
        seen.reply,
        "resumed at #{resumed || "None"} fork #{if copied, do: "True", else: "False"} "
      )
  end

  # --- commands -------------------------------------------------------------------

  # A turn Claude answers with the message its process resumed at.
  def answered(n) do
    n |> send_message("where are we") |> reply()
  end

  defp reply(run) do
    run = await_run(run, &(&1["status"] in ["completed", "failed", "interrupted"]))

    reply =
      for %{"type" => "assistant_message"} = item <- StreamState.list(current(), "turn-item"),
          item["runId"] == run["id"],
          do: item["text"]

    %{status: run["status"], reply: List.last(reply), session: native_session(), resume: resume()}
  end

  # A turn the user stops, after Claude wrote part of its answer or before it wrote anything.
  def stopped(n, how) do
    text = if how == :halfway, do: "answer halfway", else: "start and wait for me"
    run = send_message(n, text)

    # Stopped once Claude has the message, and has written in it when it is to.
    await_run(run, fn seen ->
      case runtime() do
        %{turn: %{ids: %{run: id}} = turn} when id == run ->
          # Claude says it started the prompt, which confirms what the run handed over
          # (`unconfirmedRunId`), and `:resumed_at` goes once Claude writes.
          not unconfirmed?(run) and (how == :silent or not Map.has_key?(turn, :resumed_at))

        _ ->
          if seen["status"] in ["completed", "failed", "interrupted"],
            do: raise("the turn ended before it was stopped: #{inspect(seen)}")
      end
    end)

    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid})
    run = await_run(run, &(&1["status"] in ["completed", "failed", "interrupted"]))
    %{status: run["status"], head: head(), session: native_session()}
  end

  # A turn whose Claude cannot be started, so it fails before Claude gets the message.
  def unstarted(n) do
    command = Application.get_env(:hal_c2, :claude_command)
    Application.put_env(:hal_c2, :claude_command, ["/nonexistent/claude"])

    try do
      run = send_message(n, "where are we")
      run = await_run(run, &(&1["status"] in ["completed", "failed", "interrupted"]))
      %{status: run["status"]}
    after
      Application.put_env(:hal_c2, :claude_command, command)
    end
  end

  # Native `/clear`: Claude starts a new session, which the thread records, with nothing
  # in it to resume at, for the thread or a rewind to the turn (`turn_head`).
  def cleared(n) do
    before = native_session()

    run =
      n
      |> send_message("/clear")
      |> await_run(&(&1["status"] in ["completed", "failed", "interrupted"]))

    %{
      status: run["status"],
      session: native_session(),
      before: before,
      head: head(),
      turn_head: turn_head(run["ordinal"])
    }
  end

  # A turn whose new process Claude ends at startup, before it answers, for a reason other
  # than the session being gone (`FAKE_CLAUDE_RESUME_FAILS`, which only a resume takes).
  def rejected(n) do
    before = native_session()
    resumes = resumes()
    System.put_env("FAKE_CLAUDE_RESUME_FAILS", "API Error: 529 Overloaded")

    try do
      seen = n |> send_message("where are we") |> reply()

      Map.merge(seen, %{
        head: head(),
        session: native_session(),
        before: before,
        resumed: resumes() == resumes + 1
      })
    after
      System.delete_env("FAKE_CLAUDE_RESUME_FAILS")
    end
  end

  # A turn whose run ended while Claude started for it, before Claude got the message:
  # the user stopped it, or the start gave up waiting. The runtime is held until the run
  # has ended, so it takes the turn only after. `overtaken`: the next turn started
  # meanwhile, so its start waits behind this one's; Claude answers that one.
  def abandoned(n, overtaken) do
    pid =
      case DynamicSupervisor.start_child(
             HalC2.Plugins.sessions("claudeAgent"),
             {ThreadRuntime, @tid}
           ) do
        {:ok, pid} -> pid
        {:error, {:already_started, pid}} -> pid
      end

    :ok = :sys.suspend(pid)
    runs = MapSet.new(StreamState.list(current(), "run"), & &1["id"])
    # Here the message's dispatch starts the turn itself, so it waits on the runtime.
    sent = Task.async(fn -> send_message(n, "where are we") end)

    {run, next} =
      try do
        held(pid, 1)
        [run] = for %{"id" => id} <- StreamState.list(current(), "run"), id not in runs, do: id
        :ok = HalC2.Orchestration.TurnWriter.abandon(@tid, run, "interrupted", nil)

        next =
          if overtaken do
            next = Task.async(fn -> send_message("#{n}b", "where are we") end)
            held(pid, 2)
            next
          end

        {run, next}
      after
        :sys.resume(pid)
      end

    ^run = Task.await(sent, @wait_ms)
    next = next && Task.await(next, @wait_ms)
    # The runtime took the turn before it answers this. A turn that starts a new
    # conversation releases the held runtime first, so that one is gone and a fresh
    # one took the turn: sync with whichever holds the thread now.
    _ = sync_runtime()
    run = await_run(run, &(&1["status"] in ["completed", "failed", "interrupted"]))
    seen = %{status: run["status"], head: head()}
    if next, do: Map.put(seen, :next, reply(next)), else: seen
  end

  # Until `count` turns have reached the held runtime. The calls are in its mailbox,
  # not on the stream, so there is nothing to wake on. A turn that starts a new
  # conversation reaches it as a release first (`Orchestration.leave_conversation/2`),
  # which stops the runtime once it is let go, before the fresh runtime takes the turn.
  defp held(pid, count, deadline \\ System.monotonic_time(:millisecond) + @wait_ms) do
    {:messages, messages} = Process.info(pid, :messages)

    cond do
      Enum.count(
        messages,
        &(match?({:"$gen_call", _, {:start_turn, _}}, &1) or
              match?({:"$gen_call", _, :release}, &1))
      ) >= count ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        raise "the turn never reached Claude's runtime"

      true ->
        receive do
        after
          10 -> held(pid, count, deadline)
        end
    end
  end

  # Rewinds to `head` (nil: the thread's start) as the orchestration does: at the
  # message its turn ended at, in the session that turn records (`Rollback`).
  def rewind(head) do
    with {:ok, patch} <- ThreadRuntime.rollback(@tid, rollback_plan(head)) do
      HalC2.Streams.transact(@tid, :thread, fn stream ->
        [id] = Map.keys(stream.entities["provider-thread"])
        # A patch that changes nothing is no change.
        change = Orchestration.upsert(stream, "provider-thread", id, &Map.merge(&1, patch))

        rolled_back =
          if head == nil,
            do:
              for(
                {run, _} <- stream.entities["run"] || %{},
                do:
                  Orchestration.upsert(stream, "run", run, &Map.put(&1, "status", "rolled_back"))
              ),
            else: []

        {Enum.filter([change | rolled_back], &is_tuple/1), :ok}
      end)
    end
  end

  defp rollback_plan(%{head: head, msg: msg}) do
    state = current()
    run = Enum.find(StreamState.list(state, "run"), &(&1["userMessageId"] == msg))

    turn =
      state
      |> StreamState.list("provider-turn")
      |> Enum.find(&(&1["ordinal"] == run["ordinal"]))

    ^head = get_in(turn, ["nativeTurnRef", "nativeId"])
    %{head: head, head_thread: get_in(turn, ["nativeThreadRef", "nativeId"])}
  end

  defp rollback_plan(head), do: %{head: head}

  # The idle sweep lets go of the thread's Claude process.
  def release do
    case Registry.lookup(HalC2.Claude.Registry, @tid) do
      [{pid, _}] ->
        ref = Process.monitor(pid)
        :ok = GenServer.call(pid, :release)

        receive do
          {:DOWN, ^ref, :process, _, _} -> :ok
        after
          @wait_ms -> raise "the runtime never stopped"
        end

      [] ->
        :ok
    end
  end

  # The thread's folder is another from here on.
  def moved(folder) do
    path = folder(folder)

    HalC2.Streams.transact(@tid, :thread, fn stream ->
      {[Orchestration.upsert(stream, "thread", @tid, &Map.put(&1, "worktreePath", path))], :ok}
    end)
  end

  # --- the runtime ------------------------------------------------------------------

  defp send_message(n, text) do
    runs = MapSet.new(StreamState.list(current(), "run"), & &1["id"])

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{n}",
        "text" => text,
        "attachments" => [],
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await(fn ->
      Enum.find_value(StreamState.list(current(), "run"), fn run ->
        if not MapSet.member?(runs, run["id"]), do: run["id"]
      end)
    end)
  end

  # The message a new process would resume at: the provider thread's head.
  defp head do
    case StreamState.list(current(), "provider-thread") do
      [thread] -> get_in(thread, ["nativeConversationHeadRef", "nativeId"])
      [] -> nil
    end
  end

  # The message a rewind to run `ordinal` resumes at: its provider turn's.
  defp turn_head(ordinal) do
    current()
    |> StreamState.list("provider-turn")
    |> Enum.find_value(&(&1["ordinal"] == ordinal && get_in(&1, ["nativeTurnRef", "nativeId"])))
  end

  # The session the last Claude process started resumed (`--resume`).
  defp resume do
    with {:ok, text} <- File.read(System.fetch_env!("FAKE_CLAUDE_ARGV_LOG")),
         [_ | _] = starts <- String.split(text, "\n", trim: true),
         argv = JSON.decode!(List.last(starts)),
         [_, session] <- Enum.drop_while(argv, &(&1 != "--resume")) |> Enum.take(2) do
      session
    else
      _ -> nil
    end
  end

  # How many Claude processes were started resuming a session.
  defp resumes do
    case File.read(System.fetch_env!("FAKE_CLAUDE_ARGV_LOG")) do
      {:ok, text} ->
        text |> String.split("\n", trim: true) |> Enum.count(&("--resume" in JSON.decode!(&1)))

      {:error, :enoent} ->
        0
    end
  end

  # The Claude session the provider thread records, which a new process resumes.
  defp native_session do
    case StreamState.list(current(), "provider-thread") do
      [thread] -> get_in(thread, ["nativeThreadRef", "nativeId"])
      [] -> nil
    end
  end

  defp unconfirmed?(run) do
    current()
    |> StreamState.list("provider-thread")
    |> Enum.any?(&(&1["unconfirmedRunId"] == run))
  end

  defp runtime do
    case Registry.lookup(HalC2.Claude.Registry, @tid) do
      [{pid, _}] -> :sys.get_state(pid)
      [] -> nil
    end
  end

  # Until a runtime holds the thread, and it has answered. The sends waited on the
  # turn itself, so one does once it is there.
  defp sync_runtime(deadline \\ System.monotonic_time(:millisecond) + @wait_ms) do
    case Registry.lookup(HalC2.Claude.Registry, @tid) do
      [{pid, _}] ->
        :sys.get_state(pid)

      [] ->
        if System.monotonic_time(:millisecond) > deadline do
          raise "no Claude runtime holds the thread"
        else
          receive do
          after
            10 -> sync_runtime(deadline)
          end
        end
    end
  end

  # Until run `id` satisfies `done?`; the runtime has handled what led there by then.
  defp await_run(id, done?) do
    await(fn ->
      run = Enum.find(StreamState.list(current(), "run"), &(&1["id"] == id))
      if run && done?.(run), do: tap(run, fn _ -> runtime() end)
    end)
  end

  # Until `fun` gives a value, rechecked on each change to the thread's stream.
  defp await(fun, deadline \\ System.monotonic_time(:millisecond) + @wait_ms) do
    if value = fun.() do
      value
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await(fun, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> raise "never got there"
      end
    end
  end

  defp current, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
end
