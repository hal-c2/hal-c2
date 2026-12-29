defmodule HalC2.ClaudeSteerTest do
  use ExUnit.Case, async: false

  alias HalC2.Claude.ThreadRuntime

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    # Where a steer records what the conversation holds with it.
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!({Registry, keys: :unique, name: HalC2.Claude.Registry})

    on_exit(fn ->
      Application.delete_env(:hal_c2, :claude_steer_timeout_ms)
      Application.delete_env(:hal_c2, :claude_background_timeout_ms)
    end)

    :ok
  end

  # As Codex's stand-in test pins for Codex: only the steer call's own timeout may
  # be answered `:held` (the runtime still holds the request); a definite refusal
  # stays a refusal, and a runtime that stops is not a delivery either.
  test "a steer the runtime does not answer in time is taken as held by it" do
    Application.put_env(:hal_c2, :claude_steer_timeout_ms, 50)
    stand_in("thread-1", :hold)

    assert :held = ThreadRuntime.steer("thread-1", "run-1", %{text: "hi", attachments: []})
  end

  test "a refused steer still answers the refusal" do
    stand_in("thread-1", {:error, "no running turn"})

    assert {:error, "no running turn"} =
             ThreadRuntime.steer("thread-1", "run-1", %{text: "hi", attachments: []})
  end

  # Kill the stand-in while the steer call is in flight: killing it first
  # races the Registry dropping its entry, which answers "no running turn"
  # instead of exiting.
  test "a steer whose runtime stops is not taken as held" do
    pid = stand_in("thread-1", :hold)

    task =
      Task.async(fn ->
        catch_exit(ThreadRuntime.steer("thread-1", "run-1", %{text: "hi", attachments: []}))
      end)

    assert_receive :steer_received
    Process.exit(pid, :kill)

    assert Task.await(task)
  end

  # Another agent's or the MC's steer waits for Claude's next tool boundary and cuts
  # nothing short; the user's goes in at once and the part it cuts is swallowed.
  for {priority, sent, steered} <- [{:next, "next", 0}, {:now, "now", 1}] do
    test "a #{priority} steer is sent as #{sent}" do
      state = running(self(), %{})
      message = %{text: "hi", attachments: [], priority: unquote(priority)}

      assert {:reply, :ok, %{steered: unquote(steered)}} =
               ThreadRuntime.handle_call({:steer, "run-1", message}, nil, state)

      assert_received {:"$gen_cast", {:user_message, _content, opts}}
      assert opts[:priority] == unquote(sent)
    end
  end

  # An MC from before v16 only kept whether a part was to be cut.
  test "a steer an older MC sent still has its one part swallowed" do
    {:ok, state} = ThreadRuntime.init("t-steered")

    for {before, now} <- [{true, 1}, {false, 0}, {2, 2}] do
      {:ok, state} = ThreadRuntime.code_change(nil, %{state | v: 15, steered: before}, nil)
      assert state.steered == now
    end
  end

  # The subagents Claude waits on move to the background before the steer that would cut
  # them off (Upstream #19210).
  describe "the user's steer with subagents running" do
    test "moves each one Claude waits on, then goes in" do
      session = session(%{"a" => {:ok, %{"backgrounded" => true}}, "b" => {:ok, %{}}})

      work = %{
        "a" => subagent(),
        "b" => subagent(),
        "already" => %{subagent() | background: true},
        "its own" => Map.put(subagent(), :nested, true),
        "command" => %{background: false}
      }

      assert {:reply, :ok, %{work: moved}} = steer(session, work, :now)
      assert moved == put_in(put_in(work["a"].background, true)["b"].background, true)
      assert [first, second, :steer] = received(3)
      assert Enum.sort([first, second]) == ["a", "b"]
    end

    test "goes in all the same when Claude does not move one" do
      Application.put_env(:hal_c2, :claude_background_timeout_ms, 50)
      work = %{"a" => subagent()}

      for answer <- [{:ok, %{"backgrounded" => false}}, {:error, "unknown request"}, :hold, :stop] do
        assert {:reply, :ok, %{work: ^work}} = steer(session(%{"a" => answer}), work, :now)
        assert_received {:asked, "a"}
        if answer != :stop, do: assert_receive(:steer)
      end
    end

    test "waits once for them all" do
      Application.put_env(:hal_c2, :claude_background_timeout_ms, 50)
      work = Map.new(1..40, &{"#{&1}", subagent()})
      started = System.monotonic_time(:millisecond)

      assert {:reply, :ok, _} =
               steer(session(Map.new(work, fn {id, _} -> {id, :hold} end)), work, :now)

      assert System.monotonic_time(:millisecond) - started < 40 * 50
    end

    test "asks nothing when it waits for Claude's next tool boundary" do
      work = %{"a" => subagent()}
      session = session(%{"a" => {:ok, %{"backgrounded" => true}}})
      assert {:reply, :ok, %{work: ^work}} = steer(session, work, :next)
      assert_receive :steer
      refute_received {:asked, _}
    end
  end

  defp subagent, do: %{sub: %{}, background: false}

  defp steer(session, work, priority) do
    message = %{text: "hi", attachments: [], priority: priority}
    ThreadRuntime.handle_call({:steer, "run-1", message}, nil, running(session, work))
  end

  # A runtime's state while its turn runs, as far as a steer looks at it.
  defp running(session, work) do
    %{
      thread_id: "thread-1",
      session: session,
      steered: 0,
      work: work,
      turn: %{
        ids: %{run: "run-1", provider_turn: "provider-turn-1"},
        launch: %{prompt_effort: nil},
        load: %{base: HalC2.Claude.ConversationLoad.none(), sent: []}
      }
    }
  end

  defp received(0), do: []

  defp received(n) do
    receive do
      {:asked, tool} -> [tool | received(n - 1)]
      :steer -> [:steer | received(n - 1)]
    after
      1_000 -> flunk("#{n} more expected")
    end
  end

  # A session that answers each `background_tasks` request with `answers[tool]`: `:hold`
  # never does, and `:stop` stops it.
  defp session(answers) do
    parent = self()
    pid = spawn(fn -> session_loop(parent, answers) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  defp session_loop(parent, answers) do
    receive do
      {:"$gen_call", from, {:control, "background_tasks", %{"tool_use_id" => tool}}} ->
        send(parent, {:asked, tool})

        case Map.fetch!(answers, tool) do
          :hold -> :ok
          :stop -> exit(:normal)
          answer -> GenServer.reply(from, answer)
        end

        session_loop(parent, answers)

      {:"$gen_cast", {:user_message, _content, _opts}} ->
        send(parent, :steer)
        session_loop(parent, answers)
    end
  end

  # A process standing in for the runtime in its registry: it answers the steer
  # with `steer_reply` (`:hold` never answers it), as a runtime busy with the
  # messages ahead of that call would not.
  defp stand_in(thread_id, steer_reply) do
    parent = self()

    pid =
      spawn(fn ->
        {:ok, _} = Registry.register(HalC2.Claude.Registry, thread_id, nil)
        send(parent, :registered)
        loop(parent, steer_reply)
      end)

    assert_receive :registered
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  defp loop(parent, steer_reply) do
    receive do
      {:"$gen_call", from, {:steer, _run_id, _message}} ->
        send(parent, :steer_received)
        if steer_reply != :hold, do: GenServer.reply(from, steer_reply)
        loop(parent, steer_reply)
    end
  end
end
