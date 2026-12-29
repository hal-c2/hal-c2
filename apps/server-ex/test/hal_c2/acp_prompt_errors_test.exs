defmodule HalC2.Acp.PromptErrorsTest do
  # What the errors an ACP agent answers a prompt with do to the turn
  # (`HalC2.Acp.PromptErrors`), and the answers that say nothing.
  use ExUnit.Case, async: false

  alias HalC2.Acp.PromptErrors
  alias HalC2.Orchestration
  alias HalC2.Orchestration.Recovery
  alias HalC2.StreamState
  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.{Env, GoneAtSend, Mc}
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  defp refused(error), do: {:error, error}

  test "only the refusal of a busy agent sends the prompt again" do
    assert PromptErrors.busy?(refused(%{"message" => "Agent is already processing. Wait."}))
    refute PromptErrors.busy?(refused(%{"message" => "Agent is already gone"}))
    refute PromptErrors.busy?(refused(%{"message" => %{"text" => "odd"}}))
    refute PromptErrors.busy?({:ok, %{"stopReason" => "end_turn"}})
  end

  test "Copilot's lost session is told by its words, in the message or the details" do
    lost = "session event delivery failed: session not found: s1"

    assert PromptErrors.session_lost?(refused(%{"code" => -32603, "message" => lost}))
    refute PromptErrors.session_lost?(refused(%{"code" => -32000, "message" => lost}))
    refute PromptErrors.session_lost?(refused(%{"code" => -32603, "message" => "Internal error"}))

    details = %{"code" => -32603, "message" => "Internal", "data" => %{"details" => lost}}
    assert PromptErrors.session_lost?(refused(details))
    refute PromptErrors.session_lost?(refused(%{details | "data" => "no map"}))
    refute PromptErrors.session_lost?({:ok, %{}})
  end

  test "an agent that went idle on an error keeps its words, or gets a plain sentence" do
    idle = %{"sessionUpdate" => "state_update", "state" => "idle", "stopReason" => "error"}
    plain = %{"message" => "Provider turn failed.", "code" => nil}

    assert PromptErrors.idle(Map.put(idle, "error", %{"code" => 7, "message" => "No credit"})) ==
             %{"message" => "No credit", "code" => 7}

    assert PromptErrors.idle(idle) == plain
    assert PromptErrors.idle(Map.put(idle, "error", "text")) == plain
    assert PromptErrors.idle(Map.put(idle, "error", %{"message" => " "})) == plain
    assert PromptErrors.idle(%{idle | "stopReason" => "end_turn"}) == nil
    assert PromptErrors.idle(%{idle | "state" => "running"}) == nil
  end

  test "Mistral Vibe's own rate limit code is a usage limit of Vibe alone" do
    limited = PromptErrors.vibe_failure("Slow down", -31_001)
    assert %{"class" => "usage_limit", "message" => "Slow down", "code" => "-31001"} = limited
    assert PromptErrors.failure("Slow down", -31_001)["class"] != "usage_limit"

    for code <- [-32_000, -32_603, nil],
        do: assert(PromptErrors.vibe_failure("No", code) == PromptErrors.failure("No", code))
  end

  test "Mistral Vibe's retries are classed by the reason it gives" do
    for {category, class} <- [
          {"rate_limited", "usage_limit"},
          {"server_error", "transport_error"},
          {"timed_out", "transport_error"},
          {"connection", "transport_error"},
          {"new_reason", "provider_error"},
          {nil, "provider_error"}
        ] do
      assert PromptErrors.vibe_retry(category, "Trying again") ==
               %{"class" => class, "message" => "Trying again", "code" => nil}
    end
  end

  describe "a registry agent" do
    setup %{tmp_dir: dir} do
      Env.put_app(:acp_busy_retry_ms, 10)

      ctx =
        %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
        |> World.create_project("shop")
        |> Acp.ready()
        |> Acp.publish()
        |> Acp.run_as("acme", "acme")

      Acp.add_registry_instance("acme", "acme")
      %{ctx: ctx}
    end

    test "that answers a prompt without saying how the turn ended fails it", %{ctx: ctx} do
      run = failed(ctx, "updates [] then answer nothing")
      assert run["failure"] =~ "did not say how its turn ended"
    end

    test "with an error of xAI's rate limit code is not told as Grok's", %{ctx: ctx} do
      run = failed(ctx, ~s(refuse {"code": -32003, "message": "The door is shut"}))
      assert run["failure"] == "The door is shut"

      items = StreamState.list(Acp.stream(run["threadId"]), "turn-item")

      assert [%{"class" => "provider_error", "message" => "The door is shut", "code" => "-32003"}] =
               for(%{"failure" => %{} = failure} <- items, do: failure)
    end

    test "that goes idle on an error before the next prompt went out does not fail it",
         %{ctx: ctx} do
      idle = %{"sessionUpdate" => "state_update", "state" => "idle", "stopReason" => "error"}
      Acp.control(ctx, "acme", %{"beforeSet" => [idle]})
      ctx = Acp.launch(ctx, "Acme", "acme", "Hello", model: "acme/fast")
      thread = ctx.threads["Acme"]
      assert [%{"status" => "completed"}] = Acp.await_runs(thread, 1)

      # The error of the turn before comes as the session is switched for this one.
      selection = %{"instanceId" => "acme", "model" => "acme/smart"}
      Acp.follow_up(ctx, "Acme", "Next", %{"modelSelection" => selection})
      assert [_, %{"status" => "completed"}] = Acp.await_runs(thread, 2)
    end

    test "that refuses a prompt as busy after Stop never had it", %{ctx: ctx} do
      {ctx, thread, runtime} = busy(ctx)
      %{conn: conn, turn: %{ids: %{run: run}}} = :sys.get_state(runtime)

      # The prompt goes out again, and its refusal is held back until Stop was heard.
      :sys.suspend(conn)
      :sys.get_state(runtime)
      send(runtime, {:acp_busy_retry, run})
      refute is_map_key(:sys.get_state(runtime), :busy)
      {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => thread})
      assert %{interrupted: true, turn: %{}} = :sys.get_state(runtime)
      :sys.resume(conn)

      assert [%{"status" => "interrupted", "unsent" => true}] = Acp.await_runs(thread, 1)
      assert next_prompt(ctx, thread) =~ "Hello"
    end

    test "that is closed while it is busy never had the prompt", %{ctx: ctx} do
      # So long between tries that it closes before the second.
      Env.put_app(:acp_busy_retry_ms, 600_000)
      {ctx, thread, runtime} = busy(ctx, 1)
      test = self()

      tell = fn _, event, _ ->
        if inspect(event) =~ "already processing", do: send(test, :refused)
        :told
      end

      # The refusal was heard before this, or is told of.
      :sys.install(runtime, {tell, :told})
      unless is_map_key(:sys.get_state(runtime), :busy), do: assert_receive(:refused, 5_000)
      assert %{busy: true} = :sys.get_state(runtime)
      :ok = GenServer.call(runtime, :close)

      assert [%{"status" => "interrupted", "unsent" => true}] = Acp.await_runs(thread, 1)
      assert next_prompt(ctx, thread) =~ "Hello"
    end

    # Its end is heard of after the prompt that did not reach it, which once sent the turn
    # to a new agent.
    test "that ends as the prompt goes out again fails the turn, on no new agent", %{ctx: ctx} do
      ctx = Acp.launch(ctx, "Acme", "acme", "Hello", model: "acme/fast")
      thread = ctx.threads["Acme"]
      assert [%{"status" => "completed"}] = Acp.await_runs(thread, 1)

      File.write!(Path.join(Acp.dir(ctx), "acme.busy"), "")
      launched = length(Acp.session_launches(ctx, "acme"))
      Acp.follow_up(ctx, "Acme", "Never read")
      Acp.await_log(ctx, "acme", fn _ -> length(prompts(ctx)) >= 3 end)
      [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread)
      %{conn: conn} = :sys.get_state(runtime)
      finish = GoneAtSend.finish(HalC2.JsonRpc.Connection.os_pid(conn))
      GoneAtSend.at_write(conn, "session/prompt", finish)

      assert [_, %{"status" => "failed", "unsent" => true} = run] = Acp.await_runs(thread, 2)
      assert run["failure"] =~ "SIGKILL"
      assert length(Acp.session_launches(ctx, "acme")) == launched
      File.rm!(Path.join(Acp.dir(ctx), "acme.busy"))
    end

    # The timer that sends the prompt again goes with the MC, the agent does not.
    test "that was busy as the MC restarted gets the prompt again after it", %{ctx: ctx} do
      start_supervised!(HalC2.Mcp)
      Env.put_app(:durable_programs, true)
      Env.put_app(:durable_look_seconds, 1)
      on_exit(fn -> Recovery.leaving(false) end)

      busy = Path.join(Acp.dir(ctx), "acme.busy")
      File.write!(busy, "")
      ctx = Acp.launch(ctx, "Acme", "acme", "Hello")
      thread = ctx.threads["Acme"]
      Acp.await_log(ctx, "acme", fn _ -> length(prompts(ctx)) >= 2 end)

      [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread)
      ref = Process.monitor(:sys.get_state(runtime).conn)
      Recovery.leaving(true)
      GenServer.stop(runtime, :shutdown)
      assert_receive {:DOWN, ^ref, _, _, _}, 5_000
      :sys.get_state(HalC2.Subprocess.Orphans)
      Recovery.leaving(false)

      before = length(prompts(ctx))
      survivor = Map.fetch!(HalC2.Subprocess.Durable.survivors_peek(), thread)
      :ok = HalC2.Acp.ThreadRuntime.adopt(thread, survivor)
      Acp.await_log(ctx, "acme", fn _ -> length(prompts(ctx)) > before end)
      File.rm!(busy)
      assert [%{"status" => "completed"}] = Acp.await_runs(thread, 1)

      [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread)
      ref = Process.monitor(:sys.get_state(runtime).conn)
      GenServer.stop(runtime, :shutdown)
      assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    end
  end

  # A thread whose busy agent was sent its first message `times` times.
  defp busy(ctx, times \\ 2) do
    File.write!(Path.join(Acp.dir(ctx), "acme.busy"), "")
    ctx = Acp.launch(ctx, "Acme", "acme", "Hello")
    Acp.await_log(ctx, "acme", fn _ -> length(prompts(ctx)) >= times end)
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, ctx.threads["Acme"])
    {ctx, ctx.threads["Acme"], runtime}
  end

  # What the agent, ready again, is sent with the thread's next message.
  defp next_prompt(ctx, thread) do
    File.rm!(Path.join(Acp.dir(ctx), "acme.busy"))
    Acp.follow_up(ctx, "Acme", "Next")
    assert [_, %{"status" => "completed"}] = Acp.await_runs(thread, 2)
    Enum.map_join(List.last(prompts(ctx))["params"]["prompt"], "\n", &(&1["text"] || ""))
  end

  defp prompts(ctx), do: Acp.requests(ctx, "acme", "session/prompt")

  defp failed(ctx, text) do
    ctx = Acp.launch(ctx, "Acme", "acme", text)
    assert [%{"status" => "failed"} = run] = Acp.await_runs(ctx.threads["Acme"], 1)
    run
  end
end
