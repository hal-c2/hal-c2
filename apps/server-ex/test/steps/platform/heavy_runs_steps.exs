defmodule HalC2.Steps.Platform.HeavyRuns do
  @moduledoc """
  Steps for the marks on threads whose agent keeps using a lot
  (`features/mc/platform/agent-containment.feature`, hal-c2/hal-c2#1482). The agent is a small
  program of the test's own; what it uses is said by `HalC2.Test.AgentUse`, never used.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.{RunUse, Subprocess}
  alias HalC2.Test.{AgentUse, FakeSystemd, Mc}
  alias HalC2.Test.Mc.World

  # The sampler's own cadence, on the stand-in's clock.
  @interval 15_000
  @calm %{cores: 1, memory: AgentUse.gib(), processes: 20}
  @heavy %{
    "more than half of the machine's CPU" => %{@calm | cores: 6},
    "more than a quarter of the machine's memory" => %{@calm | memory: 9 * AgentUse.gib()},
    "more than a quarter of the agents' processes" => %{@calm | processes: 300}
  }

  step ~r/^the agent of "(?<thread>[^"]+)" and everything it started use (?<use>more than .+)$/,
       %{args: [thread, use]} = context do
    context
    |> agent_of(thread)
    # The read the first sample's CPU counts from.
    |> sample(@calm)
    |> Map.put(:use, Map.fetch!(@heavy, use))
  end

  step "that lasts for two samples in a row", context do
    context = sample(context, context.use)
    assert mark(context) == nil
    sample(context, context.use)
  end

  step ~r/^"(?<thread>[^"]+)" is marked as using a lot of (?<resource>\w+), with how much$/,
       %{args: [thread, resource]} = context do
    {resource, mark} =
      case resource do
        "CPU" -> {"cpu", %{"used" => 6.0, "total" => AgentUse.cores()}}
        "memory" -> {"memory", %{"used" => 9 * AgentUse.gib(), "total" => AgentUse.memory()}}
        "processes" -> {"processes", %{"used" => 300, "total" => AgentUse.processes()}}
      end

    assert mark(context) == %{resource => mark}
    id = World.thread_id(context, thread)
    :ok = HalC2.Streams.flush_shell(id)
    assert World.await_row(id, & &1["heavyUse"])["heavyUse"] == %{resource => mark}
    context
  end

  step "its use stays below that for two samples in a row", context do
    marked = mark(context)
    context = sample(context, @calm)
    assert mark(context) == marked
    sample(context, @calm)
  end

  step "the mark on {string} is cleared", %{args: [thread]} = context do
    refute Map.has_key?(World.thread(context, thread), "heavyUse")
    id = World.thread_id(context, thread)
    :ok = HalC2.Streams.flush_shell(id)
    refute Map.has_key?(World.await_row(id, &(&1["heavyUse"] == nil)), "heavyUse")
    context
  end

  step "a client follows {string}", %{args: [thread]} = context do
    context = context |> agent_of(thread) |> sample(@calm) |> World.watch_shell()
    id = World.thread_id(context, thread)
    client = context |> World.client() |> Mc.sub(901, stream(id))
    {_, client} = Mc.await(client, &(&1["id"] == 901 and &1["t"] == "live"))
    World.put_client(context, client)
  end

  # Everything up to the line, and one sample over it between two that are not.
  step "the use of the agent of {string} changes without crossing a threshold", context do
    for use <- [
          %{cores: 2, memory: 3 * AgentUse.gib(), processes: 90},
          %{cores: 4, memory: 8 * AgentUse.gib(), processes: 250},
          %{cores: 7, memory: 20 * AgentUse.gib(), processes: 900},
          %{cores: 3, memory: 2 * AgentUse.gib(), processes: 60}
        ],
        reduce: context,
        do: (context -> sample(context, use))
  end

  # A change of the thread's title, made after, is the receipt that nothing came before it.
  step "the client receives no update about {string}'s resource use",
       %{args: [thread]} = context do
    id = World.thread_id(context, thread)
    World.patch_thread(context, thread, %{"title" => "Renamed"})
    title = &(&1["id"] == &2 and JSON.encode!(&1) =~ "Renamed")
    {frames, client} = until(World.client(context), [&title.(&1, 900), &title.(&1, 901)], [])
    assert Enum.filter(frames, &(JSON.encode!(&1) =~ "heavyUse")) == []
    assert [_, _] = Enum.filter(frames, &(JSON.encode!(&1) =~ id and &1["id"] in [900, 901]))
    World.put_client(context, client)
  end

  # --- helpers -------------------------------------------------------------------------

  defp stream(id), do: %{"type" => "stream", "mc" => Atom.to_string(node()), "stream" => id}

  defp until(client, [], frames), do: {Enum.reverse(frames), client}

  defp until(client, awaited, frames) do
    {frame, client} = Mc.await(client, fn _ -> true end)
    until(client, Enum.reject(awaited, & &1.(frame)), [frame | frames])
  end

  # The thread with an agent program running for it, in a scope where the MC gives it one.
  defp agent_of(context, thread) do
    context =
      context |> scopes() |> World.create_project("Demo") |> World.create_thread(thread, "Demo")

    Mc.ensure(
      Supervisor.child_spec({Registry, keys: :duplicate, name: Subprocess.Threads},
        id: Subprocess.Threads
      )
    )

    Mc.ensure(RunUse)
    ExUnit.Callbacks.on_exit(&AgentUse.clear/0)

    {:ok, sub} =
      Subprocess.start(["sh", "-c", "while read -r _; do :; done"],
        durable: World.thread_id(context, thread)
      )

    ExUnit.Callbacks.on_exit(fn ->
      try do
        Exile.Process.kill(sub.proc, :sigkill)
      catch
        _, _ -> :ok
      end
    end)

    Map.merge(context, %{agent: sub, agent_thread: thread, at: 0, agent_cpu: 0})
  end

  # One sample of the agent having used `use` since the one before.
  defp sample(context, use) do
    at = context.at + @interval
    cpu = context.agent_cpu + use.cores * @interval

    AgentUse.put(
      Mc.tmp_dir(context.mc, "agent-use"),
      at,
      [
        %{
          pid: Subprocess.os_pid(context.agent),
          scope: Subprocess.scope(context.agent),
          cpu: cpu,
          memory: use.memory,
          processes: use.processes
        }
      ],
      on: if(context[:host] == :darwin, do: :macos, else: :linux)
    )

    send(RunUse, :sample)
    # Answered after the sample is taken and written.
    _ = :sys.get_state(RunUse)
    %{context | at: at, agent_cpu: cpu}
  end

  defp mark(context), do: World.thread(context, context.agent_thread)["heavyUse"]

  # Under a systemd user manager, unless the scenario said where the MC runs.
  defp scopes(context) do
    cond do
      context[:host] == :darwin ->
        install(context, probe: {:error, "no systemd here"}, os_type: {:unix, :darwin})

      Application.get_env(:hal_c2, :scope_runner) == FakeSystemd ->
        context

      true ->
        install(context, probe: :ok)
    end
  end

  defp install(context, opts) do
    FakeSystemd.install!(opts)
    # Asked again, so it agrees with the new user manager.
    ExUnit.Callbacks.stop_supervised(HalC2.Subprocess.Orphans)
    ExUnit.Callbacks.start_supervised!(HalC2.Subprocess.Orphans)
    ExUnit.Callbacks.on_exit(&FakeSystemd.uninstall!/0)
    context
  end
end
