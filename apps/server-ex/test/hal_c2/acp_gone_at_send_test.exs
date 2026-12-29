defmodule HalC2.Acp.GoneAtSendTest do
  # hal-c2#4039: an agent that exited between turns, its end not handled yet, was sent the
  # next message as if it lived, and the turn failed with nobody having read it.
  use ExUnit.Case, async: false

  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.GoneAtSend
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    ctx =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> Acp.ready()
      |> Acp.publish()

    Acp.add_registry_instance("acme", "acme")
    %{ctx: ctx}
  end

  # The end is behind the message in the runtime's mailbox, or comes as the prompt is written.
  for agent <- ~w(acme opencode grok cursor), how <- [:taking, :writing] do
    test "a message sent as an idle #{agent} agent ends goes to a new one (#{how})", %{ctx: ctx} do
      {ctx, thread} = answered(ctx, unquote(agent))
      end_agent(ctx, unquote(agent), thread, unquote(how))

      Acp.follow_up(ctx, "Work", "which model")
      assert [_, %{"status" => "completed"}] = Acp.await_runs(thread, 2)
      assert Acp.assistant_text(thread) =~ "model: "
      assert [_, new] = prompted(ctx, unquote(agent))
      assert [_, %{"pid" => pid}] = prompts(ctx, unquote(agent))
      assert pid == new["pid"]
      assert [_, _] = user_messages(thread)
    end
  end

  test "a model change that meets the ended agent goes to the new one with its message", %{
    ctx: ctx
  } do
    {ctx, thread} = answered(ctx, "acme")
    end_agent(ctx, "acme", thread, :taking)

    Acp.follow_up(ctx, "Work", "which model", %{
      "modelSelection" => %{"instanceId" => "acme", "model" => "acme/smart"}
    })

    assert [_, %{"status" => "completed"}] = Acp.await_runs(thread, 2)
    assert Acp.assistant_text(thread) =~ "model: acme/smart"
    assert [_, _] = prompts(ctx, "acme")
  end

  test "a prompt the agent may have taken is never sent again", %{ctx: ctx} do
    {ctx, thread} = answered(ctx, "acme")

    Acp.follow_up(ctx, "Work", "crash")
    assert [_, %{"status" => "failed"}] = Acp.await_runs(thread, 2)
    assert [_, _] = prompts(ctx, "acme")
    assert [_] = prompted(ctx, "acme")

    Acp.follow_up(ctx, "Work", "which model")
    assert [_, _, %{"status" => "completed"}] = Acp.await_runs(thread, 3)
  end

  test "an agent that ends every time fails the turn once, with what it printed", %{ctx: ctx} do
    {ctx, thread} = answered(ctx, "acme")

    dying = %{"die" => ["initialize"], "stderr" => "the disk is full\n", "exitCode" => 3}
    Acp.control(ctx, "acme", dying)
    before = length(Acp.session_launches(ctx, "acme"))
    end_agent(ctx, "acme", thread, :writing)
    Acp.follow_up(ctx, "Work", "never sent")
    assert [_, %{"status" => "failed", "failure" => failure}] = Acp.await_runs(thread, 2)
    assert failure =~ "the disk is full"
    assert length(Acp.session_launches(ctx, "acme")) == before + 1
    assert [_] = prompts(ctx, "acme")

    Acp.control(ctx, "acme", %{"die" => []})
    handed_once(ctx, thread, "never sent")
  end

  test "a stop pressed as the agent ends stops the turn, on no new agent", %{ctx: ctx} do
    {ctx, thread} = answered(ctx, "acme")
    release = hold_prompt(ctx, "acme", thread)

    Acp.follow_up(ctx, "Work", "never sent")
    assert_receive {:sending, conn}, 10_000

    {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => thread})
    release.(conn)

    assert [_, %{"status" => "interrupted", "unsent" => true}] = Acp.await_runs(thread, 2)
    assert [_] = prompts(ctx, "acme")
    assert [_] = prompted(ctx, "acme")

    # The next run brings the message nobody read (hal-c2#4060).
    Acp.follow_up(ctx, "Work", "which model")
    assert [_, _, %{"status" => "completed"}] = Acp.await_runs(thread, 3)
    assert words(List.last(prompts(ctx, "acme"))) =~ "User: never sent"
  end

  test "a stop pressed as an agent started for the turn ends stops it", %{ctx: ctx} do
    ctx = ctx |> Acp.run_as("acme", "acme") |> Acp.launch("Work", "acme", "wait for me")
    thread = ctx.threads["Work"]
    Acp.await_stream(thread, &running?/1)
    runtime = taken(thread)
    kill = GoneAtSend.finish(pid(ctx, "acme"))

    # The stop is recorded, and the runtime hears of it behind the agent's end.
    :sys.suspend(runtime)

    stopping =
      Task.async(fn ->
        HalC2.Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => thread})
      end)

    Acp.await_stream(thread, &stop_asked?/1)
    kill.()
    :sys.resume(runtime)
    Task.await(stopping, 10_000)

    # The agent had the prompt, so no other gets it.
    assert [%{"status" => status} = run] = Acp.await_runs(thread, 1)
    assert status in ~w(interrupted failed)
    refute run["unsent"]
    assert [_] = prompts(ctx, "acme")
  end

  test "an agent that ends as it resumes the session loses neither it nor its words", %{
    ctx: ctx
  } do
    {ctx, thread} = answered(ctx, "acme")
    dying = %{"die" => ["session/resume"], "stderr" => "the disk is full\n", "exitCode" => 3}
    Acp.control(ctx, "acme", dying)
    end_agent(ctx, "acme", thread, :taking)

    Acp.follow_up(ctx, "Work", "never sent")
    assert [_, %{"status" => "failed", "failure" => failure}] = Acp.await_runs(thread, 2)
    assert failure =~ "the disk is full"
    assert [_] = Acp.requests(ctx, "acme", "session/resume")

    Acp.control(ctx, "acme", %{"die" => []})
    handed_once(ctx, thread, "never sent")
    # The thread's conversation went on in its session.
    assert [first, last, _] = prompts(ctx, "acme")
    assert first["params"]["sessionId"] == last["params"]["sessionId"]
  end

  test "a steer behind a prompt the agent never got goes to the new one, once", %{ctx: ctx} do
    {ctx, thread} = answered(ctx, "opencode")
    release = hold_prompt(ctx, "opencode", thread)
    Acp.follow_up(ctx, "Work", "which model")
    assert_receive {:sending, conn}, 10_000
    Acp.await_stream(thread, &running?/1)

    steer(ctx, "which model, again")
    release.(conn)

    assert [_, %{"status" => "completed"}] = Acp.await_runs(thread, 2)
    assert [_, sent, steered] = prompts(ctx, "opencode")
    assert sent["pid"] == steered["pid"]
    assert words(sent) =~ "which model"
    refute words(sent) =~ "again"
    assert words(steered) =~ "which model, again"
    assert [_, _, _] = user_messages(thread)
  end

  test "a steer that meets the ended agent of a turn it had becomes the next turn", %{ctx: ctx} do
    {ctx, thread} = answered(ctx, "opencode")
    Acp.follow_up(ctx, "Work", "wait for me")
    Acp.await_stream(thread, &running?/1)
    taken(thread)
    end_agent(ctx, "opencode", thread, :taking)

    steer(ctx, "which model")

    assert [_, %{"status" => "failed"}, %{"status" => "completed"}] = Acp.await_runs(thread, 3)
    assert [_, waiting, steered] = prompts(ctx, "opencode")
    assert words(waiting) =~ "wait for me"
    assert words(steered) =~ "which model"
    assert [_, _, _] = user_messages(thread)
  end

  test "the agent of a durable program that ended unheard of is replaced too", %{ctx: ctx} do
    HalC2.Test.Env.put_app(:durable_programs, true)
    HalC2.Test.Env.put_app(:durable_look_seconds, 1)
    {ctx, thread} = answered(ctx, "acme")

    for {how, n} <- [taking: 2, writing: 3] do
      end_agent(ctx, "acme", thread, how)
      Acp.follow_up(ctx, "Work", "which model")
      assert %{"status" => "completed"} = thread |> Acp.await_runs(n) |> List.last()
      assert length(prompts(ctx, "acme")) == n
    end

    # Its program ends with the test, not at the watcher's next look.
    {runtime, conn} = runtime(thread)
    ref = Process.monitor(conn)
    GenServer.stop(runtime, :shutdown)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
  end

  # The runtime of a turn the MC's last version sent kept nothing to send again.
  test "a turn an older version sent fails as it did", %{ctx: ctx} do
    {ctx, thread} = answered(ctx, "acme")
    release = hold_prompt(ctx, "acme", thread)
    Acp.follow_up(ctx, "Work", "which model")
    assert_receive {:sending, conn}, 10_000
    {runtime, _} = runtime(thread)
    :sys.replace_state(runtime, &%{&1 | turn: Map.delete(&1.turn, :resend)})
    release.(conn)

    assert [_, %{"status" => "failed", "failure" => failure}] = Acp.await_runs(thread, 2)
    assert failure =~ "SIGKILL"
    assert [_] = prompts(ctx, "acme")

    Acp.follow_up(ctx, "Work", "which model")
    assert [_, _, %{"status" => "completed"}] = Acp.await_runs(thread, 3)
  end

  # The next run brings the failed second one's message, which the agent never got, and the
  # one after it does not (hal-c2#4185).
  defp handed_once(ctx, thread, text) do
    Acp.follow_up(ctx, "Work", "which model")
    assert [_, %{"unsent" => true}, %{"status" => "completed"}] = Acp.await_runs(thread, 3)
    assert [_before, _after] = String.split(words(List.last(prompts(ctx, "acme"))), text)

    Acp.follow_up(ctx, "Work", "which model")
    assert [_, _, _, %{"status" => "completed"}] = Acp.await_runs(thread, 4)
    refute words(List.last(prompts(ctx, "acme"))) =~ text
  end

  defp answered(ctx, agent) do
    if agent != "acme", do: Acp.put_provider(agent, %{"enabled" => true})

    ctx =
      ctx |> Acp.run_as(agent, agent) |> Acp.launch("Work", agent, "hello", model: "acme/fast")

    thread = ctx.threads["Work"]
    assert [%{"status" => "completed"}] = Acp.await_runs(thread, 1)
    {ctx, thread}
  end

  defp end_agent(ctx, agent, thread, how) do
    {runtime, conn} = runtime(thread)
    finish = GoneAtSend.finish(pid(ctx, agent))

    case how do
      :taking -> GoneAtSend.before_call(runtime, conn, finish)
      :writing -> GoneAtSend.at_write(conn, "session/prompt", finish)
    end
  end

  # Holds the connection as it takes up the thread's next prompt, telling the test so; the
  # function returned ends the agent then, and lets the connection write the prompt.
  defp hold_prompt(ctx, agent, thread) do
    {_runtime, conn} = runtime(thread)
    finish = GoneAtSend.finish(pid(ctx, agent))
    test = self()

    GoneAtSend.at_write(conn, "session/prompt", fn ->
      send(test, {:sending, self()})

      receive do
        :release -> finish.()
      after
        10_000 -> raise "the prompt was never released"
      end
    end)

    &send(&1, :release)
  end

  # The runtime, once the agent has read the prompt of the thread's running turn: it reads
  # in order, so it has by the time it answers a call made after.
  defp taken(thread) do
    {runtime, conn} = runtime(thread)
    HalC2.JsonRpc.Connection.call(conn, "test/seen", %{}, 10_000)
    runtime
  end

  defp steer(ctx, text) do
    Acp.follow_up(ctx, "Work", text, %{"dispatchMode" => %{"type" => "start_immediately"}})
  end

  defp running?(state),
    do: Enum.any?(HalC2.StreamState.list(state, "run"), &(&1["status"] == "running"))

  defp stop_asked?(state) do
    state
    |> HalC2.StreamState.list("turn-item")
    |> Enum.any?(&(&1["type"] == "run_interrupt_request"))
  end

  defp words(prompt), do: Enum.map_join(prompt["params"]["prompt"], "\n", &(&1["text"] || ""))

  defp runtime(thread) do
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, thread)
    {runtime, :sys.get_state(runtime).conn}
  end

  # The process that was sent the thread's last prompt.
  defp pid(ctx, agent), do: List.last(prompts(ctx, agent))["pid"]

  # The launches that were sent a prompt: a status check starts the agent too.
  defp prompted(ctx, agent) do
    pids = MapSet.new(prompts(ctx, agent), & &1["pid"])
    Enum.filter(Acp.launches(ctx, agent), &(&1["pid"] in pids))
  end

  defp prompts(ctx, agent), do: Acp.requests(ctx, agent, "session/prompt")

  defp user_messages(thread) do
    thread
    |> Acp.stream()
    |> HalC2.StreamState.list("message")
    |> Enum.filter(&(&1["role"] == "user"))
  end
end
