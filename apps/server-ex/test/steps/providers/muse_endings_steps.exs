defmodule HalC2.Steps.Providers.MuseEndings do
  @moduledoc """
  Steps for `features/providers/muse.feature`: Muse Code sessions and turns that end
  badly. A host that died, a session Muse lost sight of or saved with another approver,
  a model request it retries, a turn that fails and a compaction it declines.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Steps.Providers.MuseChildren, as: Muse
  alias HalC2.StreamState
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc.World

  @review %{
    "as" => "review",
    "kind" => "subagent",
    "subagentId" => "sub-review",
    "childSessionId" => "child-review",
    "objective" => "Review the diff for bugs"
  }

  # --- sessions ---

  step "Muse Code resumes its session reporting that the session's history is unavailable",
       context do
    context |> FakeAcp.configure(&Map.put(&1, "noView", "session/resume")) |> Muse.restart()
  end

  step "the turn runs in a fresh Muse Code session that is handed the conversation so far",
       context do
    FakeAcp.await_run(context, "completed")

    assert [%{"sessionId" => lost}, %{"sessionId" => fresh}] =
             Muse.received(context, "session/start")

    assert [%{"sessionId" => ^lost}] = Muse.received(context, "session/resume")

    assert [_, %{"sessionId" => ^fresh, "input" => [%{"text" => text}]}] =
             Muse.received(context, "turn/start")

    assert text =~ "hello Muse"
    assert text =~ "Reply to hello Muse after []"
    assert text =~ "hello again"

    # The thread goes on in it.
    Muse.turn(context, "and again")
    assert %{"sessionId" => ^fresh} = List.last(Muse.received(context, "turn/start"))
    context
  end

  step "the thread does not stay running", context do
    World.await_row(
      World.thread_id(context, context.thread),
      &(&1["status"] == "completed" and &1["activeRunId"] == nil)
    )

    context
  end

  step "the user is signed in to Muse Code", context do
    Map.put(context, :muse_config, %{"signedIn" => true})
  end

  step "a Muse Code thread in supervised starts", context do
    supervised(context, "approval-required")
  end

  # As a HAL-C2 that named no approver left the session.
  step "a Muse Code thread in supervised resumes after it ran with Muse's reviewer deciding",
       context do
    context = context |> supervised("approval-required") |> Muse.turn("hello Muse")
    [%{"sessionId" => session}] = Muse.received(context, "session/start")
    path = Path.join([FakeAcp.fake(context).dir, "sessions", "#{session}.json"])
    saved = path |> File.read!() |> JSON.decode!()
    File.write!(path, JSON.encode!(%{saved | "permissionProfile" => ":auto-review"}))
    Muse.restart(context)
  end

  step "a Muse Code thread in supervised resumes after the user switched it from full access",
       context do
    context = context |> supervised("full-access") |> Muse.turn("hello Muse")

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.runtime-mode.set",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, context.thread),
        "runtimeMode" => "approval-required"
      })

    context
  end

  step "the user is asked for approval, not Muse's reviewer", context do
    asked_first(context, "command")
  end

  step "a Muse Code thread saved with auto-accept edits", context do
    context = supervised(context, "auto-accept-edits")
    id = World.thread_id(context, context.thread)

    assert %{"runtimeMode" => "auto-accept-edits"} =
             StreamState.fetch(Muse.state(context), "thread", id)

    context
  end

  step "the user sends a message to it", context do
    FakeAcp.send_message(context, "please edit a file")
  end

  step "Muse Code asks first, as in supervised", context do
    context = asked_first(context, "file-change")
    assert [%{"approvalMode" => "promptUnmatched"}] = Muse.received(context, "session/start")
    refute "--disable-sandbox" in List.last(FakeAcp.starts(context))["argv"]
    context
  end

  # It left a subagent at work, which waits for an answer.
  step "a Muse Code thread finished a turn", context do
    ask = %{"as" => "review", "command" => "npm test"}

    context =
      context
      |> Map.put(:mode, "approval-required")
      |> Muse.thread()
      |> Muse.configure([%{"item" => @review}, %{"childAsk" => ask}], [])
      |> Muse.turn("work on it")

    assert [%{"status" => "running"}] = Muse.subagents(context)
    assert [%{"status" => "pending"}] = Muse.requests(context)
    context
  end

  step "its Muse Code host has since exited", context do
    [{runtime, _}] =
      Registry.lookup(HalC2.Muse.Registry, World.thread_id(context, context.thread))

    ref = Process.monitor(:sys.get_state(runtime).conn)
    Muse.signal(context, "KILL")
    assert_receive {:DOWN, ^ref, _, _, _}, 10_000
    context
  end

  step "a new Muse Code host starts and resumes the saved conversation", context do
    serving = for(s <- FakeAcp.starts(context), "--disable-write" not in s["argv"], do: s["pid"])
    assert [_, _] = Enum.uniq(serving)
    assert [%{"sessionId" => session}] = Muse.received(context, "session/start")
    assert [%{"sessionId" => ^session}] = Muse.received(context, "session/resume")
    assert %{"sessionId" => ^session} = List.last(Muse.received(context, "turn/start"))
    assert said(context) == ["On it.", "Reply to hello after [work on it]"]
    context
  end

  step "nothing the old host left behind shows in the thread", context do
    assert Muse.await_background(context, &(&1 == [])) == []
    assert [%{"status" => "failed"}] = Muse.subagents(context)
    assert [%{"status" => "cancelled"}] = Muse.requests(context)
    assert ["completed", "completed"] = for(r <- runs(context), do: r["status"])

    assert %{"status" => "completed", "lastError" => nil, "pendingRuntimeRequest" => nil} =
             row(context)

    context
  end

  # --- turns that fail ---

  step "a Muse Code turn fails with {string}", %{args: [message]} = context do
    context |> Muse.thread() |> failing("work on it", message)
  end

  step "the timeline and the thread's error banner both show {string}",
       %{args: [shown]} = context do
    {timeline, banner} = failure(context)
    assert timeline == "Provider rejected this turn: #{shown}"
    assert banner == timeline
    context
  end

  step "a failure longer than 4,096 characters is cut the same way in both", context do
    context = failing(context, "go on", String.duplicate("no ", 2_000))
    {timeline, banner} = failure(context)
    assert String.length(timeline) == 4_096
    assert String.ends_with?(timeline, "…")
    assert banner == timeline
    context
  end

  # --- a compaction Muse declines ---

  step "Muse Code is running background work for the thread", context do
    answered = %{"as" => "review", "status" => "completed", "result" => %{"text" => "No bugs."}}

    context =
      context
      |> Muse.thread()
      |> Muse.configure([%{"item" => @review}], [[%{"item" => answered}]])
      |> Muse.turn("work on it")

    assert [%{"description" => "Review the diff for bugs"}] =
             Muse.await_background(context, &(&1 != []))

    context
  end

  @busy "A subagent is still running. Compact once it is done."

  step "the user sends {string} and Muse Code declines it as busy", %{args: [text]} = context do
    context = context |> FakeAcp.configure(&Map.put(&1, "refuseCompact", @busy))
    FakeAcp.send_message(context, text)
    FakeAcp.await_run(context, "failed")
    assert [_] = Muse.received(context, "session/compact")
    context
  end

  step "the thread shows Muse Code's reason for declining", context do
    assert List.last(runs(context))["failure"] == @busy
    assert row(context)["lastError"] == @busy
    context
  end

  step "the background work keeps its output", context do
    assert [%{"status" => "running"}] = Muse.subagents(context)
    Muse.go_on(context)

    assert %{"result" => "No bugs."} =
             Muse.await_subagent(context, &(&1["status"] == "completed"))

    context
  end

  step "the user's next message starts a turn", context do
    context = Muse.turn(context, "hello again")
    assert List.last(said(context)) == "Reply to hello again after [work on it]"
    # On the host that did the work.
    assert Muse.received(context, "session/resume") == []
    context
  end

  # --- model retries ---

  # Its tenth attempt would be its last, the ninth retry.
  step "a Muse Code model request failed with HTTP 429 and Muse Code retries it", context do
    [first, second] =
      for attempt <- [1, 2] do
        failed = %{"httpStatus" => 429, "errorKind" => "rateLimited"}
        %{"retry" => Map.merge(failed, %{"attempt" => attempt, "maxAttempts" => 10})}
      end

    context = Muse.start(context, [first, second, %{"waitInterrupt" => true}])

    World.await_stream(World.thread_id(context, context.thread), fn state ->
      Enum.find(StreamState.list(state, "turn-item"), &(&1["retry"]["attempt"] == 2))
    end)

    context
  end

  step "Muse Code is waiting to retry", context do
    assert [%{"status" => "running"}] = runs(context)
    context
  end

  step "the model answers", context do
    Muse.go_on(context)
    FakeAcp.await_run(context, "completed")
    assert said(context) == ["On it."]
    context
  end

  # The entry of a retry still to come carries the count its reader is shown.
  step "the turn's work log has one retry entry reading {string}", %{args: [reads]} = context do
    if reads == "Provider retry stopped", do: FakeAcp.await_run(context, "interrupted")
    assert [entry] = Muse.items(context, "error")
    %{"title" => title, "retry" => %{"attempt" => attempt, "maxAttempts" => most}} = entry
    count = if entry["status"] == "running", do: " (#{attempt}/#{most})", else: ""
    assert title <> count == reads
    assert entry["failure"]["message"] == "Model request failed (HTTP 429)."
    context
  end

  # --- what the thread shows ---

  # A thread in `mode` whose Muse has a command to run, or a file to edit, when told to.
  defp supervised(context, mode) do
    turns =
      for {match, step} <- [
            {"run a command", %{"shell" => "npm test"}},
            {"edit a file", %{"edit" => "src/app.ts"}}
          ],
          do: %{"match" => match, "steps" => [step, %{"text" => "Done."}]}

    context
    |> Map.put(:mode, mode)
    |> Muse.thread(Map.merge(context[:muse_config] || %{}, %{"turns" => turns}))
  end

  # The user is asked before anything runs, and it runs once they accept.
  defp asked_first(context, kind) do
    request =
      World.await_stream(World.thread_id(context, context.thread), fn state ->
        if Enum.any?(StreamState.list(state, "run"), &(&1["status"] == "running")) or
             Muse.tools(context) != [],
           do: List.first(StreamState.list(state, "runtime-request")) || Muse.tools(context) != []
      end)

    assert %{"status" => "pending", "kind" => ^kind} = request
    assert Muse.tools(context) == []
    FakeAcp.respond(context, request["id"], %{"decision" => "accept"})
    FakeAcp.await_run(context, "completed")
    assert [%{"approved" => true, "asked" => true}] = Muse.tools(context)
    context
  end

  # Sends `text`, whose turn Muse fails with `message`.
  defp failing(context, text, message) do
    turn = %{
      "match" => text,
      "steps" => [%{"fail" => %{"kind" => "modelError", "message" => message}}]
    }

    count = length(runs(context))
    FakeAcp.configure(context, &Map.put(&1, "turns", [turn | &1["turns"]]))
    FakeAcp.send_message(context, text)
    FakeAcp.await_runs(context, count + 1)
    FakeAcp.await_run(context, "failed")
    context
  end

  # The latest failure as the timeline and as the thread's row show it.
  defp failure(context) do
    item = context |> Muse.items("error") |> Enum.max_by(& &1["ordinal"])
    {item["failure"]["message"], row(context)["lastError"]}
  end

  # The thread's row as a client connecting now is shown it.
  defp row(context) do
    id = World.thread_id(context, context.thread)
    HalC2.Streams.flush_shell(id)
    World.fresh_shell(context)[id]
  end

  defp runs(context),
    do: context |> Muse.state() |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])

  defp said(context) do
    for %{"role" => "assistant", "text" => text} <-
          context
          |> Muse.state()
          |> StreamState.list("message")
          |> Enum.sort_by(& &1["createdAt"]),
        do: text
  end
end
