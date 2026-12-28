defmodule HalC2.WakeTest do
  use ExUnit.Case, async: false

  alias HalC2.Orchestration.Wake
  alias HalC2.StreamState

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(Wake)

    thread_id = "thread-#{System.unique_integer([:positive])}"

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => thread_id,
        "projectId" => "project-1",
        "title" => "Woken",
        "modelSelection" => %{"instanceId" => "claude", "model" => "claude-opus"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    on_exit(fn ->
      Application.delete_env(:hal_c2, :wake_hook)
      Application.delete_env(:hal_c2, :wake_pause)
    end)

    %{thread_id: thread_id}
  end

  @doc false
  # Refuses the first try, takes the next, and tells the test each one.
  def refuse_first(test, command) do
    send(test, {:tried, command})

    case Process.get(:tried) do
      nil ->
        Process.put(:tried, true)
        {:error, "not yet"}

      true ->
        {:ok, :sent}
    end
  end

  @doc false
  def no_pause(_attempt), do: 0

  # A refused try used to lose the instance that woke, so the retry went out on the
  # model of the thread's latest run, another provider's.
  test "a retried wake keeps the model of the provider that woke", %{thread_id: thread_id} do
    codex = %{"instanceId" => "codex", "model" => "gpt-5.4"}
    claude = %{"instanceId" => "claude", "model" => "claude-opus"}

    for {id, ordinal, selection} <- [{"run:1", 1, codex}, {"run:2", 2, claude}] do
      run = %{
        "id" => id,
        "ordinal" => ordinal,
        "status" => "completed",
        "modelSelection" => selection
      }

      {:ok, _} =
        HalC2.Streams.commit(thread_id, :thread, [{"run", id, HalC2.Patch.diff(nil, run)}])
    end

    Application.put_env(:hal_c2, :wake_hook, {__MODULE__, :refuse_first, [self()]})
    Application.put_env(:hal_c2, :wake_pause, {__MODULE__, :no_pause, []})

    test = self()

    Wake.deliver(thread_id, %{"text" => "Background command completed"},
      instance: "codex",
      on_sent: fn -> send(test, :sent) end,
      on_dropped: fn -> send(test, :dropped) end
    )

    :ok = Wake.drain()

    assert_received {:tried, %{"modelSelection" => ^codex}}
    assert_received {:tried, %{"modelSelection" => ^codex}}
    refute_received {:tried, _}
    assert_received :sent
    refute_received :sent
    refute_received :dropped
  end

  test "a refused wake is dropped once it is no longer wanted", %{thread_id: thread_id} do
    Application.put_env(:hal_c2, :wake_hook, {__MODULE__, :refuse_first, [self()]})
    Application.put_env(:hal_c2, :wake_pause, {__MODULE__, :no_pause, []})
    test = self()

    Wake.deliver(thread_id, %{"text" => "The drive is full"},
      wanted: fn -> Process.get(:tried) == nil end,
      on_sent: fn -> send(test, :sent) end,
      on_dropped: fn -> send(test, :dropped) end
    )

    :ok = Wake.drain()
    assert_received {:tried, _}
    refute_received {:tried, _}
    assert_received :dropped
    refute_received :sent
  end

  @doc false
  def tried_and_held(test, _command) do
    send(test, {:tried, self()})
    Process.sleep(60_000)
  end

  test "a wake sent while no Wake runs ends with the streams it writes to", %{thread_id: id} do
    :ok = stop_supervised(Wake)
    Application.put_env(:hal_c2, :wake_hook, {__MODULE__, :tried_and_held, [self()]})

    {:ok, pid} = Wake.deliver(id, %{"text" => "Background command completed"})
    assert_receive {:tried, ^pid}
    ref = Process.monitor(pid)
    :ok = stop_supervised(HalC2.Streams)
    assert_receive {:DOWN, ^ref, _, _, _}
  end

  @doc false
  def held_in_git(test, _command) do
    pid = self()

    HalC2.Git.within(60_000, fn ->
      send(test, {:tried, pid})
      Process.sleep(60_000)
    end)
  end

  test "a wake stopped while its message waits for git ends then, and is not tried again",
       %{thread_id: id} do
    Application.put_env(:hal_c2, :wake_hook, {__MODULE__, :held_in_git, [self()]})

    {:ok, pid} = Wake.deliver(id, %{"text" => "Background command completed"})
    assert_receive {:tried, ^pid}
    ref = Process.monitor(pid)
    :ok = stop_supervised(Wake)
    # One tried again is killed at the end of the supervisor's patience instead.
    assert_receive {:DOWN, ^ref, _, _, :shutdown}
  end

  # A follow-up of a subagent's is a task of its caller's (hal-c2#1413), but not once the
  # subagent was put away.
  test "a follow-up wake of an archived subagent is dropped and is no task", %{thread_id: id} do
    caller = "caller-of-" <> id

    child = %{
      "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => caller},
      "archivedAt" => "2026-12-01T10:00:00.000Z"
    }

    {:ok, _} = HalC2.Streams.commit(id, :thread, [{"thread", id, %{"s" => child}}])

    task = %{
      "id" => "task",
      "threadId" => caller,
      "origin" => "app_owned",
      "childThreadId" => id,
      "status" => "completed"
    }

    {:ok, _} = HalC2.Streams.commit(caller, :thread, [{"subagent", "task", %{"s" => task}}])
    Application.put_env(:hal_c2, :wake_hook, {__MODULE__, :refuse_first, [self()]})
    test = self()

    Wake.deliver(id, %{"text" => "Background command completed"},
      follow_up: true,
      on_sent: fn -> send(test, :sent) end,
      on_dropped: fn -> send(test, :dropped) end
    )

    :ok = Wake.drain()
    assert_received :dropped
    refute_received :sent
    refute_received {:tried, _}
    assert [%{"id" => "task"}] = StreamState.list(HalC2.Streams.state(caller), "subagent")
  end

  describe "begin_work/3" do
    test "answers work that ends in time, and work that crashes" do
      assert answer(5_000, fn -> :done end) == {:ok, :done}
      assert {:exit, {:error, %RuntimeError{}}} = answer(5_000, fn -> raise "no" end)

      :ok = Wake.drain()
      refute_received {:late, _}
    end

    test "hands on what work that outlasts the wait ends with" do
      for {ending, answer} <- [
            {fn -> :done end, {:ok, :done}},
            {fn -> exit(:no) end, {:exit, {:exit, :no}}}
          ] do
        test = self()

        work = fn ->
          send(test, {:working, self()})
          receive do: (:go -> ending.())
        end

        assert answer(0, work) == :late
        assert_receive {:working, pid}
        refute_received {:late, _}
        send(pid, :go)
        assert_receive {:late, ^answer}
      end
    end
  end

  defp answer(wait, work) do
    late = {__MODULE__, :late, [self()]}
    HalC2.Pump.resume(__MODULE__, Wake.begin_work({:erlang, :apply, [work, []]}, late, wait))
  end

  def step(work, event), do: Wake.step_work(work, event)
  def late(test, ended), do: send(test, {:late, ended})
end
