defmodule HalC2.ClaudeIdleCompactionPropTest do
  @moduledoc """
  A state machine over idle compaction (`HalC2.Claude.IdleCompaction`) for one Claude
  thread on the fake CLI in `test/support/fake_claude.py`: the user sends a turn whose
  answer wrote an hour's prompt cache over a long history ("cache 1h"), or a short one
  that reported no cache; the user picks when idle threads compact; the sweep runs
  early, two minutes or less before the cache expires, or after it expired; and the MC
  restarts.

  The promise: a thread is compacted only set to compact before the cache expires,
  only in the two minutes before the cache of its latest turn expires, and only once
  for that turn, across restarts too; a turn after it, the compaction's own included,
  ends the opportunity.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Claude.IdleCompaction
  alias HalC2.Orchestration.Recovery

  import HalC2.Projection.JS, only: [epoch_ms: 1]

  @moduletag timeout: :infinity

  @tid "idle-claude"
  @fake_claude Path.expand("../../test/support/fake_claude.py", __DIR__)
  @wait_ms 15_000
  @selection %{"instanceId" => "claudeAgent", "model" => "claude-haiku-4-5"}
  @active ~w(preparing queued starting running waiting)

  setup_all do
    HalC2.Prop.trap_real_clis(claude_command: ["python3", "-u", @fake_claude])
  end

  property "an idle Claude thread is compacted once, only just before its cache expires",
    numtests: HalC2.Prop.numtests(30),
    max_size: 14 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            Recovery.leaving(false)
            stop_runtime()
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

  defp start do
    home = HalC2.Prop.scratch_home("idle-compaction")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    prompts = Path.join(home, "prompts.log")
    Process.put(:prompts, prompts)
    Process.delete(:expires)

    HalC2.Prop.put_env(:claude_command, [
      "env",
      "FAKE_CLAUDE_PROMPT_LOG=#{prompts}",
      "python3",
      "-u",
      @fake_claude
    ])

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

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => @tid,
        "modelSelection" => @selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
    :ok
  end

  # --- model ----------------------------------------------------------------------

  # mode: the user's choice. due: the thread's latest turn is a long one whose cache
  # has not been compacted. compactions: the compactions sent, each of which reaches
  # Claude once.
  def initial_state, do: %{mode: "onReturn", due: false, compactions: 0}

  # Weighted toward a compaction coming due (set to compact before expiry, a cached
  # turn, a sweep in the window), which a uniform pick rarely puts in order.
  def command(_state) do
    frequency([
      {3, {:call, __MODULE__, :turn, [frequency([{3, true}, {1, false}])]}},
      {2,
       {:call, __MODULE__, :set_mode,
        [frequency([{3, "beforeCacheExpires"}, {1, "onReturn"}, {1, "off"}])]}},
      {5, {:call, __MODULE__, :sweep, [frequency([{3, :due}, {1, :early}, {1, :expired}])]}},
      {1, {:call, __MODULE__, :restart, []}}
    ])
  end

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :turn, [cached]}), do: %{state | due: cached}
  def next_state(state, _result, {:call, _, :set_mode, [mode]}), do: %{state | mode: mode}

  def next_state(state, _result, {:call, _, :sweep, [at]}) do
    if compacts?(state, at),
      do: %{state | due: false, compactions: state.compactions + 1},
      else: state
  end

  def next_state(state, _result, {:call, _, :restart, []}), do: state

  defp compacts?(state, at), do: state.due and state.mode == "beforeCacheExpires" and at == :due

  # Every command answers how many compactions the timeline shows and Claude got; a
  # sweep also how many it sent.
  def postcondition(state, {:call, _, :sweep, [at]} = call, seen) do
    seen.sent == if(compacts?(state, at), do: 1, else: 0) and
      compacted?(next_state(state, nil, call), seen)
  end

  def postcondition(state, call, seen), do: compacted?(next_state(state, nil, call), seen)

  defp compacted?(state, seen),
    do: seen.compactions == state.compactions and seen.prompts == state.compactions

  # --- commands ---------------------------------------------------------------------

  def turn(cached) do
    text = if cached, do: "hello cache 1h", else: "hello"

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{System.unique_integer([:positive])}",
        "text" => text,
        "attachments" => [],
        "modelSelection" => @selection,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    settled()
    if expires = latest_expires(), do: Process.put(:expires, expires)
    observed()
  end

  def set_mode(mode) do
    {settings, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "idleCompaction", mode), version)
    observed()
  end

  def sweep(at) do
    :ok = HalC2.Streams.flush_shell(@tid)
    sent = for %{"threadId" => @tid} <- IdleCompaction.sweep(clock(at)), do: :compact
    settled()
    Map.put(observed(), :sent, length(sent))
  end

  # The MC stops and starts again: Claude's process goes, the streams come back from
  # the store, and boot recovery settles what was left. Nothing about a compaction to
  # come was kept but the thread's own runs and usage.
  def restart do
    Recovery.leaving(true)
    stop_runtime()
    HalC2.Prop.restart_service(HalC2.Codex.Supervisor)
    HalC2.Prop.restart_service(HalC2.Orchestration.TurnWatch)
    HalC2.Prop.restart_service(HalC2.Streams)
    _ = :sys.get_state(HalC2.Shell)
    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
    Recovery.run()
    Recovery.continue()
    settled()
    observed()
  end

  # --- the real side ----------------------------------------------------------------

  # Three minutes before, a minute before, or a second after the latest cache expires.
  defp clock(at) do
    expires = Process.get(:expires) || System.system_time(:millisecond) + 3_600_000
    %{early: expires - 180_000, due: expires - 60_000, expired: expires + 1_000}[at]
  end

  # When the cache written last expires; a turn that wrote none leaves it as it was.
  defp latest_expires do
    current()
    |> StreamState.list("provider-turn")
    |> Enum.map(&epoch_ms(get_in(&1, ["tokenUsage", "promptCacheExpiresAt"])))
    |> Enum.filter(&is_integer/1)
    |> Enum.max(fn -> nil end)
  end

  # The compactions the timeline shows, and those Claude got.
  defp observed do
    compactions =
      current()
      |> StreamState.list("message")
      |> Enum.count(&(&1["role"] == "user" and &1["text"] == "/compact"))

    prompts =
      case File.read(Process.get(:prompts)) do
        {:ok, log} -> log |> String.split("\n", trim: true) |> Enum.count(&(&1 =~ "/compact"))
        {:error, _} -> 0
      end

    %{compactions: compactions, prompts: prompts}
  end

  # Until the thread has nothing running or queued.
  defp settled(deadline \\ System.monotonic_time(:millisecond) + @wait_ms) do
    runs = StreamState.list(current(), "run")

    if Enum.any?(runs, &(&1["status"] in @active)) do
      receive do
        {:hal_c2_stream, @tid, _} -> settled(deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          raise "the thread never settled: #{inspect(Enum.map(runs, & &1["status"]))}"
      end
    else
      :ok
    end
  end

  defp stop_runtime do
    case Registry.lookup(HalC2.Claude.Registry, @tid) do
      [{pid, _}] ->
        ref = Process.monitor(pid)
        GenServer.stop(pid, :shutdown)
        assert_receive {:DOWN, ^ref, :process, _, _}, @wait_ms

      [] ->
        :ok
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  defp current, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
end
