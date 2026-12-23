defmodule HalC2.TurnAfterUpdateTest do
  # A turn that has to start its provider's CLI waits for an update replacing that CLI;
  # one that goes on with the CLI it has does not. Whether it has to is the runtime's to
  # say: one that is alive may still need a new CLI.
  use ExUnit.Case, async: false

  alias HalC2.ProviderUpdates
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("demo")
      |> then(&World.put_client(&1, World.client(&1)))

    context = context |> World.agents() |> World.providers()
    World.put_app_env(:provider_update_checks, false)
    test = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:hal_c2, :provider_updates, :wait],
        fn _, _, %{instance: instance}, _ -> send(test, {:wait, instance}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    {:ok, context: context}
  end

  # An update of `instance` that runs until `updated/1`.
  defp updating(instance) do
    owner = spawn(fn -> receive(do: (:done -> :ok)) end)
    key = {ProviderUpdates, instance, :state}
    until = System.monotonic_time(:millisecond) + :timer.minutes(5)
    :persistent_term.put(key, %{:owner => owner, :until => until, "status" => "running"})
    on_exit(fn -> :persistent_term.erase(key) end)
    {key, owner}
  end

  defp updated({key, owner}) do
    :persistent_term.erase(key)
    send(owner, :done)
  end

  defp instance(context, id, driver),
    do: World.update_settings(context, %{"providerInstances" => %{id => %{"driver" => driver}}})

  # The turn starts as its message is accepted, so the dispatch waits with it.
  defp message(context, instance, text \\ "say again") do
    selection = %{"instanceId" => instance, "model" => model(instance)}
    command = World.message_command(context, "t", text, %{"modelSelection" => selection})
    Task.async(fn -> HalC2.Orchestration.dispatch(command) end)
  end

  defp model("claude" <> _), do: "sonnet"
  defp model("codex" <> _), do: "gpt-5.4"
  defp model(_), do: "default"

  defp first_turn(context, instance, text \\ "say hello") do
    context = World.launch_on(context, "t", instance, text)
    World.await_runs(context, "t", ["completed"], 15_000)
    refute_received {:wait, _}
    context
  end

  # The message's turn waits for `update`, reaching its provider only once that ended.
  defp waits(context, instance, update, runs \\ ["completed", "completed"]) do
    task = message(context, instance)
    assert_receive {:wait, _}, 15_000
    assert List.last(statuses(context)) == "starting"
    updated(update)
    assert {:ok, _} = Task.await(task, 30_000)
    World.await_runs(context, "t", runs, 15_000)
  end

  defp statuses(context) do
    context
    |> World.state("t")
    |> HalC2.StreamState.list("run")
    |> Enum.sort_by(& &1["ordinal"])
    |> Enum.map(& &1["status"])
  end

  # A Codex of its own file, so replacing the file replaces the binary.
  defp own_codex(dir) do
    path = Path.join(dir, "codex")
    fake = Path.expand("../support/fake_codex.py", __DIR__)
    File.write!(path, "#!/bin/sh\nexec python3 -u '#{fake}' \"$@\"\n")
    File.chmod!(path, 0o755)
    World.put_app_env(:codex_command, [path])
    path
  end

  defp replace(path), do: File.write!(path, File.read!(path) <> "# a newer one\n")

  defp runtime(registry, context) do
    [{pid, _}] = Registry.lookup(registry, World.thread_id(context, "t"))
    pid
  end

  defp stop(context) do
    run = context |> World.state("t") |> HalC2.StreamState.list("run") |> List.last()

    HalC2.Orchestration.dispatch(%{
      "type" => "run.interrupt",
      "threadId" => World.thread_id(context, "t"),
      "runId" => run["id"]
    })
  end

  test "a turn that goes on with its live CLI does not wait", %{context: context} do
    context = first_turn(context, "codex")
    updating("codex")
    assert {:ok, _} = context |> message("codex") |> Task.await(15_000)
    World.await_runs(context, "t", ["completed", "completed"], 15_000)
    refute_received {:wait, _}
  end

  test "a turn on another Codex instance than the live CLI's waits", %{context: context} do
    context = context |> instance("codex-work", "codex") |> first_turn("codex")
    waits(context, "codex-work", updating("codex"))
  end

  test "a turn whose Codex was replaced since its CLI started waits",
       %{context: context, tmp_dir: dir} do
    codex = own_codex(dir)
    context = first_turn(context, "codex")
    # The installer has already put the new file there, and is not done.
    update = updating("codex")
    replace(codex)
    waits(context, "codex", update)
  end

  test "a turn whose live runtime's CLI ended waits", %{context: context} do
    context = first_turn(context, "codex")
    runtime = runtime(HalC2.Codex.Registry, context)
    GenServer.stop(:sys.get_state(runtime).conn)
    assert :sys.get_state(runtime).conn == nil
    waits(context, "codex", updating("codex"))
  end

  test "a turn that needs another Claude process waits", %{context: context} do
    context = context |> instance("claude-work", "claudeAgent") |> first_turn("claudeAgent")
    update = updating("claudeAgent")
    assert {:ok, _} = context |> message("claudeAgent") |> Task.await(15_000)
    World.await_runs(context, "t", ["completed", "completed"], 15_000)
    refute_received {:wait, _}
    waits(context, "claude-work", update, ["completed", "completed", "completed"])
  end

  test "a turn that needs another agent process waits", %{context: context} do
    context = first_turn(context, "opencode")
    update = updating("opencode")
    assert {:ok, _} = context |> message("opencode") |> Task.await(15_000)
    World.await_runs(context, "t", ["completed", "completed"], 15_000)
    refute_received {:wait, _}

    # An agent takes its access mode as it starts.
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.runtime-mode.set",
        "threadId" => World.thread_id(context, "t"),
        "runtimeMode" => "approval-required"
      })

    waits(context, "opencode", update, ["completed", "completed", "completed"])
  end

  # An ACP agent's turn names its instance as its driver.
  test "an agent's first turn waits for an update of the driver's other instance",
       %{context: context} do
    # The fake agent, before the instance is there to be checked: without it, an instance
    # of OpenCode runs the `opencode` of the machine the test is on.
    commands = Application.get_env(:hal_c2, :acp_commands)
    World.put_app_env(:acp_commands, Map.put(commands, "oc-work", commands["opencode"]))
    context = context |> instance("oc-work", "opencode") |> World.create_thread("t")
    waits(context, "oc-work", updating("opencode"), ["completed"])
  end

  test "a turn that waits for an update can be stopped", %{context: context} do
    context = World.create_thread(context, "t")
    update = updating("codex")
    task = message(context, "codex")
    assert_receive {:wait, "codex"}, 15_000
    assert {:ok, _} = stop(context)
    Task.await(task, 15_000)
    World.await_runs(context, "t", ["interrupted"], 15_000)
    updated(update)
    assert World.codex_requests(context, "turn/start") == []
  end

  # The runtime stops the work it left running, and has never heard of the turn.
  test "a waiting turn is stopped with the background work of the turn before it",
       %{context: context, tmp_dir: dir} do
    codex = own_codex(dir)
    context = first_turn(context, "codex", "run it in the background")
    update = updating("codex")
    replace(codex)
    task = message(context, "codex")
    assert_receive {:wait, "codex"}, 15_000
    assert {:ok, _} = stop(context)
    Task.await(task, 15_000)
    World.await_runs(context, "t", ["completed", "interrupted"], 15_000)
    updated(update)
    assert length(World.codex_requests(context, "turn/start")) == 1
  end
end
