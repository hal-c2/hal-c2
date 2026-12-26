defmodule HalC2.AcpEndingPropTest do
  @moduledoc """
  An ACP agent that ends by itself, idle or in a turn, among turns it answers and
  crashes of the thread's runtime, for a registry agent and a built-in one, while the MC
  starts the agent now and then to read its models. Whatever the order, and whatever it
  wrote to its error output first:

  - a turn it ends in fails, naming its exit code, and no other turn does;
  - the next turn starts the agent afresh and is answered, on one prompt, whether the
    thread's runtime had heard of the end by then or not (hal-c2#4039);
  - the failure ends as the output did, within 4,096 characters, and shows no part of
    the key in it, wherever the cut falls (hal-c2/hal-c2#3781).
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Test.GoneAtSend

  @moduletag timeout: :infinity
  @tid "ending-thread"
  @registry "acpRegistry_ending"
  @fake Path.expand("../../test/support/fake_acme_agent.py", __DIR__)
  # A turn's end is recorded once git has captured its checkpoint, which a busy disk can
  # hold up for longer than any call of the MC's own (`HalC2.Vcs.worktree_timeout/0`).
  @wait_ms 120_000

  for {instance, agent} <- [{@registry, "a registry agent"}, {"grok", "a built-in agent"}] do
    property "#{agent} that ends by itself fails its turn alone, and shows no part of a key",
      numtests: HalC2.Prop.numtests(12),
      max_size: 10 do
      forall cmds <- commands(__MODULE__) do
        trap_exit do
          HalC2.Prop.explain(
            fn ->
              start_case(unquote(instance))

              try do
                {history, state, result} = run_commands(__MODULE__, cmds)

                (result == :ok)
                |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
                |> aggregate(command_names(cmds))
              after
                end_case(unquote(instance))
              end
            end,
            fn -> %{cmds: cmds} end
          )
        end
      end
    end
  end

  # --- model: the turns sent, and whether an agent runs

  def initial_state, do: %{turns: 0, running: false}

  def command(state) do
    frequency([
      {2, {:call, __MODULE__, :turn, [state.turns]}},
      {4, {:call, __MODULE__, :end_in_turn, [state.turns, said()]}},
      {2, {:call, __MODULE__, :end_idle, [said()]}},
      {3, {:call, __MODULE__, :end_at_send, [state.turns, oneof([:taking, :writing])]}},
      {1, {:call, __MODULE__, :crash_runtime, []}},
      {2, {:call, __MODULE__, :read_models, []}}
    ])
  end

  # What the agent writes as it ends: `before` words, a key of `key` letters, and `rest`
  # letters after it, around where the cut falls in the key.
  defp said do
    oneof([
      {integer(0, 3), integer(8, 60), integer(0, 40)},
      {integer(0, 900), integer(8, 600), integer(3_600, 4_100)}
    ])
  end

  def precondition(state, {:call, _, :turn, [n]}), do: n == state.turns
  def precondition(state, {:call, _, :end_in_turn, [n, _]}), do: n == state.turns
  def precondition(state, {:call, _, :end_idle, _}), do: state.running

  def precondition(state, {:call, _, :end_at_send, [n, _]}),
    do: state.running and n == state.turns

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, command, _}) when command in [:turn, :end_at_send],
    do: %{state | turns: state.turns + 1, running: true}

  def next_state(state, _result, {:call, _, :end_in_turn, _}),
    do: %{state | turns: state.turns + 1, running: false}

  def next_state(state, _result, {:call, _, :read_models, _}), do: state
  def next_state(state, _result, _call), do: %{state | running: false}

  def postcondition(_state, {:call, _, command, _}, result)
      when command in [:turn, :end_at_send],
      do: result == {"completed", "model: acme/fast", 1}

  def postcondition(_state, {:call, _, :end_in_turn, [_, said]}, {status, failure}) do
    status == "failed" and failure =~ "exited with code 3" and not (failure =~ ~r/[QXZ]/) and
      String.ends_with?(failure, ending(said)) and String.length(failure) <= 4_096
  end

  def postcondition(_state, _call, result), do: result == :ok

  # The last of the output, a hundred characters at most: the failure's end.
  defp ending({_before, _key, rest}),
    do: "w" |> String.duplicate(min(rest, 90)) |> Kernel.<>(" failed")

  defp text({before, key, rest}) do
    String.duplicate("word ", before) <>
      "sk-ant-api03-" <>
      String.slice(String.duplicate("QXZ", 200), 0, key) <>
      " " <> String.duplicate("w", rest) <> " failed"
  end

  # --- commands

  def turn(n) do
    prompted = prompts()
    send_message(n, "which model")
    run = await(&ended_run(&1, n))

    {run["status"],
     stream()
     |> StreamState.list("message")
     |> Enum.filter(&(&1["role"] == "assistant" and &1["runId"] == run["id"]))
     |> Enum.map_join(&(&1["text"] || "")), prompts() - prompted}
  end

  # The idle agent ends as the runtime takes up the turn, or as the turn's prompt is
  # written to it.
  def end_at_send(n, at) do
    {runtime, conn} = agent()
    finish = GoneAtSend.finish(os_pid(conn))

    case at do
      :taking -> GoneAtSend.before_call(runtime, conn, finish)
      :writing -> GoneAtSend.at_write(conn, "session/prompt", finish)
    end

    turn(n)
  end

  # The agent has the prompt once it asks for the approval this turn waits on.
  def end_in_turn(n, said) do
    send_message(n, "approve")

    await(fn state ->
      Enum.find(StreamState.list(state, "runtime-request"), &(&1["status"] == "pending"))
    end)

    end_agent(said)
    run = await(&ended_run(&1, n))

    failure =
      stream()
      |> StreamState.list("provider-session")
      |> Enum.find_value(& &1["lastError"])

    {run["status"], failure}
  end

  def end_idle(said) do
    {runtime, conn} = agent()
    ref = Process.monitor(conn)
    end_agent(said)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    after
      @wait_ms -> raise "the agent did not end"
    end

    # The runtime has seen it once it answers after.
    _ = :sys.get_state(runtime)
    :ok
  end

  def crash_runtime do
    with [{pid, _}] <- Registry.lookup(HalC2.Acp.Registry, @tid) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        @wait_ms -> raise "the runtime did not end"
      end
    end

    :ok
  end

  # The MC starts the agent once more, apart from the thread, to read its models, as it
  # does by itself when it lists an agent whose models it does not know
  # (`HalC2.Acp.entry/1`). The built-in agent is off here, so it is not started.
  def read_models, do: HalC2.Acp.reload(Process.get(:instance))

  defp end_agent(said) do
    home = Process.get(:fake_dir)
    File.write!(Path.join(home, "acme.stderr"), text(said))

    {_runtime, conn} = agent()
    {_, 0} = System.cmd("kill", ["-USR1", "#{os_pid(conn)}"])
  end

  # The thread's runtime and its connection to the agent it runs. The agent's log names
  # every process of it, also those the MC started only to read its models.
  defp agent do
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    %{conn: conn} = :sys.get_state(runtime)
    {runtime, conn}
  end

  defp os_pid(conn), do: HalC2.Subprocess.os_pid(:sys.get_state(conn).sub)

  # How many prompts the agent has been sent, by all its processes.
  defp prompts, do: Enum.count(agent_log(), &(&1["method"] == "session/prompt"))

  defp agent_log do
    case File.read(Path.join(Process.get(:fake_dir), "acme.log")) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      {:error, :enoent} -> []
    end
  end

  defp send_message(n, text) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{n}",
        "text" => text,
        "modelSelection" => %{"instanceId" => Process.get(:instance), "model" => "acme/fast"}
      })
  end

  defp ended_run(state, n) do
    state
    |> StreamState.list("run")
    |> Enum.find(&(&1["userMessageId"] == "m#{n}" and &1["status"] in ~w(completed failed)))
  end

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

  defp start_case(instance) do
    home = HalC2.Prop.scratch_home("acp-ending")
    Process.put(:fake_dir, home)
    Process.put(:instance, instance)
    work = Path.join(home, "work")
    File.mkdir_p!(work)

    {_, 0} =
      System.cmd("git", ~w(init -q -b main), cd: work, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])

    File.write!(Path.join(home, "control.json"), JSON.encode!(%{"acme" => %{}}))

    Application.put_env(:hal_c2, :acp_commands, %{
      instance => ["python3", "-u", @fake, "--control", home, "--name", "acme"]
    })

    HalC2.Prop.start_services([
      HalC2.Settings,
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      {Registry, keys: :unique, name: HalC2.Acp.Registry},
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one}
    ])

    if instance == @registry, do: put_registry_agent()
    HalC2.Acp.drop(instance)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Endings",
        "modelSelection" => %{"instanceId" => instance, "model" => "acme/fast"},
        "runtimeMode" => "approval-required",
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

  defp end_case(instance) do
    HalC2.Prop.stop_services()
    HalC2.Acp.drop(instance)
    Application.delete_env(:hal_c2, :acp_commands)
    :persistent_term.erase({HalC2.Acp.Catalog, :index})
  end
end
