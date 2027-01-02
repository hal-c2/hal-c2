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

  # The bundled agents run one process per thread, so the process threads share here is a
  # provider plugin's: one server for all of them, with a program of its own.
  @shared_plugin """
  defmodule HalC2PluginFixture.Shared do
    @behaviour HalC2.Plugins.ProviderAdapter

    def manifest do
      %{
        id: "shared",
        name: "Shared",
        version: "1.0.0",
        api_version: 1,
        settings: [],
        provider: %{
          driver: "shared",
          name: "Shared",
          capabilities: [],
          models: [%{slug: "shared-1", name: "Shared One"}]
        }
      }
    end

    def start_turn(thread_id, turn) do
      sessions = HalC2.Plugins.sessions("shared")

      server =
        case DynamicSupervisor.which_children(sessions) do
          [{_, pid, _, _} | _] when is_pid(pid) ->
            pid

          _ ->
            {:ok, pid} =
              DynamicSupervisor.start_child(sessions, %{
                id: :server,
                start: {GenServer, :start_link, [HalC2PluginFixture.Shared.Server, nil]},
                restart: :temporary
              })

            pid
        end

      GenServer.call(server, {:turn, thread_id, turn})
    end
  end

  defmodule HalC2PluginFixture.Shared.Server do
    use GenServer
    alias HalC2.Orchestration.TurnWriter

    def init(nil) do
      {:ok, sub} = HalC2.Subprocess.start(["sh", "-c", "while read l; do :; done"])
      {:ok, %{program: HalC2.Subprocess.os_pid(sub), turns: %{}}}
    end

    def handle_call({:turn, thread_id, turn}, _from, state) do
      ids = Map.put(turn.ids, :provider_turn, "provider-turn:shared:\#{turn.ids.run}")
      turn = %{thread_id: thread_id, turn: %{turn | ids: ids}, items: %{}, buffer: %{}, flush_timer: nil}
      TurnWriter.started(turn)
      send(Process.whereis(:hal_c2_plugin_probe), {:shared_turn, thread_id, self(), state.program})
      {:reply, :ok, put_in(state.turns[thread_id], turn)}
    end

    def handle_call({:finish, thread_id}, _from, state) do
      TurnWriter.finish(state.turns[thread_id], "completed", nil)
      {:reply, :ok, state}
    end

    def handle_info(_message, state), do: {:noreply, state}
  end
  """

  step ~r/^"(?<thread>[^"]+)" and (?<others>two threads that are working|only idle threads) share one provider process$/,
       %{args: [thread, others]} = context do
    Fixtures.probe()

    context =
      context
      |> World.providers()
      |> Fixtures.install("shared", @shared_plugin)
      |> Fixtures.enable("shared")

    context =
      for name <- ["other 1", "other 2"], reduce: context do
        context ->
          context = context |> World.create_thread(name) |> shared_turn(name)

          if others == "only idle threads" do
            :ok = GenServer.call(context.runtime, {:finish, World.thread_id(context, name)})
            World.await_latest_run(context, name, "completed")
          end

          context
      end

    {server, program} = {context.runtime, context.program}
    context = shared_turn(context, thread)
    assert {context.runtime, context.program} == {server, program}
    run = World.latest_run(context, thread)
    Map.merge(context, %{thread: thread, running: run["id"], others: ["other 1", "other 2"]})
  end

  @doc false
  def turn_ended(context, thread) do
    assert {:ok, _} = context.reply, "the force stop failed: #{inspect(context.reply)}"
    Runs.await_status(context, context.running, "interrupted")
    assert World.latest_run(context, thread)["id"] == context.running
    context
  end

  step "the process keeps running and the user is told it still serves 2 working threads",
       context do
    assert Process.alive?(context.runtime)
    refute HalC2.Subprocess.Orphans.gone?(context.program)
    for name <- context.others, do: assert(World.latest_run(context, name)["status"] == "running")

    assert forced_end(context) ==
             "Force stopped by user. Its agent's process still serves 2 working threads."

    context
  end

  step "the process is released and the idle threads reopen it on their next turn", context do
    {released, program} = {context.runtime, context.program}
    refute Process.alive?(released)
    assert HalC2.Subprocess.Orphans.gone?(program)
    assert forced_end(context) == "Force stopped by user"

    context = Enum.reduce(context.others, context, &shared_turn(&2, &1))
    assert context.runtime != released
    refute HalC2.Subprocess.Orphans.gone?(context.program)
    context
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

  # A turn of the thread, held open in the shared process.
  defp shared_turn(context, thread) do
    context =
      context
      |> World.patch_thread(thread, %{
        "modelSelection" => %{"instanceId" => "shared", "model" => "shared-1"},
        "providerInstanceId" => "shared"
      })
      |> World.dispatch_message(thread, "Work")

    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    id = World.thread_id(context, thread)
    assert_receive {:shared_turn, ^id, server, program}, 30_000
    World.await_latest_run(context, thread, "running")
    Map.merge(context, %{runtime: server, program: program})
  end

  # What the thread says of how the turn that was force stopped ended.
  defp forced_end(context) do
    assert [%{"message" => message}] =
             World.state(context, context.thread)
             |> HalC2.StreamState.list("turn-item")
             |> Enum.filter(
               &(&1["type"] == "run_interrupt_result" and &1["runId"] == context.running)
             )

    message
  end
end
