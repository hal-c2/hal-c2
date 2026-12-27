defmodule HalC2.ClaudeInstanceSwitchTest do
  # Upstream #22755: switching a thread to another provider instance during a running
  # turn closed its live session and failed the turn. Here the switch is the choice for
  # the next turn (hal-c2#1048): the running one keeps its session to its end.
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Build"

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()

    instances =
      for id <- ~w(work personal), into: %{} do
        home = Path.join(dir, "claude-" <> id)
        File.mkdir_p!(home)
        {id, %{"driver" => "claudeAgent", "enabled" => true, "config" => %{"homePath" => home}}}
      end

    World.update_settings(context, %{"providerInstances" => instances})
    {:ok, context: context}
  end

  for type <- ~w(provider.switch thread.model-selection.set) do
    test "#{type} during a turn leaves it its live session, and the next turn takes the new instance",
         %{context: context} do
      # The turn waits on a permission answer, which only its own session can take.
      context =
        World.launch_on(context, @thread, "work", "approve run: ls", %{
          "runtimeMode" => "approval-required"
        })

      World.await_state(context, @thread, &(pending(&1) != nil))
      session = :sys.get_state(runtime(context)).session

      assert {:ok, _} =
               dispatch(context, %{
                 "type" => unquote(type),
                 "modelSelection" => %{"instanceId" => "personal", "model" => "sonnet"}
               })

      assert World.thread(context, @thread)["providerInstanceId"] == "personal"

      # A message queued behind the turn is the new instance's.
      World.post_message(context, @thread, "and now?")
      World.await_runs(context, @thread, ["running", "queued"])
      assert :sys.get_state(runtime(context)).session == session
      assert Process.alive?(session)

      assert {:ok, _} =
               dispatch(context, %{
                 "type" => "runtime-request.respond",
                 "requestId" => pending(World.stream(context, @thread))["id"],
                 "decision" => "accept"
               })

      World.await_runs(context, @thread, ["completed", "completed"])

      assert ["work", "personal"] =
               Enum.map(World.runs(context, @thread), & &1["providerInstanceId"])

      # The allowed command ran, in the session that asked.
      assert Enum.any?(
               StreamState.list(World.stream(context, @thread), "turn-item"),
               &(&1["type"] == "command_execution" and &1["status"] == "completed")
             )
    end
  end

  defp dispatch(context, command) do
    HalC2.Orchestration.dispatch(
      Map.merge(command, %{
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread)
      })
    )
  end

  defp pending(state) do
    state
    |> StreamState.list("runtime-request")
    |> Enum.find(&(&1["status"] == "pending"))
  end

  defp runtime(context) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    pid
  end
end
