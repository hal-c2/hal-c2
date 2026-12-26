defmodule HalC2.ClaudeSteerTest do
  use ExUnit.Case, async: false

  alias HalC2.Claude.ThreadRuntime

  setup do
    start_supervised!({Registry, keys: :unique, name: HalC2.Claude.Registry})
    on_exit(fn -> Application.delete_env(:hal_c2, :claude_steer_timeout_ms) end)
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
      state = %{
        session: self(),
        steered: 0,
        turn: %{ids: %{run: "run-1"}, launch: %{prompt_effort: nil}}
      }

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
