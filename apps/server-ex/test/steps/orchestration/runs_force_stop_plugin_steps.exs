defmodule HalC2.Steps.Orchestration.RunsForceStopPlugin do
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.Orchestration.Runs
  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Test.Mc.World

  # Force stop of a turn a provider plugin runs in a runtime of its own (upstream
  # #27252): the runtime, under the plugin's sessions supervisor, ignores Stop, and it
  # and a helper it started each run a program that names no thread. The programs are
  # frozen with SIGSTOP, as kernel memory throttling freezes them.

  @stuck_plugin """
  defmodule HalC2PluginFixture.Stuck do
    @behaviour HalC2.Plugins.ProviderAdapter
    alias HalC2.Orchestration.TurnWriter

    @program ["sh", "-c", "while read l; do :; done"]

    def manifest do
      %{
        id: "stuck",
        name: "Stuck",
        version: "1.0.0",
        api_version: 1,
        settings: [],
        provider: %{
          driver: "stuck",
          name: "Stuck",
          capabilities: [],
          models: [%{slug: "stuck-1", name: "Stuck One"}]
        }
      }
    end

    def start_turn(thread_id, turn) do
      {:ok, _} =
        DynamicSupervisor.start_child(HalC2.Plugins.sessions("stuck"), %{
          id: :turn,
          start: {Task, :start_link, [fn -> run(thread_id, turn) end]},
          restart: :temporary
        })

      :ok
    end

    defp run(thread_id, turn) do
      ids = Map.put(turn.ids, :provider_turn, "provider-turn:stuck:\#{turn.ids.run}")
      state = %{thread_id: thread_id, turn: %{turn | ids: ids}, items: %{}, buffer: %{}, flush_timer: nil}
      {:ok, own} = HalC2.Subprocess.start(@program)
      runtime = self()

      {:ok, helper} =
        Task.start_link(fn ->
          {:ok, sub} = HalC2.Subprocess.start(@program)
          send(runtime, {:helper_program, HalC2.Subprocess.os_pid(sub)})
          Process.sleep(:infinity)
        end)

      helper_program =
        receive do
          {:helper_program, pid} -> pid
        after
          5_000 -> raise "the helper started no program"
        end

      TurnWriter.started(state)

      send(
        Process.whereis(:hal_c2_plugin_probe),
        {:stuck_runtime, self(), helper, [HalC2.Subprocess.os_pid(own), helper_program]}
      )

      # Never ends the turn, Stop or not.
      Process.sleep(:infinity)
    end
  end
  """

  step "a provider plugin runs the turn of {string} in a runtime of its own that ignores Stop",
       %{args: [thread]} = context do
    Fixtures.probe()

    context =
      context
      |> World.providers()
      |> Fixtures.install("stuck", @stuck_plugin)
      |> Fixtures.enable("stuck")
      |> World.patch_thread(thread, %{
        "modelSelection" => %{"instanceId" => "stuck", "model" => "stuck-1"},
        "providerInstanceId" => "stuck"
      })
      |> World.dispatch_message(thread, "Work")

    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    assert_receive {:stuck_runtime, runtime, helper, programs}, 5_000
    run = World.await_latest_run(context, thread, "running")

    for pid <- programs do
      {_, 0} = System.cmd("kill", ["-STOP", Integer.to_string(pid)])

      ExUnit.Callbacks.on_exit(fn ->
        System.cmd("kill", ["-CONT", Integer.to_string(pid)], stderr_to_stdout: true)
      end)
    end

    Map.merge(context, %{
      thread: thread,
      running: run["id"],
      runtime: runtime,
      helper: helper,
      programs: programs
    })
  end

  step "the user force stops {string}", %{args: [thread]} = context do
    World.command(context, %{
      "type" => "run.force-stop",
      "threadId" => World.thread_id(context, thread),
      "runId" => context.running
    })
  end

  step "the plugin's runtime for {string} and every program it started are killed, even while the kernel throttles them",
       %{args: [thread]} = context do
    assert {:ok, _} = context.reply, "the force stop failed: #{inspect(context.reply)}"
    refute Process.alive?(context.runtime)
    refute Process.alive?(context.helper)
    for pid <- context.programs, do: assert(HalC2.Subprocess.Orphans.gone?(pid))
    Runs.await_status(context, context.running, "interrupted")
    assert World.latest_run(context, thread)["id"] == context.running
    context
  end
end
