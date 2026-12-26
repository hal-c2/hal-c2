defmodule HalC2.CodexHistoryPropTest do
  @moduledoc """
  A state machine over what Codex's own conversation holds as the user goes on and goes
  back in one thread: messages Codex answers, ones it was overloaded on and the MC retried,
  ones the user steered or stopped, messages that start a fresh session, rewinds to the end
  of any kept turn and to the start, also after another rewind, and the app-server starting
  again. It runs on the fake app-server in `test/support/fake_codex.py`, whose threads are
  their rollouts (`FAKE_CODEX_IN_PLACE`), once as a Codex with `thread/revert`, which cuts
  a conversation before the turn it is named, and once as an older one, which counts the
  user's messages from the end.

  The promise: after a rewind the conversation the next message goes to holds the messages
  of the turns kept in it, whichever Codex it is: none after the target, and every one the
  user kept.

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
    rewinds([])
  end

  property "a Codex that only drops turns by count drops exactly those too",
    numtests: HalC2.Prop.numtests(40),
    max_size: 14 do
    rewinds(["FAKE_CODEX_LEGACY", "FAKE_CODEX_NO_REVERT"])
  end

  defp rewinds(env) do
    forall cmds <- commands(__MODULE__) do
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

  # turns: the kept turns, newest first, each `{run ordinal, conversation, the user's
  #   messages in it, whether it completed}`; now: the conversation the next message goes
  #   to; n: the ordinal the next turn's run gets, which no rewind gives back.
  def initial_state, do: %{turns: [], now: 1, n: 1}

  def command(%{turns: turns, n: n}) do
    frequency(
      [
        {4, {:call, __MODULE__, :say, [n]}},
        {2, {:call, __MODULE__, :fresh, [n]}},
        {1, {:call, __MODULE__, :overloaded, [n]}},
        {2, {:call, __MODULE__, :steered, [n]}},
        {1, {:call, __MODULE__, :stopped, [n]}}
      ] ++
        if(turns == [],
          do: [],
          else: [
            {5, {:call, __MODULE__, :rewind, [oneof(targets(turns))]}},
            {1, {:call, __MODULE__, :restart, []}}
          ]
        )
    )
  end

  defp targets(turns), do: [0 | for({ordinal, _, _, true} <- turns, do: ordinal)]

  # Shrinking must not leave a rewind to a turn no longer kept, or a turn out of place.
  def precondition(%{turns: turns}, {:call, _, :rewind, [target]}),
    do: turns != [] and target in targets(turns)

  def precondition(_state, {:call, _, :restart, []}), do: true
  def precondition(state, {:call, _, _, [n]}), do: n == state.n

  def next_state(state, _seen, {:call, _, :restart, []}), do: state

  # A rewind to a turn goes back to the conversation it ran in, one to the start stays in
  # the one the thread is in.
  def next_state(state, _seen, {:call, _, :rewind, [target]}) do
    kept = Enum.drop_while(state.turns, fn {ordinal, _, _, _} -> ordinal > target end)
    now = with [{_, conversation, _, _} | _] <- kept, do: conversation, else: (_ -> state.now)
    %{state | turns: kept, now: now}
  end

  def next_state(state, _seen, {:call, _, kind, [n]}) do
    now = if kind == :fresh, do: n, else: state.now
    turn = {n, now, texts(kind, n), kind not in [:overloaded, :stopped]}
    %{state | turns: [turn | state.turns], now: now, n: n + 1}
  end

  def postcondition(state, {:call, _, kind, _} = call, seen) do
    next = next_state(state, seen, call)

    held =
      for {_, conversation, texts, _} <- Enum.reverse(next.turns),
          conversation == next.now,
          text <- texts,
          do: text

    seen.held == held and (kind != :rewind or match?({:ok, _}, seen.reply))
  end

  defp texts(:steered, n), do: ["wait #{n}", "go left #{n}"]
  defp texts(:stopped, n), do: ["wait #{n}"]
  defp texts(:overloaded, n), do: ["overloaded #{n}"]
  defp texts(_kind, n), do: ["message #{n}"]

  # --- commands ------------------------------------------------------------------

  def say(n), do: turn(:say, n, %{}, fn _run -> :ok end)
  def fresh(n), do: turn(:fresh, n, %{"freshSession" => true}, fn _run -> :ok end)
  def overloaded(n), do: turn(:overloaded, n, %{}, fn _run -> :ok end)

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
    settle_runtime()
    HalC2.Prop.restart_service(HalC2.Codex.Supervisor)
    %{held: held()}
  end

  # --- the real side ---------------------------------------------------------------

  # The turn of message `n`, `during` it done while it runs, and its checkpoint taken.
  defp turn(kind, n, extra, during) do
    id = "message:#{n}"
    [text | _] = texts(kind, n)
    {:ok, _} = send_message(id, text, Map.merge(mode("queue_after_active", nil), extra))
    run = Enum.find(runs(), &(&1["userMessageId"] == id))["id"]
    during.(run)
    await(run, ~w(completed failed interrupted cancelled))
    settle_runtime()
    :ok = Effects.drain(@tid)
    %{held: held()}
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

  # The user's messages in the native thread the next message goes to, as Codex has them.
  defp held do
    [thread] = StreamState.list(current(), "provider-thread")
    native = thread["nativeThreadRef"]["nativeId"]
    files = ["sessions", "*", "*", "*", "rollout-*-#{native}.jsonl"]
    [rollout] = Path.wildcard(Path.join([System.fetch_env!("CODEX_HOME") | files]))

    for line <- File.stream!(rollout),
        %{"payload" => %{"role" => "user", "content" => [%{"text" => text}]}} <-
          [JSON.decode!(line)],
        do: text
  end

  defp await(run, wanted) do
    unless Enum.find(runs(), &(&1["id"] == run))["status"] in wanted do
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
