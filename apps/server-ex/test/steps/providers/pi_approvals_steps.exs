defmodule HalC2.Steps.Providers.PiApprovals do
  @moduledoc """
  Steps for the approvals of `features/providers/pi.feature` that HAL-C2's own Pi
  extension asks for. What it asks comes from the real extension
  (`HalC2.Test.PiExtension`), and the fake Pi sends it to the MC as Pi would.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Test.{FakeAcp, Mc, PiExtension}
  alias HalC2.Test.Mc.World

  @run_ms 20_000

  # A turn started by `match`, with `steps` ahead of its reply.
  defp script(match, steps), do: %{"match" => match, "steps" => steps ++ [%{"text" => "Done."}]}

  defp install(context, turns),
    do: FakeAcp.install_pi(context, %{"turns" => turns ++ FakeAcp.pi_turns()}, enabled: true)

  defp requests(context, title \\ nil) do
    id = World.thread_id(context, title || context.thread)
    StreamState.list(HalC2.Streams.Server.state(HalC2.Streams.ensure(id)), "runtime-request")
  end

  # The thread's `count`th request once it is there, whatever became of it since.
  defp await_nth_request(context, count, title \\ nil) do
    World.await_stream(
      World.thread_id(context, title || context.thread),
      &Enum.at(StreamState.list(&1, "runtime-request"), count - 1),
      @run_ms
    )
  end

  defp card(context, request, title \\ nil) do
    id = World.thread_id(context, title || context.thread)

    World.await_stream(id, fn state ->
      Enum.find(
        StreamState.list(state, "turn-item"),
        &(&1["type"] == "approval_request" and &1["requestId"] == request["id"])
      )
    end)
  end

  defp answer(context, request, decision, title \\ nil) do
    Orchestration.dispatch(%{
      "type" => "runtime-request.respond",
      "commandId" => "cmd-#{System.unique_integer([:positive])}",
      "threadId" => World.thread_id(context, title || context.thread),
      "requestId" => request["id"],
      "decision" => decision
    })
  end

  # --- calls longer than an approval shows ---

  # A command of over 4,000 characters, the same up to its `ending`.
  defp long_call(ending) do
    input = %{"command" => "echo " <> String.duplicate("a", 5_000) <> " && " <> ending}
    asks = PiExtension.asks("bash", input)
    assert asks["title"] == "Allow bash?"
    %{"tool" => "bash", "args" => input, "asks" => asks}
  end

  step "the user approved a Pi tool call longer than 4,000 characters with \"Always allow this session\"",
       context do
    approved = long_call("ls")

    context =
      context
      |> install([
        script("the long command", [approved]),
        script("the same command", [approved]),
        script("another ending", [long_call("rm -r build")])
      ])
      |> FakeAcp.thread("Work", "approval-required")
      |> FakeAcp.send_message("run the long command")

    request = await_nth_request(context, 1)
    assert {:ok, _} = answer(context, request, "acceptForSession")
    FakeAcp.await_run(context, "completed")

    # The answer is remembered for the very same call, which is not asked again.
    context = FakeAcp.send_message(context, "run the same command")
    FakeAcp.await_runs(context, 2)
    assert [_] = requests(context)
    context
  end

  step "Pi requests another tool call with the same first 4,000 characters and a different ending",
       context do
    FakeAcp.send_message(context, "run another ending")
  end

  step "the user is asked to approve the second call separately", context do
    request = await_nth_request(context, 2)
    assert %{"status" => "pending", "kind" => "command"} = request
    assert length(ran(context)) == 2

    # The card owns up to what it leaves out.
    assert card(context, request)["prompt"] =~ "more characters are not shown"
    assert {:ok, _} = answer(context, request, "decline")
    FakeAcp.await_runs(context, 3)
    assert length(ran(context)) == 2
    context
  end

  # The Pi processes that served a thread, not the ones that read models.
  defp thread_starts(context) do
    Enum.filter(
      FakeAcp.starts(context),
      &("rpc" in &1["argv"] and "--no-session" not in &1["argv"])
    )
  end

  defp ran(context), do: for(%{"tool" => tool} <- FakeAcp.log(context), do: tool)

  # --- a thread without HAL-C2's tools ---

  step "the thread has no HAL-C2 tools credential", context do
    Mc.ensure(HalC2.Mcp)
    FakeAcp.settings(&Map.put(&1, "enableAgentBrowserAccess", false))
    assert HalC2.Mcp.for_agent(World.thread_id(context, context.thread), "pi") == nil
    context
  end

  step "the user is asked for approval", context do
    request = await_nth_request(context, 1)
    assert %{"status" => "pending", "kind" => "command"} = request

    # Pi was started without the tools, and with that environment HAL-C2's extension
    # asks before the command and stops one the user declines.
    assert [%{"env" => env}] = thread_starts(context)
    # (An empty variable is unset for the child.)
    for name <- ["HAL_C2_MCP_URL", "HAL_C2_MCP_BEARER_TOKEN"], do: assert(env[name] in [nil, ""])
    event = %{"type" => "tool_call", "toolName" => "bash", "input" => %{"command" => "ls"}}

    assert %{"confirms" => [%{"title" => "Allow bash?"}], "result" => %{"block" => true}} =
             PiExtension.run("tool_call", event, %{}, env)

    context
  end

  # --- HAL-C2's own tools ---

  @tools %{
    "a HAL-C2 tool marked read-only" => "mcp__hal-c2__hal_c2_background_wait",
    "a HAL-C2 tool that changes something" => "mcp__hal-c2__delegate_task",
    "a read-only tool from another MCP server" => "mcp__files__read_file"
  }

  step ~r/^Pi calls (?<tool>a HAL-C2 tool marked read-only|a HAL-C2 tool that changes something|a read-only tool from another MCP server)$/,
       %{args: [tool]} = context do
    Mc.ensure(HalC2.Mcp)
    name = Map.fetch!(@tools, tool)
    server = HalC2.Mcp.for_agent(World.thread_id(context, context.thread), "pi")
    env = PiExtension.env(server, "approval-required")
    event = %{"type" => "tool_call", "toolName" => name, "input" => %{}}
    told = PiExtension.run("tool_call", event, %{}, env)

    # The MC's own tools are there, read from it by the extension.
    assert name =~ "mcp__files__" or name in Enum.map(told["tools"], & &1["name"])

    step = %{"tool" => name, "args" => %{}, "asks" => List.first(told["confirms"])}

    context
    |> FakeAcp.configure(
      &Map.update!(&1, "turns", fn turns -> [script("your", [step]) | turns] end)
    )
    |> FakeAcp.send_message("use your tool")
  end

  # "it is asked for approval" and "it is allowed without asking" are in common_steps.exs.

  # --- an approval Pi stops waiting for ---

  @deploy %{"method" => "confirm", "title" => "Deploy?", "message" => "Deploy to production?"}

  # One thread whose Pi gives up, and one whose Pi dies long before it would.
  step "a Pi extension asked the user to approve with a time limit", context do
    ask = fn ms -> %{"ui" => Map.put(@deploy, "timeout", ms)} end

    context =
      context
      |> install([
        script("deploy soon", [ask.(500), %{"until" => "again"}, %{"ui" => @deploy}]),
        script("deploy later", [ask.(600_000)]),
        script("deploy once more", [%{"ui" => @deploy}])
      ])
      |> FakeAcp.thread("Dying")
      |> FakeAcp.send_message("deploy later")

    dying = await_nth_request(context, 1)
    [%{"pid" => pid}] = thread_starts(context)

    context = context |> FakeAcp.thread("Waiting") |> FakeAcp.send_message("deploy soon")
    waiting = await_nth_request(context, 1)
    Map.merge(context, %{dying: dying, dying_pid: pid, waiting: waiting})
  end

  step "the time limit passes, or the Pi process dies, before the user answers", context do
    assert %{"status" => "pending"} = await_nth_request(context, 1, "Dying")
    {_, 0} = System.cmd("kill", ["-9", Integer.to_string(context.dying_pid)])
    context
  end

  step "the approval is no longer pending", context do
    for {title, asked, status} <- [
          {"Waiting", context.waiting, "expired"},
          {"Dying", context.dying, "expired"}
        ] do
      World.await_stream(World.thread_id(context, title), fn state ->
        StreamState.get(state, "runtime-request")[asked["id"]]["status"] == status
      end)

      assert card(context, asked, title)["status"] == "cancelled"
      assert [_] = requests(context, title)
    end

    # Pi went on by itself: its turn still runs.
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(World.thread_id(context, "Waiting")))
    assert [%{"status" => "running"}] = StreamState.list(state, "run")
    context
  end

  step "an answer the user sends afterwards is refused and not remembered", context do
    for {title, asked, refusal} <- [
          {"Waiting", context.waiting,
           "No pending Pi extension request #{context.waiting["id"]}"},
          {"Dying", context.dying,
           "Provider session failed before this runtime request was resolved."}
        ] do
      assert {:error, ^refusal} = answer(context, asked, "acceptForSession", title)
    end

    # The same question again is the user's to answer.
    File.write!(Path.join(FakeAcp.fake(context).dir, "again"), "")
    assert %{"status" => "pending"} = await_nth_request(context, 2, "Waiting")
    context = FakeAcp.send_message(context, "deploy once more", "Dying")
    assert %{"status" => "pending"} = await_nth_request(context, 2, "Dying")

    # And the late answers never reached Pi.
    assert FakeAcp.received_type(context, "extension_ui_response") == []
    context
  end
end
