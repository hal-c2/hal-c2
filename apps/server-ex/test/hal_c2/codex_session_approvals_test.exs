defmodule HalC2.CodexSessionApprovalsTest do
  # What Codex is told when a request is allowed for the session. It keeps such an answer
  # itself until its session ends, in every access mode, and the fake does as well
  # (`fake_codex_approvals.py`).
  use ExUnit.Case, async: false

  alias HalC2.Codex.ThreadRuntime
  alias HalC2.JsonRpc.Connection
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Survey"
  @command "item/commandExecution/requestApproval"
  @patch "item/fileChange/requestApproval"

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()

    World.put_env("FAKE_CODEX_LOG", Path.join(context.mc.home, "codex-requests.log"))

    context =
      World.launch_on(context, @thread, "codex", "wait for me", %{
        "runtimeMode" => "approval-required"
      })

    World.await_running(context, @thread)
    %{context: context}
  end

  test "a command or file change allowed for the session asks again after a mode change", %{
    context: context
  } do
    for {method, params} <- [{@command, %{"command" => "mix test"}}, {@patch, %{}}] do
      assert :asked = ask(context, "first", method, params)
      assert answer(context, "first", "acceptForSession") == "accept"
      # The user's decision is on record as they made it.
      assert %{"status" => "resolved", "decision" => "acceptForSession"} =
               request(context, "first")

      assert {:accepted, "accept"} = ask(context, "same", method, params)

      # The turn that runs keeps its mode, so nothing but the allowance changed for Codex.
      for mode <- ~w(full-access approval-required), do: set_mode(context, mode)
      assert :asked = ask(context, "after", method, params)
      answer(context, "after", "decline")
    end
  end

  test "an agent's answer for the session is good for that request alone", %{context: context} do
    network = %{"command" => "curl", "networkApprovalContext" => %{"host" => "a.test"}}

    for {method, params} <- [
          {@command, %{"command" => "mix test"}},
          {@patch, %{}},
          {@command, network}
        ],
        decision <- ~w(acceptForSession acceptAlways) do
      assert :asked = ask(context, "agent", method, params)
      assert answer(context, "agent", decision, by_agent: true) == "accept"
      assert %{"decision" => ^decision} = request(context, "agent")
      assert :asked = ask(context, "same", method, params)
      answer(context, "same", "decline")
    end
  end

  test "Codex remembers what HAL-C2 cannot, for the user alone", %{context: context} do
    network = %{"command" => "curl", "networkApprovalContext" => %{"host" => "a.test"}}
    assert :asked = ask(context, "user", @command, network)
    assert answer(context, "user", "acceptAlways") == "acceptForSession"
    assert :remembered = ask(context, "same", @command, network)

    permissions = %{"permissions" => %{"network" => %{"enabled" => true}}}
    assert :asked = ask(context, "wider", "item/permissions/requestApproval", permissions)
    assert answer(context, "wider", "acceptForSession", by_agent: true) == "accept"
  end

  test "an older Codex is answered alike in its own words", %{context: context} do
    patch = %{"fileChanges" => %{"a.txt" => %{}}}
    folder = Map.put(patch, "grantRoot", "/w")

    for {method, params, by_agent, told} <- [
          {"execCommandApproval", %{"command" => ["ls"]}, true, "approved"},
          {"execCommandApproval", %{"command" => ["ls"]}, false, "approved"},
          {"applyPatchApproval", folder, true, "approved"},
          {"applyPatchApproval", folder, false, "approved_for_session"}
        ] do
      assert :asked = ask(context, "old", method, params)
      assert answer(context, "old", "acceptForSession", by_agent: by_agent) == told
    end
  end

  test "an agent lets a tool in once, and the user for as long as they say", %{context: context} do
    {_, runtime} = World.codex_runtime(context, @thread)

    params = %{
      "turnId" => runtime.turn.native_turn_id,
      "serverName" => "codex_apps",
      "mode" => "form",
      "message" => "Allow ChatGPT to use GitHub?",
      "_meta" => %{"persist" => ["session", "always"]},
      "requestedSchema" => %{"type" => "object", "properties" => %{}}
    }

    for {decision, by_agent, persist} <- [
          {"acceptForSession", true, nil},
          {"acceptAlways", true, nil},
          {"acceptForSession", false, "session"},
          {"acceptAlways", false, "always"}
        ] do
      assert :asked = ask(context, "tool", "mcpServer/elicitation/request", params)
      open = World.await_request(context, @thread)
      respond(context, open["id"], decision, by_agent)
      assert %{"action" => "accept"} = result = told(context, "tool")
      assert result["_meta"]["persist"] == persist
      assert %{"decision" => ^decision} = entity(context, open["id"])
    end
  end

  # Codex asks for `method` under a request id of its own, for the item `name`: whether the
  # user is asked, the MC accepted it at once, or Codex remembers and does not ask.
  defp ask(context, name, method, params) do
    {pid, %{conn: conn, native_thread_id: native}} = World.codex_runtime(context, @thread)
    rpc = "ask-#{System.unique_integer([:positive])}"
    Process.put(name, rpc)

    params =
      if method in ~w(execCommandApproval applyPatchApproval),
        do: Map.merge(params, %{"conversationId" => native, "callId" => rpc}),
        else: Map.merge(%{"threadId" => native, "itemId" => rpc}, params)

    ask = %{"id" => rpc, "method" => method, "params" => params, "paths" => ["a.txt"]}
    {:ok, %{"asked" => asked?}} = Connection.call(conn, "test/ask", ask, 10_000)
    :sys.get_state(pid)

    case told(context, name) do
      nil when asked? -> :asked
      nil -> :remembered
      %{"decision" => decision} -> {:accepted, decision}
    end
  end

  # The answer to request `name`, as Codex is told it.
  defp answer(context, name, decision, opts \\ []) do
    respond(context, request_id(name), decision, opts[:by_agent] == true)
    told(context, name)["decision"]
  end

  defp respond(context, id, decision, by_agent) do
    response = %{"decision" => decision, "byAgent" => by_agent}
    :ok = ThreadRuntime.respond(World.thread_id(context, @thread), id, response)
  end

  # What Codex got back for request `name`, or nil. The fake logs what it reads in order, so
  # an answer is there once a call sent after it has returned.
  defp told(context, name) do
    {_, %{conn: conn}} = World.codex_runtime(context, @thread)
    {:ok, _} = Connection.call(conn, "model/list", %{}, 10_000)
    rpc = Process.get(name)

    Enum.find_value(World.codex_requests(context, "response"), fn entry ->
      if entry["id"] == rpc, do: entry["result"]
    end)
  end

  defp request(context, name), do: entity(context, request_id(name))
  defp request_id(name), do: "runtime-request:codex:#{Process.get(name)}"

  defp entity(context, id),
    do: Enum.find(World.entities(context, @thread, "runtime-request"), &(&1["id"] == id))

  defp set_mode(context, mode) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.runtime-mode.set",
        "threadId" => World.thread_id(context, @thread),
        "runtimeMode" => mode
      })
  end
end
