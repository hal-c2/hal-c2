defmodule HalC2.AcpBusyPropTest do
  @moduledoc """
  A registry agent that is still at its last turn and refuses the next prompt with "Agent is
  already processing", until it is ready, the user stops the turn, or it or the thread's
  runtime ends. Whatever the order:

  - the turn goes on while the agent refuses it, and completes on one answer once it is
    ready;
  - a stopped turn ends interrupted, and one whose agent or runtime ended fails, also when
    the agent ended with the prompt on its way again, and the agent is never sent that
    turn's prompt again;
  - a stopped turn is recorded as one the agent never got, also when the stop came
    with the prompt on its way again;
  - the next turn is answered, on one prompt when the agent is ready.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.JsonRpc.Connection
  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @tid "busy-thread"
  @registry "acpRegistry_busy"
  @fake Path.expand("../../test/support/fake_acme_agent.py", __DIR__)
  # As in `HalC2.AcpEndingPropTest`: a turn's end waits for git on a busy disk.
  @wait_ms 120_000

  property "a prompt a busy agent refuses is sent again until it is taken, stopped or lost",
    numtests: HalC2.Prop.numtests(12),
    max_size: 8 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()

            try do
              {history, state, result} = run_commands(__MODULE__, cmds)

              (result == :ok)
              |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
              |> aggregate(command_names(cmds))
            after
              end_case()
            end
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model: the turns sent, and the one the agent is too busy for

  def initial_state, do: %{turns: 0, waiting: false}

  def command(%{waiting: true} = state) do
    frequency([
      {3, {:call, __MODULE__, :ready, [state.turns - 1]}},
      {3, {:call, __MODULE__, :stop, [state.turns - 1]}},
      {2, {:call, __MODULE__, :stop_resent, [state.turns - 1]}},
      {2, {:call, __MODULE__, :end_agent, [state.turns - 1]}},
      {2, {:call, __MODULE__, :end_agent_resent, [state.turns - 1]}},
      {2, {:call, __MODULE__, :crash_runtime, [state.turns - 1]}}
    ])
  end

  def command(state) do
    frequency([
      {1, {:call, __MODULE__, :turn, [state.turns]}},
      {4, {:call, __MODULE__, :refused, [state.turns]}}
    ])
  end

  def precondition(state, {:call, _, command, [n]}) when command in [:turn, :refused],
    do: not state.waiting and n == state.turns

  def precondition(state, {:call, _, _command, [n]}), do: state.waiting and n == state.turns - 1

  def next_state(state, _result, {:call, _, :turn, _}), do: %{state | turns: state.turns + 1}

  def next_state(state, _result, {:call, _, :refused, _}),
    do: %{state | turns: state.turns + 1, waiting: true}

  def next_state(state, _result, _call), do: %{state | waiting: false}

  # The last number counts the prompts of earlier turns that went out after their end.
  def postcondition(_state, {:call, _, :turn, _}, result),
    do: result == {"completed", "Hello from acme", 1, 0}

  def postcondition(_state, {:call, _, :refused, _}, result), do: result == {"running", 0}

  def postcondition(_state, {:call, _, :ready, _}, result),
    do: result == {"completed", "Hello from acme"}

  def postcondition(_state, {:call, _, stop, _}, result)
      when stop in [:stop, :stop_resent],
      do: result == {"interrupted", true}

  def postcondition(_state, {:call, _, _ended, _}, result), do: result == "failed"

  # --- commands

  def turn(n) do
    send_message(n)
    {status, said} = ended(n)
    {status, said, prompts(n), late_prompts()}
  end

  # The agent has refused the turn's prompt twice, and the turn runs on.
  def refused(n) do
    File.write!(busy_file(), "")
    send_message(n)
    HalC2.Test.AcpFixtures.await_log(ctx(), "acme", fn _ -> prompts(n) >= 2 end)
    {run(stream(), n)["status"], late_prompts()}
  end

  def ready(n) do
    File.rm!(busy_file())
    ended(n)
  end

  def stop(n) do
    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid})
    never_got(n)
  end

  # The stop comes while the prompt is out again, before the agent refuses it.
  def stop_resent(n) do
    conn = resent()
    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid})
    :sys.resume(conn)
    never_got(n)
  end

  # The turn's prompt is out again on a connection that is held up.
  defp resent do
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    %{conn: conn, turn: %{ids: %{run: run}}} = :sys.get_state(runtime)
    :sys.suspend(conn)
    send(runtime, {:acp_busy_retry, run})
    :sys.get_state(runtime)
    conn
  end

  defp never_got(n), do: {over(n), run(stream(), n)["unsent"] == true}

  def end_agent(n) do
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    %{conn: conn} = :sys.get_state(runtime)
    {_, 0} = System.cmd("kill", ["-KILL", "#{Connection.os_pid(conn)}"])
    over(n)
  end

  # The agent ends while the prompt is out again: the runtime hears that the prompt never
  # reached it before it hears of the end.
  def end_agent_resent(n) do
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    finish = HalC2.Test.GoneAtSend.finish(Connection.os_pid(:sys.get_state(runtime).conn))
    conn = resent()
    finish.()
    :sys.resume(conn)
    over(n)
  end

  def crash_runtime(n) do
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      @wait_ms -> raise "the runtime did not end"
    end

    over(n)
  end

  # The turn ended without the agent taking it. The agent stays busy until then, so it
  # answers no prompt of it; what it is sent later shows in `late_prompts/0`.
  defp over(n) do
    {status, _said} = ended(n)
    Process.put(:over, [{n, prompts(n)} | Process.get(:over)])
    File.rm!(busy_file())
    status
  end

  defp late_prompts, do: Enum.sum_by(Process.get(:over), fn {n, count} -> prompts(n) - count end)

  # How often the agent, by whatever process, was sent turn `n`'s message: it comes last in
  # a prompt, also in one that starts a session with the conversation so far.
  defp prompts(n) do
    Enum.count(HalC2.Test.AcpFixtures.requests(ctx(), "acme", "session/prompt"), fn request ->
      text = Enum.map_join(request["params"]["prompt"], "\n", &(&1["text"] || ""))
      String.ends_with?(String.trim(text), "Turn #{n}.")
    end)
  end

  defp send_message(n) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{n}",
        "text" => "Turn #{n}.",
        "modelSelection" => %{"instanceId" => @registry, "model" => "acme/fast"}
      })
  end

  # How the turn ended, and what the agent said in it.
  defp ended(n) do
    await(fn state ->
      run = run(state, n)

      if run["status"] in ~w(completed failed interrupted) do
        said =
          for item <- StreamState.list(state, "turn-item"),
              item["type"] == "assistant_message" and item["runId"] == run["id"],
              do: item["text"]

        {run["status"], Enum.join(said, "\n")}
      end
    end)
  end

  defp run(state, n),
    do: Enum.find(StreamState.list(state, "run"), &(&1["userMessageId"] == "m#{n}"))

  defp ctx, do: %{acp: %{dir: Process.get(:fake_dir)}}
  defp busy_file, do: Path.join(Process.get(:fake_dir), "acme.busy")

  defp stream, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))

  defp await(find) do
    find.(stream()) ||
      receive do
        {:hal_c2_stream, @tid, _} -> await(find)
      after
        @wait_ms -> raise "the turn got no further: #{runtime_stack()}"
      end
  end

  # Where the thread's runtime stands, so a turn that never ends says what holds it.
  defp runtime_stack do
    with [{pid, _}] <- Registry.lookup(HalC2.Acp.Registry, @tid),
         {:current_stacktrace, stack} <- Process.info(pid, :current_stacktrace) do
      "its runtime is at\n" <> Exception.format_stacktrace(stack)
    else
      _ -> "its runtime is gone"
    end
  end

  defp start_case do
    Application.put_env(:hal_c2, :acp_busy_retry_ms, 15)
    home = HalC2.Prop.scratch_home("acp-busy")
    Process.put(:fake_dir, home)
    Process.put(:over, [])
    work = Path.join(home, "work")
    File.mkdir_p!(work)

    {_, 0} =
      System.cmd("git", ~w(init -q -b main), cd: work, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])

    File.write!(Path.join(home, "control.json"), JSON.encode!(%{"acme" => %{}}))

    Application.put_env(:hal_c2, :acp_commands, %{
      @registry => ["python3", "-u", @fake, "--control", home, "--name", "acme"]
    })

    HalC2.Prop.start_services([
      HalC2.Settings,
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      {Registry, keys: :unique, name: HalC2.Acp.Registry},
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one}
    ])

    put_registry_agent()
    HalC2.Acp.drop(@registry)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Busy",
        "modelSelection" => %{"instanceId" => @registry, "model" => "acme/fast"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
  end

  # The catalog is in memory, so nothing reaches the network.
  defp put_registry_agent do
    binary = %{HalC2.Acp.Catalog.platform() => %{"archive" => "", "cmd" => "./acme"}}

    agent = %{
      "id" => "acme",
      "name" => "acme",
      "version" => "1.0.0",
      "distribution" => %{"binary" => binary}
    }

    HalC2.PersistentTerm.put(
      {HalC2.Acp.Catalog, :index},
      {System.system_time(:millisecond), [agent]}
    )

    {_, version} = HalC2.Settings.get()

    instance = %{
      "driver" => "acpRegistry",
      "enabled" => true,
      "config" => %{"agentId" => "acme"}
    }

    {:ok, _} = HalC2.Settings.put(%{"providerInstances" => %{@registry => instance}}, version)
  end

  defp end_case do
    HalC2.Prop.stop_services()
    HalC2.Acp.drop(@registry)
    Application.delete_env(:hal_c2, :acp_commands)
    Application.delete_env(:hal_c2, :acp_busy_retry_ms)
    :persistent_term.erase({HalC2.Acp.Catalog, :index})
  end
end
