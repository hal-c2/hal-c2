defmodule HalC2.CodexHistoryPropTest do
  @moduledoc """
  A state machine over what Codex's own conversation holds as the user goes on and goes
  back in one thread: messages Codex answers, ones it was overloaded on and the MC retried,
  ones the user steered or stopped, messages that start a fresh session, ones Claude
  answers, a `/goal` that sends Codex nothing, rewinds to the end of any kept turn and to
  the start, also after another rewind, the app-server starting again, and starting again
  without the conversation. It runs on the fake app-server in `test/support/fake_codex.py`,
  whose threads are their rollouts (`FAKE_CODEX_IN_PLACE`), as each Codex there is: one
  with `thread/revert`, which cuts a conversation before the turn it is named; an older
  one, which counts the user's messages from the end; and one from before
  `thread/inject_items`, which takes a handed-over conversation only in front of a message.

  The promises:

  - After a rewind the conversation the next message goes to holds the messages of the
    turns kept in it, whichever Codex it is: none after the target, and every one the user
    kept.
  - A new conversation holds the whole thread before its first message, once, however many
    starts Codex refused before it, as history Codex was given or, where it cannot take
    that, in front of the message. One already going gets what it missed in front of the
    message, once. The message itself is what the user wrote.

  `HalC2.CodexRollbackPropTest` has which conversation that is, and rewinds that fail
  part way.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.Effects

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "codex-history-thread"
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @wait_ms 15_000

  setup_all do
    HalC2.Prop.trap_real_clis(codex_command: ["python3", "-u", @fake_codex])
  end

  property "a rewind drops exactly the turns after its target from Codex's conversation",
    numtests: HalC2.Prop.numtests(40),
    max_size: 14 do
    histories([], true)
  end

  property "a Codex that only drops turns by count drops exactly those too",
    numtests: HalC2.Prop.numtests(40),
    max_size: 14 do
    histories(["FAKE_CODEX_LEGACY", "FAKE_CODEX_NO_REVERT"], true)
  end

  property "a Codex that cannot be given a conversation has it in front of the message",
    numtests: HalC2.Prop.numtests(40),
    max_size: 14 do
    histories(["FAKE_CODEX_LEGACY", "FAKE_CODEX_NO_REVERT", "FAKE_CODEX_NO_INJECT"], false)
  end

  defp histories(env, gives) do
    forall cmds <- commands(__MODULE__, %{initial_state() | gives: gives}) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start(env)
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp start(env) do
    home = HalC2.Prop.scratch_home("codex-history")
    work = Path.join(home, "work")
    for dir <- [work, Path.join(home, "codex")], do: File.mkdir_p!(dir)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    HalC2.Prop.put_env(:codex_command, ["python3", "-u", @fake_codex])
    HalC2.Prop.put_env(:codex_overload_retry_ms, 0)
    HalC2.Prop.put_system_env("CODEX_HOME", Path.join(home, "codex"))
    # No conversation here is ever full.
    HalC2.Prop.put_system_env("FAKE_CODEX_REPORT_USAGE", "1000")
    HalC2.Prop.put_system_env("CLAUDE_CONFIG_DIR", Path.join(home, "claude"))
    HalC2.Prop.put_system_env("FAKE_CODEX_REJECT_INJECT_FILE", Path.join(home, "no-history"))
    HalC2.Prop.put_system_env("FAKE_CODEX_REFUSE_START", Path.join(home, "no-start"))

    for name <- ["FAKE_SESSIONS", "FAKE_CODEX_IN_PLACE", "FAKE_CODEX_PROCESS_TURN_IDS" | env],
        do: HalC2.Prop.put_system_env(name, "1")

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

  # turns: the kept turns, newest first, each with its run's ordinal `n`, whose it was
  #   (`agent`), the conversation of Codex's it is `in`, what the user `said`, what that
  #   conversation `holds` of it, whether a rewind can go to its end (`target`) and
  #   whether it started a `fresh` session; now: the conversation the next message goes
  #   to, nil for one yet to be opened; n: the ordinal the next turn's run gets, which
  #   no rewind gives back; gives: whether this Codex can be given a conversation as
  #   history; goals: how many `/goal`s ran since Codex last said how full its
  #   conversation is. The MC keeps room for an answer to each, so a third would have it
  #   start a new conversation. lost: whether the last one it had is gone from Codex, so
  #   that the next message has the whole thread to hand.
  def initial_state, do: %{turns: [], now: nil, n: 1, gives: true, goals: 0, lost: false}

  def command(%{turns: turns, n: n} = state) do
    frequency(
      [
        {4, {:call, __MODULE__, :say, [n]}},
        {2, {:call, __MODULE__, :fresh, [n]}},
        {1, {:call, __MODULE__, :overloaded, [n]}},
        {2, {:call, __MODULE__, :steered, [n]}},
        {1, {:call, __MODULE__, :stopped, [n]}},
        {3, {:call, __MODULE__, :claude, [n]}},
        {if(state.goals < 2, do: 1, else: 0), {:call, __MODULE__, :goal, [n]}}
      ] ++
        if(hands?(state),
          do: [
            {3, {:call, __MODULE__, :refused, [n]}},
            {if(state.gives, do: 3, else: 0), {:call, __MODULE__, :history_refused, [n]}}
          ],
          else: []
        ) ++
        if(rewinds?(state),
          do: [{6, {:call, __MODULE__, :rewind, [oneof(targets(turns))]}}],
          else: []
        ) ++
        if(state.now,
          do: [{1, {:call, __MODULE__, :restart, []}}, {1, {:call, __MODULE__, :lost, []}}],
          else: []
        )
    )
  end

  defp targets(turns), do: [0 | for(%{target: true, n: n} <- turns, do: n)]

  # Whether the next message opens a conversation that is handed the thread.
  defp hands?(state), do: state.now == nil and state.turns != []

  # A rewind is Codex's to make when it had the last turn.
  defp rewinds?(state), do: state.now != nil and match?([%{agent: :codex} | _], state.turns)

  # Shrinking must not leave a rewind to a turn no longer kept, or a turn out of place.
  def precondition(state, {:call, _, :rewind, [target]}),
    do: rewinds?(state) and target in targets(state.turns)

  def precondition(state, {:call, _, kind, []}) when kind in [:restart, :lost],
    do: state.now != nil

  def precondition(state, {:call, _, :goal, [n]}), do: n == state.n and state.goals < 2
  def precondition(state, {:call, _, :refused, [n]}), do: n == state.n and hands?(state)

  def precondition(state, {:call, _, :history_refused, [n]}),
    do: n == state.n and hands?(state) and state.gives

  def precondition(state, {:call, _, _, [n]}), do: n == state.n

  def next_state(state, _seen, {:call, _, :restart, []}), do: state

  # No rewind goes back to a conversation Codex no longer has.
  def next_state(state, _seen, {:call, _, :lost, []}) do
    turns = for turn <- state.turns, do: %{turn | target: turn.target and turn.in != state.now}
    %{state | turns: turns, now: nil, lost: true}
  end

  # A rewind to a turn goes back to the conversation it ran in, one to the start stays in
  # the one the thread is in, unless that one was given a conversation, which Codex cannot
  # take back.
  def next_state(state, _seen, {:call, _, :rewind, [target]}) do
    {dropped, kept} = Enum.split_while(state.turns, &(&1.n > target))
    given? = &(&1.in == state.now and match?([{:given, _} | _], &1.holds))

    now =
      case Enum.find(kept, & &1.target) do
        %{in: conversation} -> conversation
        nil -> if(not Enum.any?(dropped, given?), do: state.now)
      end

    %{state | turns: kept, now: now}
  end

  def next_state(state, _seen, {:call, _, kind, [n]}) do
    # A bare `/goal` is said to the MC, whose answer alone is told.
    said = if kind == :goal, do: [], else: texts(kind, n)

    turn = %{
      n: n,
      agent: :codex,
      in: state.now,
      said: said,
      holds: [],
      target: false,
      fresh: kind == :fresh
    }

    {turn, now} =
      case kind do
        :claude ->
          {%{turn | agent: :claude}, state.now}

        # It hands nothing over. What it was to hand goes to a new conversation, with the
        # rest of the thread, as does a thread whose conversation Codex lost, empty or not.
        :goal ->
          hands? = hands?(state) or state.lost or missed(state) != []
          now = if hands?, do: nil, else: state.now || n
          {%{turn | in: now}, now}

        kind when kind in [:refused, :history_refused] ->
          {turn, nil}

        :fresh ->
          {%{turn | in: n, holds: said, target: true}, n}

        _ ->
          now = state.now || n
          target = kind not in [:overloaded, :stopped]
          {%{turn | in: now, holds: holds(state, said), target: target}, now}
      end

    goals =
      case kind do
        :goal -> state.goals + 1
        :claude -> state.goals
        _ -> 0
      end

    lost = state.lost and now == nil
    %{state | turns: [turn | state.turns], now: now, n: n + 1, goals: goals, lost: lost}
  end

  # What a message leaves in the conversation it goes to: what the user wrote, after what
  # that conversation has not got of the thread.
  defp holds(%{now: nil, turns: []}, said), do: said

  defp holds(%{now: nil, turns: turns, gives: true}, said),
    do: [{:given, turns |> since_fresh() |> said()} | said]

  defp holds(%{now: nil, turns: turns}, [text | rest]),
    do: [{:ahead, turns |> since_fresh() |> said(), text} | rest]

  defp holds(state, [text | rest] = said) do
    case missed(state) do
      [] -> said
      missed -> [{:ahead, missed, text} | rest]
    end
  end

  # What the user said to Claude since the conversation last got a message.
  defp missed(%{turns: turns}) do
    turns |> Enum.take_while(&(&1.holds == [])) |> Enum.filter(&(&1.agent == :claude)) |> said()
  end

  defp said(turns), do: turns |> Enum.reverse() |> Enum.flat_map(& &1.said)

  # The turns a new conversation is handed: a fresh session left those before it behind.
  defp since_fresh(turns) do
    case Enum.split_while(turns, &(not &1.fresh)) do
      {since, [fresh | _]} -> since ++ [fresh]
      {since, []} -> since
    end
  end

  def postcondition(state, {:call, _, kind, _} = call, seen) do
    next = next_state(state, seen, call)

    held =
      for turn <- Enum.reverse(next.turns), turn.in == next.now, entry <- turn.holds, do: entry

    # What an abandoned conversation holds is no matter: no message goes to it.
    (next.now == nil or seen.held == held) and ended?(kind, seen)
  end

  defp ended?(:rewind, seen), do: match?({:ok, _}, seen.reply)
  defp ended?(kind, _seen) when kind in [:restart, :lost], do: true
  defp ended?(:stopped, seen), do: seen.status == "interrupted"
  defp ended?(:overloaded, _seen), do: true
  defp ended?(kind, seen) when kind in [:refused, :history_refused], do: seen.status == "failed"
  defp ended?(_kind, seen), do: seen.status == "completed"

  defp texts(:steered, n), do: ["wait #{n}", "go left #{n}"]
  defp texts(:stopped, n), do: ["wait #{n}"]
  defp texts(:overloaded, n), do: ["overloaded #{n}"]
  defp texts(:goal, _n), do: ["/goal"]
  defp texts(_kind, n), do: ["message #{n}"]

  # --- commands ------------------------------------------------------------------

  def say(n), do: turn(:say, n, %{}, fn _run -> :ok end)
  def fresh(n), do: turn(:fresh, n, %{"freshSession" => true}, fn _run -> :ok end)
  def overloaded(n), do: turn(:overloaded, n, %{}, fn _run -> :ok end)
  def goal(n), do: turn(:goal, n, %{}, fn _run -> :ok end)

  def claude(n) do
    selection = %{"instanceId" => "claudeAgent", "model" => "claude-haiku-4-5"}
    turn(:claude, n, %{"modelSelection" => selection}, fn _run -> :ok end)
  end

  # Codex refuses the history it is given, or the turn after it.
  def history_refused(n), do: refusing("FAKE_CODEX_REJECT_INJECT_FILE", :history_refused, n)
  def refused(n), do: refusing("FAKE_CODEX_REFUSE_START", :refused, n)

  defp refusing(name, kind, n) do
    file = System.fetch_env!(name)
    File.write!(file, "not now")
    seen = turn(kind, n, %{}, fn _run -> :ok end)
    File.rm(file)
    seen
  end

  def steered(n) do
    turn(:steered, n, %{}, fn run ->
      await(run, ["running"])
      [_, steer] = texts(:steered, n)
      {:ok, _} = send_message("steer:#{n}", steer, mode("steer_active", run))
    end)
  end

  def stopped(n) do
    turn(:stopped, n, %{}, fn run ->
      await(run, ["running"])

      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "run.interrupt",
          "threadId" => @tid,
          "runId" => run
        })
    end)
  end

  def rewind(target) do
    scope = HalC2.Checkpoint.scope_id(@tid)

    reply =
      Orchestration.dispatch(%{
        "type" => "checkpoint.rollback",
        "threadId" => @tid,
        "scopeId" => scope,
        "checkpointId" => HalC2.Checkpoint.checkpoint_id(scope, target),
        "restoreFiles" => false
      })

    %{reply: reply, held: held()}
  end

  # The app-server stops, and the next turn or rewind starts another.
  def restart do
    stop_codex()
    %{held: held()}
  end

  # As `restart/0`, with the conversation gone from Codex's home.
  def lost do
    stop_codex()
    for file <- rollouts(), do: File.rm!(file)
    %{}
  end

  defp stop_codex do
    settle_runtime()
    HalC2.Prop.restart_service(HalC2.Codex.Supervisor)
  end

  # --- the real side ---------------------------------------------------------------

  # The turn of message `n`, `during` it done while it runs, and its checkpoint taken.
  defp turn(kind, n, extra, during) do
    id = "message:#{n}"
    [text | _] = texts(kind, n)
    codex = %{"modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}}

    {:ok, _} =
      send_message(
        id,
        text,
        "queue_after_active" |> mode(nil) |> Map.merge(codex) |> Map.merge(extra)
      )

    run = Enum.find(runs(), &(&1["userMessageId"] == id))["id"]
    during.(run)
    status = await(run, ~w(completed failed interrupted cancelled))
    settle_runtime()
    :ok = Effects.drain(@tid)
    %{held: held(), status: status}
  end

  defp send_message(id, text, extra) do
    %{
      "type" => "message.dispatch",
      "threadId" => @tid,
      "messageId" => id,
      "text" => text,
      "attachments" => []
    }
    |> Map.merge(extra)
    |> Orchestration.dispatch()
  end

  defp mode(type, nil), do: %{"dispatchMode" => %{"type" => type}}
  defp mode(type, run), do: %{"dispatchMode" => %{"type" => type, "targetRunId" => run}}

  # The user's side of the native thread the next message goes to, as Codex has it: the
  # messages, `{:given, said}` for a conversation it was given and `{:ahead, said, text}`
  # for one in front of a message, `said` being what the user said in it.
  defp held do
    for file <- rollouts(),
        line <- File.stream!(file),
        %{"payload" => %{"role" => "user", "content" => [%{"text" => text}]}} <-
          [JSON.decode!(line)] do
      case String.split(text, "</conversation_history>") do
        [text] -> text
        [conversation, "</external_conversation>"] -> {:given, users(conversation)}
        [conversation, "\n\n" <> text] -> {:ahead, users(conversation), text}
      end
    end
  end

  defp users(conversation),
    do: for([_, text] <- Regex.scan(~r/^User: (.*)$/m, conversation), do: text)

  defp rollouts do
    threads = StreamState.list(current(), "provider-thread")

    case Enum.find(threads, &(&1["driver"] == "codex")) do
      %{"nativeThreadRef" => %{"nativeId" => native}} ->
        files = ["sessions", "*", "*", "*", "rollout-*-#{native}.jsonl"]
        Path.wildcard(Path.join([System.fetch_env!("CODEX_HOME") | files]))

      _ ->
        []
    end
  end

  defp await(run, wanted) do
    status = Enum.find(runs(), &(&1["id"] == run))["status"]

    if status in wanted do
      status
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await(run, wanted)
      after
        @wait_ms -> raise("the run never was #{Enum.join(wanted, " or ")}")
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

  defp runs, do: StreamState.list(current(), "run")
  defp current, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
end
