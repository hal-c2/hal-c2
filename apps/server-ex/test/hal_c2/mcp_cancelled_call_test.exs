defmodule HalC2.McpCancelledCallTest do
  # A provider that gives up on a waiting `delegate_task` call sends
  # `notifications/cancelled` for it and reads no answer (hal-c2/hal-c2#3174): the task's
  # result reaches the caller as a message then, and only then.
  use ExUnit.Case, async: false

  alias HalC2.{Mcp.OverAcp, Orchestration.Delegation, StreamState, Streams}

  @moduletag :tmp_dir
  @project "project-cancelled-call"
  @caller "cancelled-call-caller"
  @session "session-one"

  # Accepts every effect and runs none, so a turn stays running until its test ends it.
  defmodule EffectsStub do
    use GenServer

    def start_link(_),
      do: GenServer.start_link(__MODULE__, nil, name: HalC2.Orchestration.Effects)

    @impl true
    def init(nil), do: {:ok, nil}

    @impl true
    def handle_call(_request, _from, state), do: {:reply, :ok, state}
  end

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    HalC2.Test.Env.put_app(:home, dir)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(Streams)
    start_supervised!({Registry, keys: :duplicate, name: Delegation.Waits})
    start_supervised!(HalC2.Shell)
    start_supervised!(EffectsStub)
    start_supervised!(HalC2.Mcp)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => @project,
        "title" => "Cancelled call",
        "workspaceRoot" => work
      })

    {:ok, _} =
      Streams.commit(@caller, :thread, [
        put("thread", @caller, %{
          "projectId" => @project,
          "title" => "Caller",
          "runtimeMode" => "full-access",
          "interactionMode" => "default",
          "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
        }),
        put("run", "caller-run", %{
          "ordinal" => 1,
          "status" => "running",
          "providerInstanceId" => "codex"
        })
      ])

    Streams.flush_shell(@caller)
    HalC2.Test.Env.put_app(:delegation_hook, {__MODULE__, :hook, [self()]})
    %{authorization: auth} = HalC2.Mcp.server(@caller, "codex")
    %{auth: auth}
  end

  # Holds a waiting call until the test lets it go on (`release/1`).
  def hook(test, :waiting, task_id) do
    send(test, {:waiting, self(), task_id})

    assert_receive :go_on, wait()
  end

  def hook(_test, _stage, _id), do: :ok

  test "cancelled while its task runs, it hands the task to a message", %{auth: auth} do
    call = delegate(auth, 1)
    {waiter, task_id} = held()

    cancel(auth, 1)
    release(waiter)
    assert %{"completedAt" => nil, "waitEnded" => true} = Task.await(call, wait())

    end_child(task_id)
    assert delivery(task_id)["state"] == "delivered"
    assert results() == 1
  end

  # The same, from a client of MCP 2026-07-28: its call carries `_meta` and no
  # session, and its bare `notifications/cancelled` still releases the wait (#4457).
  test "cancelled statelessly while its task runs, it hands the task to a message",
       %{auth: auth} do
    call = delegate_stateless(auth, 1)
    {waiter, task_id} = held()

    cancel_stateless(auth, 2)
    assert Registry.lookup(Delegation.Waits, task_id) != []

    cancel_stateless(auth, 1)
    release(waiter)
    assert %{"completedAt" => nil, "waitEnded" => true} = Task.await(call, wait())

    end_child(task_id)
    assert delivery(task_id)["state"] == "delivered"
    assert results() == 1
  end

  test "a stateless cancel of one of two waiting calls leaves the other waiting",
       %{auth: auth} do
    first = delegate_stateless(auth, 1)
    {first_waiter, first_task} = held()
    second = delegate_stateless(auth, 2)
    {second_waiter, second_task} = held()

    cancel_stateless(auth, 1)
    release(first_waiter)
    assert %{"completedAt" => nil, "waitEnded" => true} = Task.await(first, wait())
    assert Registry.lookup(Delegation.Waits, second_task) != []

    end_child(first_task)
    assert delivery(first_task)["state"] == "delivered"

    end_child(second_task)
    release(second_waiter)
    assert %{"summary" => "all green"} = Task.await(second, wait())
  end

  test "cancelled, it no longer keeps the child's questions from the caller", %{auth: auth} do
    call = delegate(auth, 1)
    {waiter, task_id} = held()

    cancel(auth, 1)
    release(waiter)
    Task.await(call, wait())
    assert Registry.lookup(Delegation.Waits, task_id) == []
  end

  test "cancelled once the end was promised to it, it leaves the result to a message",
       %{auth: auth} do
    call = delegate(auth, 1)
    {waiter, task_id} = held()
    end_child(task_id)
    assert %{"state" => "acknowledged", "observedByRunId" => nil} = delivery(task_id)
    assert results() == 0

    cancel(auth, 1)
    assert delivery(task_id)["state"] == "delivered"

    release(waiter)
    assert %{"status" => "completed"} = answer = Task.await(call, wait())
    assert answer["summary"] == nil
    assert results() == 1
  end

  test "cancelled as its answer went out, it wakes the caller, once", %{auth: auth} do
    call = delegate(auth, 1)
    {waiter, task_id} = held()
    end_child(task_id)
    release(waiter)
    assert %{"summary" => "all green"} = Task.await(call, wait())
    assert %{"observedByRunId" => "caller-run"} = delivery(task_id)
    assert results() == 0

    cancel(auth, 1)
    assert delivery(task_id)["state"] == "delivered"
    cancel(auth, 1)
    assert results() == 1
  end

  test "a cancel of another call, or of another session's, changes nothing", %{auth: auth} do
    call = delegate(auth, 1)
    {waiter, task_id} = held()
    cancel(auth, 2)
    cancel(auth, "1")
    cancel(auth, 1, "session-two")
    end_child(task_id)
    release(waiter)

    assert %{"summary" => "all green"} = Task.await(call, wait())
    cancel(auth, 1, "session-two")
    assert delivery(task_id)["state"] == "acknowledged"
    assert results() == 0
  end

  # An agent that outlives an MC goes on with the connections it has, without initializing
  # them again, and the next MC numbers the requests of each from the start.
  test "a cancel on one of an agent's kept connections leaves the call of another's",
       %{auth: auth} do
    bridge = kept_connections(auth, ["one", "other"])
    call = Task.async(fn -> OverAcp.message(bridge, "one", "tools/call", delegation()) end)
    {waiter, task_id} = held()
    end_child(task_id)
    release(waiter)

    assert {:ok, %{"structuredContent" => %{"summary" => "all green"}}} =
             Task.await(call, wait())

    cancelled = %{"requestId" => 1, "reason" => "interrupted"}
    :ok = OverAcp.notification(bridge, "other", "notifications/cancelled", cancelled)
    assert delivery(task_id)["state"] == "acknowledged"
    assert results() == 0

    :ok = OverAcp.notification(bridge, "one", "notifications/cancelled", cancelled)
    assert delivery(task_id)["state"] == "delivered"
    assert results() == 1
  end

  test "a result its call returned is not sent again when the caller moves on and asks again",
       %{auth: auth} do
    call = delegate(auth, 1)
    {waiter, task_id} = held()
    end_child(task_id)
    release(waiter)
    assert %{"summary" => "all green"} = Task.await(call, wait())

    {:ok, _} =
      Streams.commit(@caller, :thread, [
        put("message", "steer", %{
          "role" => "user",
          "runId" => "caller-run",
          "createdBy" => "user",
          "text" => "keep going"
        })
      ])

    assert %{"summary" => "all green"} = Task.await(delegate(auth, 2), wait())
    assert delivery(task_id)["state"] == "acknowledged"
    assert results() == 0
  end

  defp wait, do: HalC2.Test.Wait.ms()

  defp delegate(auth, id) do
    Task.async(fn ->
      {200, _, %{"result" => %{"structuredContent" => answer}}} =
        post(auth, @session, %{
          "id" => id,
          "method" => "tools/call",
          "params" => delegation()
        })

      answer
    end)
  end

  defp delegation(client_request_id \\ "job") do
    %{
      "name" => "delegate_task",
      "arguments" => %{
        "task" => "Check the build",
        "mode" => "wait",
        "timeoutMs" => 600_000,
        "clientRequestId" => client_request_id
      }
    }
  end

  # The bridge of an MC that goes on with an agent's open connections, over this MC's own
  # MCP server.
  defp kept_connections(auth, ids) do
    post = fn _endpoint, headers, body, emit ->
      {status, headers, payload} = HalC2.Mcp.handle_request(auth, headers, body)
      if payload, do: emit.(payload)
      {:ok, status, headers}
    end

    start_supervised!(
      {OverAcp,
       endpoint: "http://mc.invalid/mcp",
       authorization: auth,
       post: post,
       delete: fn _endpoint, _headers -> {:ok, 200} end,
       connections: ids}
    )
  end

  defp cancel(auth, id, session \\ @session) do
    assert {202, _, nil} =
             post(auth, session, %{
               "method" => "notifications/cancelled",
               "params" => %{"requestId" => id, "reason" => "interrupted"}
             })
  end

  defp post(auth, session, message) do
    body = JSON.encode!(Map.put(message, "jsonrpc", "2.0"))
    HalC2.Mcp.handle_request(auth, %{"mcp-session-id" => session}, body)
  end

  defp delegate_stateless(auth, id) do
    meta = %{
      "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    headers = %{
      "mcp-protocol-version" => "2026-07-28",
      "mcp-method" => "tools/call",
      "mcp-name" => "delegate_task"
    }

    body =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => id,
        "method" => "tools/call",
        "params" => Map.put(delegation("job-#{id}"), "_meta", meta)
      })

    Task.async(fn ->
      {200, _, %{"result" => %{"structuredContent" => answer}}} =
        HalC2.Mcp.handle_request(auth, headers, body)

      answer
    end)
  end

  defp cancel_stateless(auth, id) do
    body =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "method" => "notifications/cancelled",
        "params" => %{"requestId" => id, "reason" => "interrupted"}
      })

    assert {202, _, nil} =
             HalC2.Mcp.handle_request(auth, %{"mcp-protocol-version" => "2026-07-28"}, body)
  end

  defp held do
    assert_receive {:waiting, waiter, task_id}, wait()
    {waiter, task_id}
  end

  # It may look again before it ends (the task's own changes wake it), so the hook holds
  # nothing more.
  defp release(waiter) do
    HalC2.Test.Env.put_app(:delegation_hook, {__MODULE__, :pass, []})
    send(waiter, :go_on)
  end

  def pass(_stage, _id), do: :ok

  defp end_child(task_id) do
    child = Streams.get(@caller, "subagent", task_id)["childThreadId"]
    [run] = StreamState.list(Streams.state(child), "run")
    at = DateTime.to_iso8601(DateTime.utc_now())

    {:ok, _} =
      Streams.commit(child, :thread, [
        put("message", "answer", %{
          "role" => "assistant",
          "runId" => run["id"],
          "text" => "all green",
          "createdAt" => at
        }),
        put("run", run["id"], Map.merge(run, %{"status" => "completed", "completedAt" => at}))
      ])

    :ok = Delegation.finished(child, run["id"], "completed")
  end

  defp delivery(task_id), do: Streams.get(@caller, "subagent", task_id)["completionDelivery"]

  # How many messages brought the caller a task's result.
  defp results do
    @caller
    |> Streams.state()
    |> StreamState.list("message")
    |> Enum.count(&String.starts_with?(&1["id"], "message:delegate-result:"))
  end

  defp put(type, id, entity), do: {type, id, %{"s" => Map.put(entity, "id", id)}}
end
