defmodule HalC2.Steps.Threads.FailedSession do
  @moduledoc """
  Steps for deleting a thread whose provider session failed while its provider still runs
  (`features/threads/archive-delete.feature`), on a real runtime of the fake Codex.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc.World

  step "thread {string} has a provider session that failed but still holds a running provider",
       %{args: [title]} = context do
    context =
      context
      |> World.providers()
      |> World.create_thread(title)
      |> World.run_turn(title, "hello")

    [%{"id" => session}] = World.entities(context, title, "provider-session")

    World.put_entity(context, title, "provider-session", session, %{"s" => %{"status" => "error"}})

    {pid, runtime} = World.codex_runtime(context, title)
    credential = HalC2.Mcp.server(World.thread_id(context, title), "codex").authorization
    assert %{"result" => %{"structuredContent" => _}} = list_threads(credential)

    Map.merge(context, %{
      # The thread's runtime and the connection that holds Codex's own process.
      session: for(pid <- [pid, runtime.conn], do: {pid, Process.monitor(pid)}),
      credential: credential
    })
  end

  step "the project of {string} is removed and its threads are deleted",
       %{args: [title]} = context do
    {{:ok, _}, context} =
      World.call(context, "projects.mutate", %{
        "type" => "project.delete",
        "projectId" => World.thread(context, title)["projectId"],
        "force" => true,
        "commandId" => "delete-project-of-#{title}"
      })

    World.await_row(World.thread_id(context, title), &(&1["deletedAt"] != nil))
    context
  end

  step "the session of {string} is let go and its MCP credentials no longer work",
       %{args: [title]} = context do
    for {pid, ref} <- context.session, do: assert_receive({:DOWN, ^ref, _, ^pid, _}, 30_000)
    assert Registry.lookup(HalC2.Codex.Registry, World.thread_id(context, title)) == []

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
             list_threads(context.credential)

    assert %{"code" => "thread_not_found"} = JSON.decode!(text)
    context
  end

  # What the agent holding `credential` is answered when it calls a tool.
  defp list_threads(credential) do
    params = %{"name" => "hal_c2_thread_list", "arguments" => %{}}
    call = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => params}
    {200, answer} = HalC2.Mcp.handle(credential, JSON.encode!(call))
    answer
  end
end
