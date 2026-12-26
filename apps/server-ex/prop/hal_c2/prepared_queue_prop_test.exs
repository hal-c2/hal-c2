defmodule HalC2.PreparedQueuePropTest do
  @moduledoc """
  A thread's first run waits for its worktree (`Orchestration.fail_prepared/5`,
  `retry_prepared/2`), with the user's messages queued behind it. A run that ends
  without its worktree (`hold_queue: true`), or that the user stops before its agent
  starts (`run.interrupt`, no provider asked), holds the queue, and a message the user
  queues meanwhile is held too, so none runs in the project's own checkout. The user
  can take a follow-up out of the queue at any point. A retry is taken only while no
  other run ever started (queued, or cancelled from the queue), and frees the ones
  still queued to follow it again. No run starts while the first one waits or ended
  this way. Progress (`prepared-run.progress`) is taken only while the run waits. A
  setup's release that comes after the run ended (`WorktreeSetup.release/2`) changes
  nothing, and after a stop it says so, so the setup ends as cancelled, not failed.
  Archiving the thread while its run waits cancels the run and the queue behind it,
  and a release after says it was stopped, as after the user's stop; a run the setup
  itself cancelled is not stopped, and its release fails.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity

  @thread "t1"

  property "a prepared run's end holds the queue behind it and its retry frees it",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("prepared-queue")

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              HalC2.Shell,
              HalC2.Orchestration.TurnWatch
            ])

            {:ok, _} =
              Orchestration.dispatch(%{
                "type" => "thread.create",
                "threadId" => @thread,
                "projectId" => "project-1",
                "title" => "Cart totals",
                "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
                "runtimeMode" => "full-access",
                "interactionMode" => "default"
              })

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

  # first: the message whose run waits for the worktree, once sent;
  # runs: msg -> %{status, held}, the queued ones the user's follow-ups.
  # archived: the thread was archived, after which only the setup's late release comes.
  def initial_state, do: %{first: nil, runs: %{}, next: 1, archived: false}

  def command(%{first: nil, next: next}),
    do: {:call, __MODULE__, :prepare, ["m#{next}"]}

  def command(%{archived: true, first: first}), do: {:call, __MODULE__, :release, [first]}

  def command(%{first: first, next: next} = state) do
    frequency([
      {4, {:call, __MODULE__, :follow_up, ["m#{next}"]}},
      {1, {:call, __MODULE__, :cancel_queued, [queued_message(state)]}},
      {2, {:call, __MODULE__, :fail, [first, boolean()]}},
      {1, {:call, __MODULE__, :cancel, [first]}},
      {1, {:call, __MODULE__, :interrupt, [first]}},
      {1, {:call, __MODULE__, :progress, [first, elements(["worktree", "setup"])]}},
      {1, {:call, __MODULE__, :release, [first]}},
      {1, {:call, __MODULE__, :archive, [first]}},
      {2, {:call, __MODULE__, :retry, [first]}}
    ])
  end

  def precondition(%{first: first}, {:call, _, :prepare, _}), do: first == nil

  def precondition(%{archived: true}, {:call, _, fun, _}), do: fun == :release

  # The archive of a thread whose run waits for its workspace (Upstream #20073).
  def precondition(state, {:call, _, :archive, _}), do: preparing?(state)

  # Only while nothing could start it: a run is waiting, or the queue is held.
  def precondition(state, {:call, _, :follow_up, _}),
    do: preparing?(state) or held?(state)

  # Without a hold, the queue would start in the project's checkout; the MC never
  # ends a run that way with messages queued (`WorktreeSetup.failed/4`).
  def precondition(state, {:call, _, :fail, [_, false]}), do: queued(state) == []

  def precondition(state, {:call, _, :cancel_queued, [msg]}),
    do: state.runs[msg][:status] == "queued"

  def precondition(state, {:call, _, :interrupt, _}), do: preparing?(state)

  # A release while the run waits starts its agent, which this model has none of.
  def precondition(state, {:call, _, :release, _}), do: not preparing?(state)

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :prepare, [msg]}),
    do: %{state | first: msg, next: state.next + 1, runs: %{msg => %{status: "preparing"}}}

  def next_state(state, _result, {:call, _, :follow_up, [msg]}),
    do: %{
      state
      | next: state.next + 1,
        runs: Map.put(state.runs, msg, %{status: "queued", held: held?(state)})
    }

  def next_state(state, _result, {:call, _, :fail, [first, hold]}),
    do: ended(state, first, "failed", hold)

  def next_state(state, _result, {:call, _, :cancel, [first]}),
    do: ended(state, first, "cancelled", true)

  def next_state(state, _result, {:call, _, :interrupt, [first]}),
    do: ended(state, first, "interrupted", true)

  def next_state(state, _result, {:call, _, :archive, [first]}) do
    runs =
      Map.new(state.runs, fn
        {^first, _} -> {first, %{status: "cancelled"}}
        {msg, %{status: "queued"}} -> {msg, %{status: "cancelled"}}
        other -> other
      end)

    %{state | runs: runs, archived: true}
  end

  def next_state(state, _result, {:call, _, :progress, _}), do: state
  def next_state(state, _result, {:call, _, :release, _}), do: state

  def next_state(state, _result, {:call, _, :cancel_queued, [msg]}),
    do: put_in(state.runs[msg], %{status: "cancelled"})

  def next_state(state, _result, {:call, _, :retry, [first]}) do
    if retryable?(state) do
      runs =
        Map.new(state.runs, fn
          {^first, run} -> {first, %{run | status: "preparing"}}
          {msg, %{status: "queued"} = run} -> {msg, %{run | held: false}}
          other -> other
        end)

      %{state | runs: runs}
    else
      state
    end
  end

  def postcondition(state, {:call, _, kind, _} = call, result)
      when kind in [:prepare, :follow_up],
      do: match?({:ok, _}, result) and matches?(next_state(state, result, call))

  def postcondition(state, {:call, _, :cancel_queued, _} = call, result),
    do: match?({:ok, _}, result) and matches?(next_state(state, result, call))

  # A stop for a run that ended is not this model's: no provider runs here to answer it.
  def postcondition(state, {:call, _, :interrupt, [first]} = call, result) do
    match?({:ok, _}, result) and matches?(next_state(state, result, call)) and
      interrupted_before_start?(first)
  end

  def postcondition(state, {:call, _, :archive, _} = call, result),
    do: match?({:ok, _}, result) and matches?(next_state(state, result, call))

  # The run stays as it ended; one the user stopped, or the archive cancelled, is not a
  # failed setup.
  def postcondition(%{first: first, runs: runs} = state, {:call, _, :release, _} = call, result) do
    stopped = runs[first][:status] == "interrupted" or state.archived
    expected = if stopped, do: :interrupted, else: :error

    if(match?({:error, _}, result), do: :error, else: result) == expected and
      matches?(next_state(state, result, call))
  end

  def postcondition(state, {:call, _, kind, _} = call, result)
      when kind in [:fail, :cancel, :progress] do
    expected = if preparing?(state), do: :ok, else: :error
    elem_or(result) == expected and matches?(next_state(state, result, call))
  end

  def postcondition(state, {:call, _, :retry, _} = call, result) do
    expected = if retryable?(state), do: :ok, else: :error
    elem_or(result) == expected and matches?(next_state(state, result, call))
  end

  defp ended(state, first, status, hold) do
    if preparing?(state) do
      runs =
        Map.new(state.runs, fn
          {^first, run} -> {first, %{run | status: status}}
          {msg, %{status: "queued"} = run} -> {msg, %{run | held: run.held or hold}}
          other -> other
        end)

      %{state | runs: runs}
    else
      state
    end
  end

  # The stop's result says the agent never started, the preparation item shows it, and the
  # run says its agent never got the message.
  defp interrupted_before_start?(msg) do
    run_id = run_id(msg)
    items = StreamState.get(stream(), "turn-item")

    match?(
      %{"message" => "Run interrupted before provider start"},
      items["turn-item:run:#{run_id}:signal:interrupt-result"]
    ) and
      match?(
        %{"status" => "interrupted", "title" => "Workspace preparation interrupted"},
        items["turn-item:workspace-preparation:#{run_id}"]
      ) and
      match?(%{"unsent" => true}, HalC2.Streams.get(@thread, "run", run_id))
  end

  defp preparing?(%{first: first, runs: runs}), do: runs[first][:status] == "preparing"
  defp held?(state), do: Enum.any?(queued(state), & &1.held)
  defp queued(state), do: for({_, %{status: "queued"} = run} <- state.runs, do: run)

  # The first failed and no other run started: each is queued or was cancelled there.
  defp retryable?(%{first: first, runs: runs}),
    do:
      runs[first][:status] == "failed" and
        Enum.all?(Map.delete(runs, first), fn {_, run} ->
          run.status in ["queued", "cancelled"]
        end)

  # A queued follow-up, or a message that is not one (refused by the precondition).
  defp queued_message(state) do
    case for({msg, %{status: "queued"}} <- state.runs, do: msg) do
      [] -> "none"
      queued -> elements(queued)
    end
  end

  defp elem_or(:ok), do: :ok
  defp elem_or({:ok, _}), do: :ok
  defp elem_or({:error, _}), do: :error

  # The thread's runs, by their message, are the model's: none started, and the
  # queued ones held exactly when the model holds them.
  defp matches?(%{runs: expected}) do
    actual =
      for run <- StreamState.list(stream(), "run"), into: %{} do
        shown =
          if run["status"] == "queued",
            do: %{status: "queued", held: run["queueHeld"] == true},
            else: %{status: run["status"]}

        {run["userMessageId"], shown}
      end

    actual == Map.new(expected, fn {msg, run} -> {msg, Map.take(run, [:status, :held])} end)
  end

  # --- commands -------------------------------------------------------------------

  # The first message, as a new worktree thread records it with the thread
  # (`Orchestration.launch_thread/2`): decided, its run left to `HalC2.WorktreeSetup`.
  def prepare(msg) do
    command = message(msg, "defer_start")
    HalC2.Streams.transact(@thread, :thread, &Orchestration.decide_dispatch(&1, @thread, command))
  end

  def follow_up(msg), do: Orchestration.dispatch(message(msg, "queue_after_active"))

  def fail(msg, hold) do
    Orchestration.fail_prepared(@thread, run_id(msg), "failed", %{"message" => "no worktree"},
      hold_queue: hold
    )
  end

  def cancel(msg),
    do: Orchestration.fail_prepared(@thread, run_id(msg), "cancelled", nil, hold_queue: true)

  def retry(msg), do: Orchestration.retry_prepared(@thread, run_id(msg))

  # The user's stop while the run waits for its worktree.
  def interrupt(msg),
    do:
      Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => @thread,
        "runId" => run_id(msg)
      })

  def progress(msg, phase), do: Orchestration.progress_prepared(@thread, run_id(msg), phase)

  def archive(_msg),
    do: Orchestration.dispatch(%{"type" => "thread.archive", "threadId" => @thread})

  # The setup worker's last step, come late.
  def release(msg), do: HalC2.WorktreeSetup.release(@thread, run_id(msg))

  # The composer's remove on a queued message.
  def cancel_queued(msg),
    do:
      Orchestration.dispatch(%{
        "type" => "queued-run.cancel",
        "threadId" => @thread,
        "runId" => run_id(msg)
      })

  defp message(msg, mode) do
    %{
      "type" => "message.dispatch",
      "threadId" => @thread,
      "messageId" => msg,
      "text" => "Show #{msg}",
      "attachments" => [],
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "dispatchMode" => %{"type" => mode}
    }
  end

  defp run_id(msg),
    do:
      Enum.find_value(
        StreamState.list(stream(), "run"),
        &(&1["userMessageId"] == msg && &1["id"])
      )

  defp stream, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@thread))
end
