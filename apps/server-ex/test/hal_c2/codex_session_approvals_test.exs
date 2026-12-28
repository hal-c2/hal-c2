defmodule HalC2.CodexSessionApprovalsTest do
  # What Codex is told when a request is allowed for the session, and when it asks for extra
  # permissions. It keeps a session's answer itself until its session ends, in every access
  # mode, and the fake does as well (`fake_codex_approvals.py`).
  use ExUnit.Case, async: false

  alias HalC2.Codex.ThreadRuntime
  alias HalC2.JsonRpc.Connection
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Survey"
  @command "item/commandExecution/requestApproval"
  @patch "item/fileChange/requestApproval"
  @permissions "item/permissions/requestApproval"
  @always ~w(acceptForSession acceptAlways)
  @nothing %{"permissions" => %{}, "scope" => "turn"}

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
  end

  test "extra permissions are granted as they were asked for, for the turn alone", %{
    context: context
  } do
    path = %{"type" => "path", "path" => "/data"}
    network = %{"network" => %{"enabled" => true}}
    files = %{"fileSystem" => %{"entries" => [%{"access" => "write", "path" => path}]}}

    for {asked, access} <- [{network, "network"}, {files, ["write", path]}],
        {decision, by_agent} <- [
          {"accept", false} | for(d <- @always, a <- [false, true], do: {d, a})
        ] do
      assert :asked = ask(context, "more", @permissions, %{"permissions" => asked})
      respond(context, request_id("more"), decision, by_agent)
      assert told(context, "more") == %{"permissions" => asked, "scope" => "turn"}

      assert %{"status" => "resolved", "decision" => ^decision} = request(context, "more")
      assert access in granted(context)["turn"]
      # A session's grant would outlive the access mode it was given in.
      assert granted(context)["session"] == []
    end
  end

  test "the approval says what it allows, and what it does not", %{context: context} do
    asked = %{"network" => %{"enabled" => true}, "fileSystem" => %{"later" => ["/data"]}}
    params = %{"permissions" => asked, "reason" => "to fetch the data"}
    assert :asked = ask(context, "more", @permissions, params)

    item =
      Enum.find(
        World.entities(context, @thread, "turn-item"),
        &(&1["type"] == "approval_request")
      )

    assert item["prompt"] == "to fetch the data"
    assert item["reason"] =~ "- use the network\nHAL-C2 does not understand the \"fileSystem\""
    assert Enum.map(item["options"], & &1["decision"]) == ~w(cancel decline accept)

    respond(context, request_id("more"), "accept", false)
    assert told(context, "more")["permissions"] == %{"network" => %{"enabled" => true}}
    assert granted(context)["turn"] == ["network"]
  end

  test "declined extra permissions grant nothing and the turn runs on", %{context: context} do
    assert :asked = ask_network(context)
    respond(context, request_id("more"), "decline", false)
    assert told(context, "more") == @nothing
    assert granted(context) == %{"turn" => [], "session" => []}
    assert World.codex_requests(context, "turn/interrupt") == []
    assert [%{"status" => "running"}] = World.runs(context, @thread)
  end

  test "cancelled extra permissions grant nothing and end the turn that asked", %{
    context: context
  } do
    # A subagent's request ends the subagent's turn, not the thread's.
    subagent = %{"threadId" => "subagent", "turnId" => "its-turn"}
    assert :asked = ask_network(context, subagent)
    respond(context, request_id("more"), "cancel", false)
    assert told(context, "more") == @nothing
    assert interrupted(context) == [subagent]
    assert [%{"status" => "running"}] = World.runs(context, @thread)

    {_, runtime} = World.codex_runtime(context, @thread)
    own = %{"threadId" => runtime.native_thread_id, "turnId" => runtime.turn.native_turn_id}
    assert :asked = ask_network(context)
    respond(context, request_id("more"), "cancel", false)
    World.await_runs(context, @thread, ["interrupted"])
    assert told(context, "more") == @nothing
    assert interrupted(context) == [subagent, own]
    assert granted(context, own["turnId"]) == %{"turn" => [], "session" => []}
  end

  test "extra permissions asked for before an MC restart or upgrade are granted after it", %{
    context: context
  } do
    assert :asked = ask_network(context)
    taken_over(context, & &1)
    respond(context, request_id("more"), "accept", false)
    assert granted(context) == %{"turn" => ["network"], "session" => []}
  end

  # An MC from before kept only the request's id, so not what the user would be granting.
  test "extra permissions an older MC asked the user for grant nothing", %{context: context} do
    assert :asked = ask_network(context)
    old = %{request_id("more") => {:untracked, Process.get("more")}}
    taken_over(context, &%{&1 | requests: old})
    respond(context, request_id("more"), "acceptForSession", false)
    assert %{"status" => "resolved"} = request(context, "more")
    assert granted(context) == %{"turn" => [], "session" => []}
  end

  test "extra permissions are nobody's to grant once Codex or the turn is done with them", %{
    context: context
  } do
    id = World.thread_id(context, @thread)
    {_, runtime} = World.codex_runtime(context, @thread)
    turn = runtime.turn.native_turn_id

    assert :asked = ask_network(context)

    World.codex_notify(context, @thread, "serverRequest/resolved", %{
      "threadId" => runtime.native_thread_id,
      "requestId" => Process.get("more")
    })

    World.codex_runtime(context, @thread)
    assert %{"status" => "cancelled"} = request(context, "more")
    accept = %{"decision" => "accept"}
    assert {:error, _} = ThreadRuntime.respond(id, request_id("more"), accept)

    assert :asked = ask_network(context)
    [run] = World.runs(context, @thread)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => id,
        "runId" => run["id"]
      })

    World.await_runs(context, @thread, ["interrupted"])
    assert %{"status" => "cancelled"} = request(context, "more")
    assert {:error, _} = ThreadRuntime.respond(id, request_id("more"), accept)
    assert told(context, "more") == nil
    assert granted(context, turn) == %{"turn" => [], "session" => []}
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
    {pid, %{conn: conn, native_thread_id: native, turn: turn}} =
      World.codex_runtime(context, @thread)

    rpc = "ask-#{System.unique_integer([:positive])}"
    Process.put(name, rpc)

    params =
      if method in ~w(execCommandApproval applyPatchApproval),
        do: Map.merge(params, %{"conversationId" => native, "callId" => rpc}),
        else:
          Map.merge(
            %{"threadId" => native, "turnId" => turn.native_turn_id, "itemId" => rpc},
            params
          )

    ask = %{"id" => rpc, "method" => method, "params" => params, "paths" => ["a.txt"]}
    {:ok, %{"asked" => asked?}} = Connection.call(conn, "test/ask", ask, 10_000)
    :sys.get_state(pid)

    case told(context, name) do
      nil when asked? -> :asked
      nil -> :remembered
      %{"decision" => decision} -> {:accepted, decision}
    end
  end

  defp ask_network(context, params \\ %{}) do
    asked = %{"permissions" => %{"network" => %{"enabled" => true}}}
    ask(context, "more", @permissions, Map.merge(asked, params))
  end

  # The extra access Codex has given: to a turn, the running one when none is named, and to
  # every later one.
  defp granted(context, turn \\ nil) do
    {_, runtime} = World.codex_runtime(context, @thread)
    turn = turn || runtime.turn.native_turn_id
    {:ok, granted} = Connection.call(runtime.conn, "test/granted", %{"turnId" => turn}, 10_000)
    granted
  end

  # The turns Codex was told to stop, once it has read all it was sent.
  defp interrupted(context) do
    told(context, "more")

    for params <- World.codex_requests(context, "turn/interrupt"),
        do: Map.take(params, ["threadId", "turnId"])
  end

  # The runtime goes on from its state as `change` makes it, saved and read again as a
  # restart does and put through the code change of an upgrade.
  defp taken_over(context, change) do
    pid = World.codex_runtime_pid(context, @thread)

    :sys.replace_state(pid, fn state ->
      change.(state) |> :erlang.term_to_binary() |> :erlang.binary_to_term([:safe])
    end)

    :ok = :sys.suspend(pid)
    :ok = :sys.change_code(pid, ThreadRuntime, nil, nil)
    :ok = :sys.resume(pid)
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
