defmodule HalC2.Steps.Timeline.Notifications do
  @moduledoc """
  The MC's side of `features/timeline/notifications.feature`: the alerts `HalC2.Push`
  hands out, and the activity card with them. How a client words and shows one is its own.

  The test process gets each alert event as `{:alert_event, event}`, the last of which
  is the thread's status as it was published.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.{Push, SecretFiles}
  alias HalC2.Test.{Mc, Wait}
  alias HalC2.Test.Mc.World

  @parent "Fix checkout"
  @child "the subagent"

  step "the user has alerts turned on", context do
    test = self()
    Mc.ensure({Push, emit: &send(test, {:alert_event, &1})})
    context
  end

  step "a thread has a delegated background agent that requests a user-only secret or link card",
       context do
    context = World.running_turn(context, @parent)
    Mc.ensure(SecretFiles)

    input = %{"task" => "wait for it", "mode" => "async"}
    {:ok, %{"childThreadId" => child}} = World.mcp_tool(context, @parent, "delegate_task", input)
    context = put_in(context, [:threads, @child], child)
    World.await_latest_run(context, @child, "running")
    assert {[], "running"} = said(context)

    # The card with a link to sign in at is the same request.
    wanted = %{
      "label" => "Forge token",
      "reason" => "push the branch",
      "signInUrl" => "https://forge.example/device"
    }

    Map.put(
      context,
      :asking,
      Task.async(fn -> World.mcp_tool(context, @child, "request_secret", wanted) end)
    )
  end

  step "the parent thread surfaces an {string} notification and publishes a waiting-for-input status",
       %{args: ["Input needed"]} = context do
    request = pending(context)
    parent = World.thread_id(context, @parent)

    assert {[%{"kind" => "input", "threadId" => ^parent, "title" => @parent}],
            "waiting_for_input"} = said(context)

    # Once: the request still waits, and nothing more is said of it.
    assert {[], "waiting_for_input"} = said(context)

    answer = %{"secret" => "tok_1"}

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @child),
        "requestId" => request,
        "answers" => answer
      })

    assert {:ok, %{"status" => "saved"}} = Task.await(context.asking, Wait.ms())
    assert {[], "running"} = said(context)
    context
  end

  step "ordinary delegated questions that route to the parent agent do not trigger a user notification",
       context do
    options = [%{"label" => "Postgres"}, %{"label" => "SQLite"}]
    question = %{"id" => "q1", "header" => "Database", "question" => "Which?"}
    asked = %{"questions" => [Map.put(question, "options", options)]}
    World.codex_ask(context, @child, "item/tool/requestUserInput", asked)
    assert {[], "running"} = said(context)
    context
  end

  # The alerts handed out since the last look, and the phase published last.
  defp said(context) do
    for title <- [@parent, @child],
        do: :ok = HalC2.Streams.flush_shell(World.thread_id(context, title))

    :ok = Push.drain()
    events = events()
    phase = if events == [], do: context_phase(), else: List.last(events)["activity"]["phase"]
    Process.put(:published_phase, phase)
    {Enum.flat_map(events, & &1["due"]), phase}
  end

  defp context_phase, do: Process.get(:published_phase)

  defp events do
    receive do
      {:alert_event, event} -> [event | events()]
    after
      0 -> []
    end
  end

  # The id of the card the subagent opened, once it is there.
  defp pending(context) do
    find = fn state ->
      state
      |> HalC2.StreamState.list("runtime-request")
      |> Enum.find(&(&1["status"] == "pending"))
    end

    context |> World.await_state(@child, &(find.(&1) != nil)) |> find.() |> Map.fetch!("id")
  end
end
