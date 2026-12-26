defmodule HalC2.IdleReleasePropTest do
  @moduledoc """
  A state machine over the idle check (`HalC2.Orchestration.IdleSessions.check/0`) of one
  thread with a live provider process: turns start and end, leaving subagents (a Claude
  workflow is recorded as one) and commands running in the background, those report
  progress or end, time passes, and the check runs, now and then with a report landing as
  it releases the session.

  The promise: a session is released exactly when it is due, never mid-turn. One with
  nothing left running is due 30 minutes after its last turn; one with work left running
  4 hours after its last turn and after the last report of any subagent still running, so
  a workflow that keeps reporting is never cut off and a silent one is (hal-c2#1180). A
  command reports nothing, and a subagent that ended holds nothing.

  The turns are written to the stream as the turn writer leaves them, the reports by
  `NativeSubagent.progress/3`, and a stand-in process answers the release. Time passes by
  moving every time the thread holds into the past.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration
  alias HalC2.Orchestration.{IdleSessions, NativeSubagent}
  alias HalC2.StreamState

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @thread "t1"
  @idle 30
  @cap 4 * 60
  @times ~w(createdAt requestedAt startedAt completedAt updatedAt)

  defmodule Session do
    use GenServer

    def start(thread_id), do: GenServer.start(__MODULE__, thread_id)

    @impl true
    def init(thread_id) do
      {:ok, _} = Registry.register(HalC2.Claude.Registry, thread_id, nil)
      {:ok, thread_id}
    end

    # As a runtime does, it leaves the registry before it answers: the registry forgets a
    # process that ended a moment later, and a check until then would find it still.
    @impl true
    def handle_call(:release, _from, thread_id) do
      :ok = Registry.unregister(HalC2.Claude.Registry, thread_id)
      {:stop, :normal, :ok, thread_id}
    end
  end

  property "an idle session is released once it is due, its running work's reports counted",
    numtests: HalC2.Prop.numtests(100),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()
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

  # --- model ----------------------------------------------------------------------

  # runs: the ordinal of the last run; running: it still runs; live: the session is up;
  # quiet: minutes since the last turn ended; work: the work left running, as
  # {number, kind, minutes since it last reported}; started: how much work ever was.
  def initial_state,
    do: %{runs: 0, running: false, live: false, quiet: 0, work: [], started: 0}

  def command(%{running: true} = state) do
    frequency([
      {3, {:call, __MODULE__, :end_turn, [state.runs]}},
      {3, {:call, __MODULE__, :start_work, [state.started + 1, kind(), state.runs]}},
      {1, {:call, __MODULE__, :pass, [minutes()]}},
      {1, {:call, __MODULE__, :check, []}}
    ])
  end

  def command(state) do
    frequency(
      [
        {2, {:call, __MODULE__, :start_turn, [state.runs + 1]}},
        {5, {:call, __MODULE__, :pass, [minutes()]}},
        {5, {:call, __MODULE__, :check, []}}
      ] ++
        for(
          {n, kind, _} <- state.work,
          call <-
            [{1, {:call, __MODULE__, :end_work, [n]}}] ++
              if(kind == :subagent,
                do: [
                  {4, {:call, __MODULE__, :report, [n]}},
                  {3, {:call, __MODULE__, :check_reported, [n]}}
                ],
                else: []
              ),
          do: call
        )
    )
  end

  defp kind, do: frequency([{2, :subagent}, {1, :command}])
  defp minutes, do: oneof([10, 29, @idle, 60, 119, @cap - 1, @cap])

  def precondition(state, {:call, _, :start_turn, [n]}),
    do: not state.running and n == state.runs + 1

  def precondition(state, {:call, _, :end_turn, [n]}), do: state.running and n == state.runs

  def precondition(state, {:call, _, :start_work, [n, _, run]}),
    do: state.running and n == state.started + 1 and run == state.runs

  def precondition(state, {:call, _, fun, [n]}) when fun in [:report, :check_reported],
    do: Enum.any?(state.work, &match?({^n, :subagent, _}, &1))

  def precondition(state, {:call, _, :end_work, [n]}),
    do: Enum.any?(state.work, &(elem(&1, 0) == n))

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :start_turn, [n]}),
    do: %{state | runs: n, running: true, live: true, quiet: 0}

  def next_state(state, _result, {:call, _, :end_turn, _}),
    do: %{state | running: false, quiet: 0}

  def next_state(state, _result, {:call, _, :start_work, [n, kind, _]}),
    do: %{state | started: n, work: [{n, kind, 0} | state.work]}

  def next_state(state, _result, {:call, _, fun, [n]}) when fun in [:report, :check_reported],
    do: %{state | work: List.keyreplace(state.work, n, 0, {n, :subagent, 0})}

  def next_state(state, _result, {:call, _, :end_work, [n]}),
    do: %{state | work: List.keydelete(state.work, n, 0)}

  def next_state(state, _result, {:call, _, :pass, [minutes]}) do
    work = for {n, kind, silent} <- state.work, do: {n, kind, silent + minutes}
    %{state | quiet: state.quiet + minutes, work: work}
  end

  # A release ends the work the session left running.
  def next_state(state, _result, {:call, _, :check, _}),
    do: if(due?(state), do: %{state | live: false, work: []}, else: state)

  defp due?(%{live: live, running: running}) when running or not live, do: false
  defp due?(%{work: []} = state), do: state.quiet >= @idle

  defp due?(state) do
    reports = for {_, :subagent, silent} <- state.work, do: silent
    Enum.min([state.quiet | reports]) >= @cap
  end

  def postcondition(state, {:call, _, :check, _}, {released, alive?}) do
    due? = due?(state)
    released == if(due?, do: [@thread], else: []) and alive? == (state.live and not due?)
  end

  # Work that reported meanwhile is at work, whatever the check read before.
  def postcondition(state, {:call, _, :check_reported, _}, result),
    do: result == {[], state.live}

  def postcondition(_state, _call, _result), do: true

  # --- commands -------------------------------------------------------------------

  def start_turn(n) do
    if Registry.lookup(HalC2.Claude.Registry, @thread) == [],
      do: {:ok, _} = Session.start(@thread)

    run = %{"ordinal" => n, "status" => "running", "requestedAt" => now(), "startedAt" => now()}
    commit([{"run", "run-#{n}", run}])
  end

  def end_turn(n),
    do: commit([{"run", "run-#{n}", %{"status" => "completed", "completedAt" => now()}}])

  def start_work(n, kind, run) do
    fields = %{"runId" => "run-#{run}", "status" => "running", "updatedAt" => now()}

    commit(
      case kind do
        :command ->
          item = %{"type" => "command_execution", "input" => "npm run dev"}
          [{"turn-item", "item-#{n}", Map.merge(fields, item)}]

        :subagent ->
          item = %{"type" => "subagent", "title" => "Review every module"}

          [
            {"subagent", "sub-#{n}", Map.put(fields, "origin", "provider_native")},
            {"turn-item", "item-#{n}", Map.merge(fields, item)}
          ]
      end
    )
  end

  def report(n) do
    NativeSubagent.progress(%{thread: @thread, id: "sub-#{n}", item: "item-#{n}"}, "On it")
    :ok
  end

  def end_work(n) do
    ended = %{"status" => "completed", "updatedAt" => now()}

    commit(
      for {kind, id} <- [{"subagent", "sub-#{n}"}, {"turn-item", "item-#{n}"}],
          StreamState.fetch(HalC2.Streams.state(@thread), kind, id),
          do: {kind, id, ended}
    )
  end

  def pass(minutes) do
    state = HalC2.Streams.state(@thread)

    commit(
      for kind <- ~w(thread run subagent turn-item),
          entity <- StreamState.list(state, kind),
          times =
            for(key <- @times, at = entity[key], into: %{}, do: {key, earlier(at, minutes)}),
          times != %{},
          do: {kind, entity["id"], times}
    )
  end

  # Returns the threads released, and whether the session is still up.
  def check do
    HalC2.Streams.flush_shell(@thread)
    released = IdleSessions.check()
    {released, IdleSessions.live?(@thread)}
  end

  # As `check/0`, with subagent `n` reporting as the check releases the session, after all
  # it read to choose it; or right after a check that releases nothing.
  def check_reported(n) do
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :report_at_release, [n]})
    checked = check()
    if Application.get_env(:hal_c2, :streams_hook), do: report_once(n)
    checked
  end

  # The `:streams_hook`, run by whoever is about to call a thread's stream.
  def report_at_release(n, :ensured, @thread) do
    {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)
    if Enum.any?(stack, &match?({Orchestration, :release_session, _, _}, &1)), do: report_once(n)
  end

  def report_at_release(_n, _stage, _stream_id), do: :ok

  defp report_once(n) do
    Application.delete_env(:hal_c2, :streams_hook)
    report(n)
  end

  # --- helpers --------------------------------------------------------------------

  defp start_case do
    Application.delete_env(:hal_c2, :streams_hook)
    home = HalC2.Prop.scratch_home("idle-release")

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      {Registry, keys: :unique, name: HalC2.Claude.Registry},
      IdleSessions
    ])

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @thread,
        "projectId" => "project-1",
        "title" => "Idle",
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "sonnet"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })
  end

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp earlier(at, minutes) do
    {:ok, time, _} = DateTime.from_iso8601(at)
    time |> DateTime.add(-minutes, :minute) |> DateTime.to_iso8601()
  end

  defp commit([]), do: :ok

  defp commit(entities) do
    changes = for {kind, id, s} <- entities, do: {kind, id, %{"s" => Map.put(s, "id", id)}}
    {:ok, _} = HalC2.Streams.commit(@thread, :thread, changes)
    :ok
  end
end
