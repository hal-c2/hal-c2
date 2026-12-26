defmodule HalC2.Steps.Providers.CodexArchive do
  @moduledoc """
  Steps for the Codex conversations of finished delegated tasks in
  `features/providers/codex.feature`: archived as their idle session is unloaded.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Orchestration.{Entities, IdleSessions}
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @parent "Codex work"
  @told "the finished child"
  @owed "the child still to be heard of"

  step "a delegated Codex child task completed and its result was delivered to its parent",
       context do
    context = World.fake_providers(context)
    Mc.ensure(HalC2.Mcp)

    context =
      context
      |> World.launch_on(@parent, "codex", "wait for it")
      |> finished_child(@told)

    # The result waits in the parent's queue until its turn ends, then has a turn of its
    # own, in which the fake asks a question (it reads "ask" in the result's `taskId`).
    World.complete_codex_turn(context, @parent)
    World.await_request(context, @parent)
    World.complete_codex_turn(context, @parent)
    World.await_runs(context, @parent, ["completed", "completed"])
    context
  end

  step "the child's provider session goes idle and is unloaded", context do
    unload(context, @told)
  end

  step "Codex is asked to archive the child conversation so it does not pile up in Recents",
       context do
    assert archived(context) == [context.native]
    context
  end

  step "a delegated child whose completion has not been delivered yet is unloaded without archiving",
       context do
    context = World.post_message(context, @parent, "wait for it")
    context = context |> finished_child(@owed) |> unload(@owed)
    assert archived(context) == []
    # The parent's turn went on throughout, its result behind it.
    assert ["running", "queued"] =
             context |> World.runs(@parent) |> Enum.map(& &1["status"]) |> Enum.take(-2)

    context
  end

  # A task of the parent's running turn, done by a Codex child of its own.
  defp finished_child(context, name) do
    World.await_running(context, @parent)

    input = %{
      "task" => "say done",
      "mode" => "async",
      "target" => %{"providerInstanceId" => "codex"}
    }

    assert {:ok, %{"taskId" => task_id}} =
             World.mcp_tool(context, @parent, "delegate_task", input)

    task =
      World.await_value(context, @parent, fn state ->
        task = StreamState.get(state, "subagent")[task_id]
        if task["status"] == "completed", do: task
      end)

    context = put_in(context, [:threads, name], task["childThreadId"])
    World.await_idle(context, name)
    context
  end

  # The idle check, with no time to have been idle for.
  defp unload(context, name) do
    id = World.thread_id(context, name)
    {_pid, runtime} = World.codex_runtime(context, name)
    asked = length(archives(context))
    World.put_app_env(:session_idle_ms, 0)
    Mc.ensure(IdleSessions)
    :ok = HalC2.Streams.flush_shell(id)
    assert id in IdleSessions.check()

    session = StreamState.get(World.state(context, name), "provider-session")
    assert session[Entities.provider_session_id("codex", id)]["status"] == "stopped"
    Map.merge(context, %{native: runtime.native_thread_id, asked: asked})
  end

  # What Codex was asked to archive since the last unloading began.
  defp archived(context), do: Enum.drop(archives(context), context.asked)

  defp archives(context) do
    for %{"in" => %{"method" => "thread/archive", "params" => %{"threadId" => thread}}} <-
          World.provider_log(context, "codex"),
        do: thread
  end
end
