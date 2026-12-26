defmodule HalC2.IdleSessionsTest do
  # The release of a session that left work running: hal-c2#1180, which
  # `prop/hal_c2/idle_release_prop_test.exs` covers too.
  use ExUnit.Case, async: false

  alias HalC2.Orchestration
  alias HalC2.Orchestration.IdleSessions

  @moduletag :tmp_dir
  @thread "t1"

  # A live provider process, as far as the check and the release can tell.
  defmodule Session do
    use GenServer

    def start_link(thread_id), do: GenServer.start_link(__MODULE__, thread_id)

    @impl true
    def init(thread_id) do
      {:ok, _} = Registry.register(HalC2.Claude.Registry, thread_id, nil)
      {:ok, thread_id}
    end

    @impl true
    def handle_call(:release, _from, state), do: {:stop, :normal, :ok, state}
  end

  setup %{tmp_dir: dir} do
    home = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)
    on_exit(fn -> Application.put_env(:hal_c2, :home, home) end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(IdleSessions)
    start_supervised!({Registry, keys: :unique, name: HalC2.Claude.Registry})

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

    start_supervised!({Session, @thread}, restart: :temporary)
    commit([{"thread", @thread, %{"createdAt" => ago(5 * 60)}}])
    :ok
  end

  test "a workflow that reported within the cap keeps its session, a silent one does not" do
    commit([finished_run(5 * 60) | workflow("running", 59)])
    assert IdleSessions.check() == []

    commit(workflow("running", 3 * 60 + 59))
    assert IdleSessions.check() == []

    commit(workflow("running", 4 * 60))
    assert IdleSessions.check() == [@thread]
  end

  test "a report does not outlast its workflow" do
    command = %{"type" => "command_execution", "status" => "running", "input" => "npm run dev"}

    commit(
      [finished_run(5 * 60), {"turn-item", "item-command", Map.put(command, "runId", "run-1")}] ++
        workflow("completed", 1)
    )

    assert IdleSessions.check() == [@thread]
  end

  test "a workflow's old report does not cut short the cap of a later turn" do
    commit([finished_run(3 * 60) | workflow("running", 5 * 60)])
    assert IdleSessions.check() == []
  end

  defp finished_run(minutes),
    do:
      {"run", "run-1",
       %{
         "ordinal" => 1,
         "status" => "completed",
         "requestedAt" => ago(minutes),
         "startedAt" => ago(minutes),
         "completedAt" => ago(minutes)
       }}

  defp workflow(status, minutes) do
    fields = %{"runId" => "run-1", "status" => status, "updatedAt" => ago(minutes)}
    item = Map.merge(fields, %{"type" => "subagent", "title" => "Review every module"})

    [
      {"subagent", "sub-1", Map.put(fields, "origin", "provider_native")},
      {"turn-item", "item-1", item}
    ]
  end

  defp ago(minutes),
    do: DateTime.utc_now() |> DateTime.add(-minutes, :minute) |> DateTime.to_iso8601()

  defp commit(entities) do
    changes = for {kind, id, s} <- entities, do: {kind, id, %{"s" => Map.put(s, "id", id)}}
    {:ok, _} = HalC2.Streams.commit(@thread, :thread, changes)
    HalC2.Streams.flush_shell(@thread)
  end
end
