defmodule HalC2.Steps.Orchestration.RunsRetries do
  @moduledoc """
  Steps for the provider-retry deadline scenarios of `features/mc/orchestration/runs.feature`
  and `features/providers/codex.feature` (`HalC2.Orchestration.TurnWriter.retrying/2`). Time
  is the runtime's retry window timer: a step reads how long it has left and fires it, so no
  scenario waits for minutes.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc.World

  @claude "Claude retry"

  # --- Codex: a retry that never ends --------------------------------------------------

  # "t1" works on a task the agent in "parent" delegated without waiting.
  step "the provider announced a retry in {int} seconds for the running turn of {string}",
       %{args: [seconds, thread]} = context do
    context
    |> delegated_turn(thread)
    |> retry_notice("Reconnecting... 1/5 (retrying in #{seconds}s)")
    |> await_retry_running()
  end

  # --- Codex: a retry on 429 that goes silent (upstream #33130) -------------------------

  # As Codex reports a reconnect after a 429: its status in the error info, the status
  # line in the details.
  step "Codex said it is reconnecting after {string}", %{args: [status]} = context do
    {code, _} = Integer.parse(status)

    context
    |> delegated_turn("t1")
    |> retry_notice("Reconnecting... 1/5", %{
      "codexErrorInfo" => %{"responseStreamDisconnected" => %{"httpStatusCode" => code}},
      "additionalDetails" => "exceeded retry limit, last status: #{status}"
    })
    |> await_retry_running()
  end

  # The 429's own status line carries the proxy's reset in Codex's words
  # (`context.codex_limit_text`, set by the proxied-limit Given), and no usage window.
  step "Codex said it is reconnecting after a 429 that told it when to try again", context do
    context
    |> delegated_turn("t1")
    |> retry_notice("Reconnecting... 1/5", %{
      "codexErrorInfo" => %{"responseStreamDisconnected" => %{"httpStatusCode" => 429}},
      "additionalDetails" => context.codex_limit_text
    })
    |> await_retry_running()
  end

  # The deadline is ten minutes from the notice, not sooner: it fires once they pass.
  step "nothing more comes from Codex for ten minutes", context do
    left = elapse(context, 10 * 60_000)
    assert left > 9 * 60_000, "the retry deadline is only #{left} ms away"
    context
  end

  step "the turn fails as out of usage", context do
    state = World.await_runs(context, context.thread, ["failed"])

    assert [
             %{
               "status" => "failed",
               "title" => "Usage limit reached",
               "failure" => %{"class" => "usage_limit", "retryable" => false} = failure
             }
           ] = retry_items(state)

    assert failure["message"] =~ "429 Too Many Requests"
    assert StreamState.get(state, "run")[context.running]["failure"] =~ "429 Too Many Requests"
    context
  end

  # Codex prints no seconds, so the first minute past its time (Dhaka, UTC+6).
  step "the turn's usage limit resets at the reported time in Codex's time zone", context do
    state = World.await_runs(context, context.thread, ["failed"])

    assert [%{"failure" => %{"class" => "usage_limit", "resetAt" => "2033-11-11T09:38:00.000Z"}}] =
             retry_items(state)

    context
  end

  step "a task waiting on the thread is told it failed", context do
    assert_parent_heard_failed(context)
  end

  # --- Codex: a retry that never ends (helpers) -----------------------------------------

  # `thread` works on a task the agent in "parent" delegated without waiting, its turn
  # running on Codex.
  defp delegated_turn(context, thread) do
    context = World.running_turn(context, "parent")

    assert {:ok, %{"taskId" => task_id}} =
             World.mcp_tool(
               context,
               "parent",
               "delegate_task",
               %{"task" => "wait for it", "mode" => "async"},
               "codex"
             )

    state =
      World.await_state(context, "parent", &StreamState.get(&1, "subagent")[task_id])

    child = StreamState.get(state, "subagent")[task_id]["childThreadId"]
    World.await_row(child, & &1)

    context =
      context
      |> put_in([:threads, thread], child)
      |> Map.merge(%{thread: thread, task_id: task_id})

    run = World.await_running(context, thread)
    Map.put(context, :running, run["id"])
  end

  step "a running turn enters a provider retry loop that never recovers", context do
    context = World.running_turn(context, "t1") |> retry_notice("Reconnecting... 1/5")
    context = await_retry_running(context)
    %{token: token} = window(context)

    # Codex retries five times, then waits for the network without limit; every notice
    # updates the one entry and leaves the deadline where the first one set it.
    context =
      Enum.reduce(
        ["Reconnecting... 2/5", "Reconnecting... 5/5", "Reconnecting... waiting for network"],
        context,
        &retry_notice(&2, &1)
      )

    World.await_state(context, "t1", fn state ->
      Enum.any?(retry_items(state), &(&1["retry"]["attempt"] == 6))
    end)

    assert %{token: ^token} = window(context)
    assert [_] = retry_items(World.state(context, "t1"))
    context
  end

  step "the provider sends nothing more for {int} minutes and {int} seconds",
       %{args: [minutes, seconds]} = context do
    elapse(context, (minutes * 60 + seconds) * 1_000)
    context
  end

  step "the turn stays stuck in provider retries for {int} minutes",
       %{args: [minutes]} = context do
    elapse(context, minutes * 60_000)
    context
  end

  step "a parent waiting on {string} as a delegated task hears that it failed",
       %{args: [_thread]} = context do
    assert_retry_failed(context)
    assert_parent_heard_failed(context)
  end

  defp assert_parent_heard_failed(context) do
    state =
      World.await_state(context, "parent", fn state ->
        StreamState.get(state, "subagent")[context.task_id]["status"] == "failed" and
          Enum.any?(
            StreamState.list(state, "message"),
            &(&1["text"] =~ "<delegated_task_result" and &1["text"] =~ ~s(status="failed"))
          )
      end)

    assert StreamState.get(state, "subagent")[context.task_id]["status"] == "failed"
    context
  end

  step "the MC fails the turn so unattended threads, scheduled tasks and delegated children do not hang indefinitely",
       context do
    World.await_runs(context, "t1", ["failed"])
    assert_retry_failed(context)

    # The thread is free again: its next message starts a run of its own.
    context = World.send_turn(context, "t1", "say Done")
    World.await_runs(context, "t1", ["failed", "completed"])
    context
  end

  # --- Claude: a retry that recovers --------------------------------------------------

  step "Claude announced a retry for the running turn", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@claude, "claudeAgent", "wait for me")

    World.await_running(context, @claude)
    World.await_provider_log(context, "claude", &(get_in(&1, ["in", "type"]) == "user"))

    claude_says(context, %{
      "type" => "system",
      "subtype" => "api_retry",
      "uuid" => "retry-1",
      "attempt" => 1,
      "max_retries" => 10,
      "retry_delay_ms" => 30_000,
      "error_status" => 529,
      "error" => "overloaded"
    })

    World.await_state(context, @claude, fn state ->
      match?([%{"status" => "running"}], retry_items(state))
    end)

    %{token: token} = claude_window(context)
    Map.put(context, :retry_token, token)
  end

  # The reply's first text block starts and goes on streaming, with no other event
  # until it ends.
  step "Claude starts streaming its reply", context do
    for event <- [
          %{"type" => "message_start", "message" => %{"id" => "m-reply"}},
          %{
            "type" => "content_block_start",
            "index" => 0,
            "content_block" => %{"type" => "text", "text" => ""}
          },
          %{
            "type" => "content_block_delta",
            "index" => 0,
            "delta" => %{"type" => "text_delta", "text" => "A long answer"}
          }
        ],
        do: claude_says(context, %{"type" => "stream_event", "event" => event})

    context
  end

  step "the retry shows as recovered", context do
    World.await_state(context, @claude, fn state ->
      match?(
        [%{"status" => "completed", "title" => "Provider recovered"}],
        retry_items(state)
      )
    end)

    context
  end

  step "a long reply is not cut off as silence", context do
    assert claude_window(context) == nil

    # The window's deadline coming due after all leaves the turn running.
    pid = claude_runtime(context)
    send(pid, {:retry_deadline, context.retry_token})
    _ = :sys.get_state(pid)

    assert [%{"status" => "running"}] = World.runs(context, @claude)
    context
  end

  # --- helpers -------------------------------------------------------------------------

  @dropped %{
    "codexErrorInfo" => %{"responseStreamDisconnected" => %{"httpStatusCode" => 503}},
    "additionalDetails" => "stream disconnected before completion"
  }

  defp retry_notice(context, message, error \\ @dropped) do
    World.codex_notify(context, context.thread, "error", %{
      "error" => Map.put(error, "message", message),
      "willRetry" => true,
      "turnId" => elem(World.codex_runtime(context, context.thread), 1).turn.native_turn_id
    })
  end

  defp await_retry_running(context) do
    World.await_state(context, context.thread, fn state ->
      match?([%{"status" => "running", "title" => "Provider retry"}], retry_items(state))
    end)

    context
  end

  defp retry_items(state),
    do: for(%{"retry" => %{}} = item <- StreamState.list(state, "turn-item"), do: item)

  defp window(context),
    do: elem(World.codex_runtime(context, context.thread), 1).turn[:retry_window]

  # The window's deadline falls within `ms` of the time that passes: it is fired now
  # in place of its timer. How long it had left.
  defp elapse(context, ms) do
    {pid, _} = World.codex_runtime(context, context.thread)
    %{token: token, timer: timer} = window(context)
    left = Process.cancel_timer(timer)
    assert is_integer(left) and left <= ms, "the retry deadline is #{inspect(left)} ms away"
    send(pid, {:retry_deadline, token})
    left
  end

  # The run failed with the retry's own failure, which a retry of the turn would not mend.
  defp assert_retry_failed(context) do
    state = World.await_runs(context, context.thread, ["failed"])
    run = StreamState.get(state, "run")[context.running]

    assert [%{"status" => "failed", "title" => "Provider error"} = entry] = retry_items(state)

    assert %{
             "class" => "transport_error",
             "message" => "stream disconnected before completion",
             "retryable" => false
           } = entry["failure"]

    assert run["status"] == "failed"
  end

  defp claude_runtime(context) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @claude))
    pid
  end

  defp claude_window(context), do: :sys.get_state(claude_runtime(context)).turn[:retry_window]

  defp claude_says(context, message) do
    pid = claude_runtime(context)
    send(pid, {:claude, :sys.get_state(pid).session, {:message, message}})
  end
end
