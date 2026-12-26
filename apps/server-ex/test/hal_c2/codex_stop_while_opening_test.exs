defmodule HalC2.CodexStopWhileOpeningTest do
  # hal-c2#1737 for Codex: a stop that came while the runtime opened its Codex thread
  # waited behind the opening, and Codex got `turn/start` and then `turn/interrupt`.
  # And hal-c2#4185: a turn whose Codex thread could not be opened.
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Survey"

  test "a Codex turn stopped while its thread opens never reaches Codex", %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "hello")

    World.await_runs(context, @thread, ["completed"])

    # Released, as an idle thread is, so the next turn opens the Codex thread again.
    {runtime, _} = World.codex_runtime(context, @thread)
    :ok = GenServer.call(runtime, :release)

    hold = Path.join(dir, "hold-open")
    File.write!(hold, "")
    World.put_env("FAKE_CODEX_HOLD_OPEN", hold)
    trace = System.fetch_env!("FAKE_CODEX_TRACE")
    File.write!(trace, "")

    # Codex opens its thread with `Connection.call/3`.
    HalC2.Test.CallTrace.calls(
      {HalC2.JsonRpc.Connection, :call, 3},
      [[:_, "thread/resume", :_], [:_, "thread/start", :_]]
    )

    # Starting the turn waits on the opening the fake holds, so it runs aside.
    sending = Task.async(fn -> World.post_message(context, @thread, "never sent") end)
    assert_receive {:trace, _, :call, {_, :call, [_, "thread/" <> _, _]}}, 10_000

    thread_id = World.thread_id(context, @thread)

    stop =
      Task.async(fn ->
        HalC2.Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => thread_id})
      end)

    World.await_state(context, @thread, fn state ->
      state
      |> StreamState.list("turn-item")
      |> Enum.any?(&(&1["type"] == "run_interrupt_request"))
    end)

    File.rm!(hold)
    Task.await(sending, 10_000)
    assert {:ok, _} = Task.await(stop, 10_000)
    World.await_runs(context, @thread, ["completed", "interrupted"])

    methods =
      for line <- String.split(File.read!(trace), "\n", trim: true),
          do: get_in(JSON.decode!(line), ["in", "method"])

    assert Enum.any?(methods, &(&1 in ["thread/start", "thread/resume"]))
    refute "turn/start" in methods
    refute "turn/interrupt" in methods
    assert [nil, true] = context |> World.runs(@thread) |> Enum.map(& &1["unsent"])

    # The thread it opened takes the next turn, and the message Codex never got with it
    # (hal-c2#4060), once.
    World.post_message(context, @thread, "hello again")
    World.await_runs(context, @thread, ["completed", "interrupted", "completed"])
    assert [told] = Regex.scan(~r/User: never sent/, File.read!(trace))
    assert told == ["User: never sent"]

    File.write!(trace, "")
    World.post_message(context, @thread, "and again")
    World.await_runs(context, @thread, ["completed", "interrupted", "completed", "completed"])
    refute File.read!(trace) =~ "never sent"
  end

  for {agent, instance} <- [
        {"the same agent", "codex"},
        {"another agent", "claudeAgent"}
      ] do
    test "a message whose Codex thread did not open goes along with the next to #{agent}, once",
         %{tmp_dir: dir} do
      context =
        %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
        |> World.create_project("shop")
        |> then(&World.put_client(&1, World.client(&1)))
        |> World.fake_providers()

      Mc.Host.provider_homes(context)
      inputs = Path.join(context.mc.home, "codex-inputs.jsonl")
      World.put_os_env("FAKE_CODEX_INPUT_LOG", inputs)
      context = World.log_claude_prompts(context)
      context = World.launch_on(context, @thread, "codex", "hello")
      World.await_runs(context, @thread, ["completed"])
      assert given(context, "codex") =~ "hello"
      {runtime, _} = World.codex_runtime(context, @thread)
      :ok = GenServer.call(runtime, :release)

      refusal = Path.join(dir, "refuse-open")
      File.write!(refusal, "Codex is busy.")
      World.put_env("FAKE_CODEX_REFUSE_OPEN", refusal)
      World.post_message(context, @thread, "never sent")
      World.await_runs(context, @thread, ["completed", "failed"])
      refute given(context, unquote(instance)) =~ "never sent"

      # What the run records outlives the MC that recorded it.
      File.rm!(refusal)
      context = %{context | mc: Mc.restart(context.mc), clients: %{}}
      context = World.put_client(context, World.client(context))

      model = %{"codex" => "gpt-5.5", "claudeAgent" => "claude-sonnet-5"}[unquote(instance)]
      selection = %{"modelSelection" => %{"instanceId" => unquote(instance), "model" => model}}
      World.post_message(context, @thread, "hello again", selection)
      World.await_runs(context, @thread, ["completed", "failed", "completed"])
      assert [_before, _after] = String.split(given(context, unquote(instance)), "never sent")

      World.post_message(context, @thread, "and again", selection)
      World.await_runs(context, @thread, ["completed", "failed", "completed", "completed"])
      assert [_before, _after] = String.split(given(context, unquote(instance)), "never sent")
    end
  end

  # All the prompts the agent got.
  defp given(context, "codex"),
    do: context |> World.provider_inputs(".whole") |> Enum.map_join("\n", &JSON.encode!/1)

  defp given(context, "claudeAgent"), do: Enum.join(World.claude_prompts(context), "\n")
end
