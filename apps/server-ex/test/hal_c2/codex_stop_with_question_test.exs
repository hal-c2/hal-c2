defmodule HalC2.CodexStopWithQuestionTest do
  # hal-c2#4348: a stop of a turn with a question open asked Codex to stop, then wrote the
  # question's end, and only then answered. With the store holding that write, the user
  # read that Codex had not started the turn and the stop could not be delivered.
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Survey"

  test "a stop Codex was asked for is answered while the store holds the question's end",
       %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "ask: Which color?")

    request = World.await_request(context, @thread)
    thread_id = World.thread_id(context, @thread)
    [run] = World.runs(context, @thread)

    # A stop that waits on the write is given up a second after it was made.
    HalC2.Test.Env.put_app(:effect_attempt_limits, %{"provider-turn.interrupt" => 2_000})
    HalC2.Test.Env.put_app(:store_hook, {__MODULE__, :hold_write, [self(), thread_id]})
    stop = Task.async(fn -> HalC2.Codex.ThreadRuntime.interrupt(thread_id, run["id"]) end)

    assert_receive {:appending, store}, 5_000
    answer = Task.await(stop)
    Application.delete_env(:hal_c2, :store_hook)
    send(store, :go)
    assert answer == :ok

    World.await_runs(context, @thread, ["interrupted"])
    requests = StreamState.get(World.stream(context, @thread), "runtime-request")
    assert %{"status" => "cancelled"} = requests[request["id"]]
  end

  @doc false
  def hold_write(test, thread_id, :append_change, thread_id) do
    send(test, {:appending, self()})
    receive do: (:go -> :ok)
  end

  def hold_write(_test, _thread_id, _stage, _stream), do: :ok
end
