defmodule HalC2.ServerStopNoticePropTest do
  @moduledoc """
  A state machine over one thread whose runs start, queue behind each other and finish,
  while the MC restarts after losing its process (`Recovery.run/0`) or shuts down cleanly
  first (`Recovery.shut_down/0`), as upstream #27192 and #25603 ask:

  - a run the MC stops while it runs is interrupted, marked with what cut it off
    (`cutOffBy`: "restart" or "shutdown"), and says so in the thread once, as a
    "Server restarted" or "Server shut down" notice, over every later restart too;
  - a queued run that never started stays queued and says nothing;
  - the notices never share an ordinal.

  The runs are written to the stream as the turn writer leaves them, with no provider
  behind them, and the MC takes no automatic actions.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Orchestration.Recovery
  alias HalC2.StreamState

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @thread "t1"

  property "a run the MC cuts off says so once, and a queued one never",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("server-stop-notice")
            Application.put_env(:hal_c2, :auto_actions, false)

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              HalC2.Shell
            ])

            setup()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            Application.delete_env(:hal_c2, :auto_actions)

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

  # runs: the ordinal of the thread's last run; running: the run still running (nil:
  # none); queued: the runs waiting behind it; cut: what cut off each run the MC stopped.
  def initial_state, do: %{runs: 0, running: nil, queued: [], cut: %{}}

  def command(state) do
    frequency(
      [
        {2, {:call, __MODULE__, :restart, []}},
        {2, {:call, __MODULE__, :shut_down, []}}
      ] ++
        if(state.running == nil,
          do: [{4, {:call, __MODULE__, :start, [state.runs + 1]}}],
          else: [
            {2, {:call, __MODULE__, :queue, [state.runs + 1]}},
            {2, {:call, __MODULE__, :finish, [state.running]}}
          ]
        )
    )
  end

  def precondition(state, {:call, _, :start, [n]}),
    do: state.running == nil and n == state.runs + 1

  def precondition(state, {:call, _, :queue, [n]}),
    do: state.running != nil and n == state.runs + 1

  def precondition(state, {:call, _, :finish, [n]}), do: n == state.running
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :start, [n]}), do: %{state | runs: n, running: n}

  def next_state(state, _result, {:call, _, :queue, [n]}),
    do: %{state | runs: n, queued: [n | state.queued]}

  def next_state(state, _result, {:call, _, :finish, _}), do: %{state | running: nil}
  def next_state(state, _result, {:call, _, :restart, _}), do: stop(state, "restart")
  def next_state(state, _result, {:call, _, :shut_down, _}), do: stop(state, "shutdown")

  defp stop(%{running: nil} = state, _by), do: state

  defp stop(state, by),
    do: %{state | running: nil, cut: Map.put(state.cut, state.running, by)}

  def postcondition(state, {:call, _, :restart, _}, seen), do: seen?(stop(state, "restart"), seen)

  def postcondition(state, {:call, _, :shut_down, _}, seen),
    do: seen?(stop(state, "shutdown"), seen)

  def postcondition(_state, _call, _result), do: true

  defp seen?(state, seen) do
    seen.notices == Map.new(state.cut, fn {n, by} -> {n, title(by)} end) and
      seen.cut == state.cut and seen.count == map_size(state.cut) and
      Enum.all?(state.queued, &(seen.status[&1] == "queued")) and
      Enum.all?(Map.keys(state.cut), &(seen.status[&1] == "interrupted")) and
      seen.ordinals == Enum.uniq(seen.ordinals)
  end

  defp title("restart"), do: "Server restarted"
  defp title("shutdown"), do: "Server shut down"

  # --- commands -------------------------------------------------------------------

  # Run `n` starts and reaches its provider.
  def start(n), do: commit(run(n, "running") ++ turn(n))

  # A message is queued behind the running run, as run `n`.
  def queue(n), do: commit(run(n, "queued"))

  # Run `n` finishes.
  def finish(n),
    do:
      commit([
        {"run", "run-#{n}", %{"status" => "completed", "completedAt" => at(n, 5)}},
        {"node", "node-#{n}", %{"status" => "completed"}}
      ])

  # The MC loses its process and boots again.
  def restart, do: boot()

  # The MC stops cleanly (`HalC2.Orchestration.Recovery.Shutdown`), then boots again.
  def shut_down do
    :ok = Recovery.shut_down()
    boot()
  end

  defp boot do
    HalC2.Prop.restart_service(HalC2.Streams)
    HalC2.Streams.flush_shell(@thread)
    Recovery.run()
    :ok = Recovery.continue()
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(@thread))
    runs = StreamState.list(state, "run")

    notices =
      for %{"id" => "turn-item:server-stop:run-" <> n} = item <-
            StreamState.list(state, "turn-item"),
          do: {String.to_integer(n), item}

    %{
      notices: Map.new(notices, fn {n, item} -> {n, item["title"]} end),
      count:
        Enum.count(
          StreamState.list(state, "turn-item"),
          &(&1["type"] == "system_notice" and
              &1["title"] in ["Server restarted", "Server shut down"])
        ),
      ordinals: for({_, item} <- notices, do: item["ordinal"]),
      cut: for(%{"cutOffBy" => by} = run <- runs, into: %{}, do: {run["ordinal"], by}),
      status: Map.new(runs, &{&1["ordinal"], &1["status"]})
    }
  end

  # --- helpers --------------------------------------------------------------------

  defp setup do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @thread,
        "projectId" => "project-1",
        "title" => "Cut off",
        "modelSelection" => %{"instanceId" => "codex", "model" => "m"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })
  end

  defp run(n, status),
    do: [
      {"run", "run-#{n}",
       %{
         "id" => "run-#{n}",
         "threadId" => @thread,
         "ordinal" => n,
         "status" => status,
         "userMessageId" => "msg-#{n}",
         "rootNodeId" => "node-#{n}",
         "activeAttemptId" => "attempt-#{n}",
         "queuePosition" => if(status == "queued", do: n),
         "modelSelection" => %{"instanceId" => "codex", "model" => "m"},
         "requestedAt" => at(n, 0),
         "startedAt" => if(status == "running", do: at(n, 0)),
         "updatedAt" => at(n, 0)
       }}
    ]

  # The root node, attempt and provider turn of a run that reached its provider.
  defp turn(n),
    do: [
      {"node", "node-#{n}", %{"id" => "node-#{n}", "runId" => "run-#{n}", "status" => "running"}},
      {"run-attempt", "attempt-#{n}",
       %{
         "id" => "attempt-#{n}",
         "runId" => "run-#{n}",
         "status" => "running",
         "providerTurnId" => "provider-turn-#{n}"
       }},
      {"provider-turn", "provider-turn-#{n}",
       %{"id" => "provider-turn-#{n}", "runId" => "run-#{n}", "status" => "running"}}
    ]

  defp at(n, minutes),
    do:
      ~U[2026-01-01 00:00:00.000Z]
      |> DateTime.add((n * 20 + minutes) * 60, :second)
      |> DateTime.to_iso8601()

  defp commit(entities) do
    {:ok, _} =
      HalC2.Streams.commit(
        @thread,
        :thread,
        for({kind, id, s} <- entities, do: {kind, id, %{"s" => s}})
      )

    :ok
  end
end
