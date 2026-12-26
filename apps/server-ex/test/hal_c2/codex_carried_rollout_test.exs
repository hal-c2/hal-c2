defmodule HalC2.CodexCarriedRolloutTest do
  # hal-c2#4194: Codex may compress or archive the rollout a thread moved in with before
  # the thread's first message here, which then named a file that was gone.
  use ExUnit.Case, async: false

  alias HalC2.Orchestration
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Survey"

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()

    World.put_env("FAKE_CODEX_LOG", Path.join(context.mc.home, "codex-requests.log"))
    %{context: context}
  end

  for {what, there?} <- [
        {"by the file it was placed as", true},
        {"by its id once that is gone", false}
      ] do
    test "a carried session is opened #{what}", %{context: context, tmp_dir: dir} do
      context = World.launch_on(context, @thread, "codex", "hello")
      World.await_runs(context, @thread, ["completed"])
      {runtime, %{native_thread_id: native}} = World.codex_runtime(context, @thread)
      :ok = GenServer.call(runtime, :release)

      path = Path.join(dir, "rollout-2026-09-26T10-00-00-#{native}.jsonl")
      if unquote(there?), do: File.write!(path, "")
      carried_in(context, %{"driver" => "codex", "nativeId" => native, "path" => path})

      World.post_message(context, @thread, "go on")
      World.await_runs(context, @thread, ["completed", "completed"])

      assert [%{"threadId" => ^native} = asked] = World.codex_requests(context, "thread/fork")
      assert asked["path"] == if(unquote(there?), do: path)
    end
  end

  # As an import leaves the thread: a session to go on from, and none of its own yet.
  defp carried_in(context, session) do
    thread_id = World.thread_id(context, @thread)
    state = HalC2.Streams.state(thread_id)
    [%{"id" => id}] = StreamState.list(state, "provider-thread")
    fields = %{"nativeThreadRef" => nil, "carriedSession" => session}
    patch = Orchestration.upsert(state, "provider-thread", id, &Map.merge(&1, fields))
    {:ok, _} = HalC2.Streams.commit(thread_id, :thread, [patch])
  end
end
