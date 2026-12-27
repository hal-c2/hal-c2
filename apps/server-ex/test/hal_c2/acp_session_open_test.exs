defmodule HalC2.AcpSessionOpenTest do
  # How an ACP agent's session opens: what the agent reports of it before its answer, a
  # load that replays the session's history, and an agent that ends meanwhile.
  use ExUnit.Case, async: false

  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  @modes ["ask", "code"]
  @to_code %{"sessionUpdate" => "current_mode_update", "currentModeId" => "code"}

  setup %{tmp_dir: dir} do
    mc = Mc.start(dir)

    ctx =
      %{mc: mc, clients: %{}, projects: %{}, threads: %{}, vars: %{}}
      |> World.create_project("shop")
      |> Acp.ready()
      |> Acp.publish()
      |> Acp.run_as("acme", "acme")

    Acp.add_registry_instance("acme", "acme")
    %{ctx: ctx}
  end

  describe "a mode the agent reports before its session's answer" do
    test "is the mode the session opened in, so the one picked is set", %{ctx: ctx} do
      Acp.control(ctx, "acme", %{"legacyModes" => @modes, "early" => [@to_code]})

      ctx =
        Acp.launch(ctx, "Work", "acme", "which model",
          options: [%{"id" => "mode", "value" => "ask"}]
        )

      assert [%{"status" => "completed"}] = Acp.await_runs(ctx.threads["Work"], 1)

      assert [%{"params" => %{"modeId" => "ask"}}] = Acp.requests(ctx, "acme", "session/set_mode")
      assert runtime_state(ctx).config["mode"] == "ask"
    end

    test "stays when none is picked", %{ctx: ctx} do
      Acp.control(ctx, "acme", %{"legacyModes" => @modes, "early" => [@to_code]})
      ctx = Acp.launch(ctx, "Work", "acme", "which model")
      assert [%{"status" => "completed"}] = Acp.await_runs(ctx.threads["Work"], 1)

      assert [] = Acp.requests(ctx, "acme", "session/set_mode")
      state = runtime_state(ctx)
      assert state.config["mode"] == "code"
      assert state.opened_config["mode"] == "code"
    end

    test "is no mode of this session when it names another", %{ctx: ctx} do
      other = Map.put(@to_code, "_session", "someone-else")
      Acp.control(ctx, "acme", %{"legacyModes" => @modes, "early" => [other]})
      ctx = Acp.launch(ctx, "Work", "acme", "which model")
      assert [%{"status" => "completed"}] = Acp.await_runs(ctx.threads["Work"], 1)
      assert runtime_state(ctx).config["mode"] == "ask"
    end
  end

  # Upstream's AcpSessionRuntime ends such a load two seconds after the last replayed update.
  describe "a load that replays the session and never answers" do
    setup %{ctx: ctx} do
      Application.put_env(:hal_c2, :acp_load_quiet_ms, 300)
      on_exit(fn -> Application.delete_env(:hal_c2, :acp_load_quiet_ms) end)
      Acp.control(ctx, "acme", %{"resume" => false})
      ctx = Acp.launch(ctx, "Work", "acme", "hello")
      assert [%{"status" => "completed"}] = Acp.await_runs(ctx.threads["Work"], 1)
      end_session(ctx)
      %{ctx: ctx}
    end

    test "is done once it goes quiet, in the thread's own session", %{ctx: ctx} do
      Acp.control(ctx, "acme", %{"loadAnswers" => false, "loadReplay" => [said("history")]})
      assert_goes_on(ctx)
      refute Acp.assistant_text(ctx.threads["Work"]) =~ "history"
    end

    test "is done although another session and empty chunks go on", %{ctx: ctx} do
      keeps = [Map.put(said("other"), "_session", "someone-else"), said("")]

      Acp.control(ctx, "acme", %{
        "loadAnswers" => false,
        "loadReplay" => [said("history")],
        "loadKeeps" => keeps
      })

      assert_goes_on(ctx)
    end

    test "that goes on replaying fails at the load's deadline, for a new session", %{ctx: ctx} do
      Application.put_env(:hal_c2, :acp_load_timeout_ms, 1_000)
      on_exit(fn -> Application.delete_env(:hal_c2, :acp_load_timeout_ms) end)
      Acp.control(ctx, "acme", %{"loadAnswers" => false, "loadKeeps" => [said("history")]})
      Acp.follow_up(ctx, "Work", "which model")
      assert [_, %{"status" => "completed"}] = Acp.await_runs(ctx.threads["Work"], 2)

      # The new session is handed the thread.
      assert [first, second] = Acp.requests(ctx, "acme", "session/prompt")
      assert first["params"]["sessionId"] != second["params"]["sessionId"]
      assert Enum.map_join(second["params"]["prompt"], & &1["text"]) =~ "hello"
      refute Acp.assistant_text(ctx.threads["Work"]) =~ "history"
    end

    test "that replays nothing waits for the deadline, not the quiet", %{ctx: ctx} do
      Application.put_env(:hal_c2, :acp_load_timeout_ms, 1_000)
      on_exit(fn -> Application.delete_env(:hal_c2, :acp_load_timeout_ms) end)
      Acp.control(ctx, "acme", %{"loadAnswers" => false})
      Acp.follow_up(ctx, "Work", "which model")
      assert [_, %{"status" => "completed"}] = Acp.await_runs(ctx.threads["Work"], 2)
      assert [_, _] = Enum.uniq_by(prompts(ctx), & &1["params"]["sessionId"])
    end
  end

  test "history the agent marks as replayed is not shown after its load either", %{ctx: ctx} do
    marked = Map.put(said("history"), "_meta", %{"isReplay" => true})

    Acp.launch(ctx, "Work", "acme", "updates " <> JSON.encode!([said("now"), marked]))
    |> then(fn ctx ->
      assert [%{"status" => "completed"}] = Acp.await_runs(ctx.threads["Work"], 1)
      text = Acp.assistant_text(ctx.threads["Work"])
      assert text =~ "now"
      refute text =~ "history"
    end)
  end

  # Upstream #28419.
  describe "an agent that ends while its session opens" do
    test "says how, where to look and what it printed, on a new session", %{ctx: ctx} do
      Acp.control(ctx, "acme", %{"die" => ["session/new"], "exitCode" => 3, "stderr" => "no disk"})

      ctx = Acp.launch(ctx, "Work", "acme", "hello")

      assert [%{"status" => "failed", "failure" => failure}] =
               Acp.await_runs(ctx.threads["Work"], 1)

      assert failure ==
               "acme ended while opening its session, with exit code 3. " <>
                 "Check the MC's logs for details.\nno disk"
    end

    for {offers, method} <- [{true, "session/resume"}, {false, "session/load"}] do
      test "names the signal, not the session, on #{method}", %{ctx: ctx} do
        Acp.control(ctx, "acme", %{"resume" => unquote(offers)})
        ctx = Acp.launch(ctx, "Work", "acme", "hello")
        assert [%{"status" => "completed"}] = Acp.await_runs(ctx.threads["Work"], 1)
        end_session(ctx)

        Acp.control(ctx, "acme", %{"die" => [unquote(method)], "dieBy" => "SIGKILL"})
        Acp.follow_up(ctx, "Work", "hello again")
        assert [_, %{"failure" => failure}] = Acp.await_runs(ctx.threads["Work"], 2)

        assert failure ==
                 ~s(acme ended while opening its session, by the signal "SIGKILL". ) <>
                   "Check the MC's logs for details."
      end
    end
  end

  test "a stop the agent never confirms says so, and ends the agent", %{ctx: ctx} do
    Application.put_env(:hal_c2, :acp_cancel_timeout_ms, 300)
    on_exit(fn -> Application.delete_env(:hal_c2, :acp_cancel_timeout_ms) end)
    File.write!(Path.join(Acp.dir(ctx), "acme.uncancelled"), "")
    ctx = Acp.launch(ctx, "Work", "acme", "wait")
    thread = ctx.threads["Work"]
    Acp.await_stream(thread, fn _ -> prompts(ctx) != [] end)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "commandId" => "stop",
        "threadId" => thread
      })

    assert [%{"status" => "interrupted"}] = Acp.await_runs(thread, 1)
    items = HalC2.StreamState.list(Acp.stream(thread), "turn-item")

    assert [
             "Stopped by user; the agent did not acknowledge cancellation before the interrupt timeout"
           ] =
             for(%{"type" => "run_interrupt_result"} = item <- items, do: item["message"])
  end

  defp said(text) do
    %{
      "sessionUpdate" => "agent_message_chunk",
      "messageId" => "old",
      "content" => %{"type" => "text", "text" => text}
    }
  end

  defp assert_goes_on(ctx) do
    Acp.follow_up(ctx, "Work", "which model")
    assert [_, %{"status" => "completed"}] = Acp.await_runs(ctx.threads["Work"], 2)
    assert [_] = Acp.requests(ctx, "acme", "session/load")
    assert [_] = Enum.uniq_by(prompts(ctx), & &1["params"]["sessionId"])
  end

  defp prompts(ctx), do: Acp.requests(ctx, "acme", "session/prompt")

  defp end_session(ctx), do: :ok = HalC2.Orchestration.release_session(ctx.threads["Work"])

  defp runtime_state(ctx) do
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, ctx.threads["Work"])
    :sys.get_state(runtime)
  end
end
