defmodule HalC2.SharedForceStopPropTest do
  @moduledoc """
  A state machine over the user's Force stop (`run.force-stop`, upstream #27252) of threads
  whose turns one provider process runs, as a provider plugin may: threads start turns in
  it, the provider ends them, and the user force stops them, in any order.

  The promise: a Force stop ends its own thread's turn and no other's. While others work in
  the process it stays, and the end says how many it still serves; with none left working
  the process goes, and the next turn, whichever thread's, starts another.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @threads ["shared-1", "shared-2", "shared-3"]

  defmodule Adapter do
    @moduledoc false
    @behaviour HalC2.Plugins.ProviderAdapter

    @impl true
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

    @impl true
    def start_turn(thread_id, turn) do
      server =
        server() ||
          elem(
            DynamicSupervisor.start_child(HalC2.Plugins.sessions("shared"), %{
              id: :server,
              start: {GenServer, :start_link, [HalC2.SharedForceStopPropTest.Server, nil]},
              restart: :temporary
            }),
            1
          )

      GenServer.call(server, {:turn, thread_id, turn})
    end

    def server do
      case DynamicSupervisor.which_children(HalC2.Plugins.sessions("shared")) do
        [{_, pid, _, _} | _] when is_pid(pid) -> pid
        _ -> nil
      end
    end
  end

  defmodule Server do
    @moduledoc false
    use GenServer
    alias HalC2.Orchestration.TurnWriter

    @impl true
    def init(nil), do: {:ok, %{}}

    @impl true
    def handle_call({:turn, thread_id, turn}, _from, turns) do
      ids = Map.put(turn.ids, :provider_turn, "provider-turn:shared:#{turn.ids.run}")

      turn = %{
        thread_id: thread_id,
        turn: %{turn | ids: ids},
        items: %{},
        buffer: %{},
        flush_timer: nil
      }

      TurnWriter.started(turn)
      {:reply, :ok, Map.put(turns, thread_id, turn)}
    end

    def handle_call({:finish, thread_id}, _from, turns) do
      TurnWriter.finish(turns[thread_id], "completed", nil)
      {:reply, :ok, turns}
    end

    @impl true
    def handle_info(_message, turns), do: {:noreply, turns}
  end

  property "a Force stop ends one thread's turn and takes a shared process only when none works in it",
    numtests: HalC2.Prop.numtests(15),
    max_size: 14 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        {history, state, result} =
          try do
            start()
            run_commands(__MODULE__, cmds)
          after
            HalC2.Prop.stop_services()
          end

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
      end
    end
  end

  defp start do
    home = HalC2.Prop.scratch_home("shared-force-stop")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    HalC2.Prop.put_env(:bundled_plugins, [Adapter])
    HalC2.Prop.put_env(:bundled_packages, [])

    registry = fn name, id ->
      Supervisor.child_spec({Registry, keys: :unique, name: name}, id: id)
    end

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      HalC2.Mcp,
      registry.(HalC2.Codex.Registry, :codex_registry),
      registry.(HalC2.Claude.Registry, :claude_registry),
      registry.(HalC2.Acp.Registry, :acp_registry),
      registry.(HalC2.Pi.Registry, :pi_registry),
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
      HalC2.Settings,
      HalC2.Plugins
    ])

    # A call behind the plugin host's first scan.
    _ = :sys.get_state(HalC2.Plugins, 60_000)

    for id <- @threads do
      :ok = HalC2.Streams.subscribe(id, self(), nil)

      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "thread.create",
          "threadId" => id,
          "projectId" => "project-1",
          "title" => id,
          "modelSelection" => %{"instanceId" => "shared", "model" => "shared-1"},
          "runtimeMode" => "full-access",
          "interactionMode" => "default",
          "worktreePath" => work
        })
    end
  end

  # --- model ---------------------------------------------------------------------

  # working: the threads with a turn in the process. started: how many processes there
  # have been. up?: whether the last of them runs. ended: how each thread's last turn ended.
  def initial_state, do: %{working: [], started: 0, up?: false, ended: %{}}

  def command(state) do
    working = if state.working == [], do: [], else: oneof(state.working)

    frequency(
      for {weight, name, ids} <- [
            {4, :turn, @threads -- state.working},
            {1, :finish, state.working},
            {3, :force_stop, state.working}
          ],
          ids != [],
          do:
            {weight,
             {:call, __MODULE__, name, [if(ids == state.working, do: working, else: oneof(ids))]}}
    )
  end

  def precondition(state, {:call, _, :turn, [id]}), do: id not in state.working
  def precondition(state, {:call, _, _, [id]}), do: id in state.working

  def next_state(state, _result, {:call, _, :turn, [id]}) do
    %{
      state
      | working: [id | state.working],
        started: if(state.up?, do: state.started, else: state.started + 1),
        up?: true,
        ended: Map.delete(state.ended, id)
    }
  end

  def next_state(state, _result, {:call, _, :finish, [id]}),
    do: %{state | working: List.delete(state.working, id), ended: ended(state, id, :completed)}

  def next_state(state, _result, {:call, _, :force_stop, [id]}) do
    left = List.delete(state.working, id)
    %{state | working: left, up?: left != [], ended: ended(state, id, {:forced, length(left)})}
  end

  defp ended(state, id, how), do: Map.put(state.ended, id, how)

  def postcondition(state, call, seen) do
    now = next_state(state, seen, call)

    seen.up? == now.up? and seen.new? == now.started > state.started and
      Enum.all?(@threads, &(seen.threads[&1] == said(now, &1)))
  end

  # A thread's last run, and what its end says.
  defp said(state, id) do
    case state.ended[id] do
      nil -> if id in state.working, do: {"running", nil}
      :completed -> {"completed", nil}
      {:forced, 0} -> {"interrupted", "Force stopped by user"}
      {:forced, 1} -> {"interrupted", served("1 working thread")}
      {:forced, n} -> {"interrupted", served("#{n} working threads")}
    end
  end

  defp served(threads),
    do: "Force stopped by user. Its agent's process still serves #{threads}."

  # --- commands --------------------------------------------------------------------

  def turn(id) do
    before = Adapter.server()

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => id,
        "messageId" => "message-#{System.unique_integer([:positive])}",
        "text" => "Work",
        "attachments" => [],
        "dispatchMode" => %{"type" => "queue_after_active"}
      })

    await(id, "running")
    observed(before)
  end

  def finish(id) do
    before = Adapter.server()
    :ok = GenServer.call(before, {:finish, id})
    await(id, "completed")
    observed(before)
  end

  def force_stop(id) do
    before = Adapter.server()

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "run.force-stop",
        "threadId" => id,
        "runId" => last_run(id)["id"]
      })

    observed(before)
  end

  defp observed(before) do
    server = Adapter.server()

    %{
      up?: server != nil,
      new?: server != nil and server != before,
      threads: Map.new(@threads, &{&1, seen(&1)})
    }
  end

  defp seen(id) do
    with %{} = run <- last_run(id) do
      results =
        for %{"type" => "run_interrupt_result", "runId" => run_id} = item <-
              StreamState.list(HalC2.Streams.state(id), "turn-item"),
            run_id == run["id"],
            do: item["message"]

      {run["status"], List.first(results)}
    end
  end

  defp last_run(id) do
    HalC2.Streams.state(id)
    |> StreamState.list("run")
    |> Enum.max_by(& &1["ordinal"], fn -> nil end)
  end

  defp await(id, status) do
    if last_run(id)["status"] != status do
      receive do
        {:hal_c2_stream, ^id, _} -> await(id, status)
      after
        HalC2.Test.Wait.ms() -> raise "the run of #{id} never was #{status}"
      end
    end
  end
end
