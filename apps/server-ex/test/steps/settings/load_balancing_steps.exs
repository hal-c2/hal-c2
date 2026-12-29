defmodule HalC2.Steps.Settings.LoadBalancing do
  @moduledoc """
  Steps for `features/settings/load-balancing.feature`: what an MC reports of its
  machine (`server.getHostResources`) and where it starts a new thread
  (`hal-c2.placeThread`).

  The machines and their checkouts are the ones
  `HalC2.Steps.Threads.MovingBetweenMachines` builds. A machine's load is stood in
  for (`:host_resources`), since the peers all run on this one.

  Also the MC's part of `features/composer/model-and-mode.feature`'s "Auto balance checks
  load again at first send": the place asked at the first message, and the threads the
  client then launches there.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Steps.Threads.MovingBetweenMachines
  alias HalC2.Test.Machines
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  # The agent the new thread runs on.
  @instance "claudeAgent"
  @fake_claude Path.expand("../../support/fake_claude.py", __DIR__)
  @memory 16_000_000_000
  @gib 1024 * 1024 * 1024
  # A first message sent to two models at once, each a thread of its own from one base.
  @models [
    %{"instanceId" => "claudeAgent", "model" => "claude-opus-4-6"},
    %{"instanceId" => "claudeAgent", "model" => "claude-sonnet-4-6"}
  ]
  @base "main"

  step "a client asks the MC for its host resources", context do
    {reply, context} = World.call(context, "server.getHostResources")
    Map.put(context, :reply, reply)
  end

  step "the MC answers with its CPU count, CPU use and free memory", context do
    assert {:ok, host} = context.reply
    assert host["cpuCount"] >= 1
    assert is_float(host["cpuUtilization"]) and host["cpuUtilization"] >= 0.0
    assert host["cpuUtilization"] <= 1.0
    assert host["availableMemoryBytes"] > 0
    assert host["availableMemoryBytes"] <= host["totalMemoryBytes"]
    context
  end

  # --- in a container ---------------------------------------------------------------------

  # The container's process is in a cgroup of its own below the one that holds the limits,
  # as systemd or a supervisor in the container puts it. The machine is a tenth busy; the
  # container uses all it may, which its CPU time says between the two readings.
  step "an MC runs inside a Linux container with cgroup v2 CPU and memory limits smaller than the host's",
       context do
    root = Mc.tmp_dir(context.mc, "container")
    container = "sys/fs/cgroup/docker/c1"

    files = %{
      "proc/meminfo" => "MemTotal: 64000000 kB\nMemAvailable: 48000000 kB\n",
      "proc/self/cgroup" => "0::/docker/c1/init\n",
      "sys/fs/cgroup/cgroup.controllers" => "cpu memory\n",
      "#{container}/cpu.max" => "100000 100000\n",
      "#{container}/cpu.stat" => "usage_usec 5000000\nuser_usec 1\n",
      "#{container}/memory.max" => "#{4 * @gib}\n",
      "#{container}/memory.current" => "#{3 * @gib}\n",
      "#{container}/memory.stat" => "anon #{@gib}\ninactive_file #{2 * @gib}\n",
      "#{container}/init/cpu.max" => "max 100000\n",
      "#{container}/init/memory.max" => "max\n",
      "#{container}/init/memory.current" => "#{@gib}\n"
    }

    for {file, text} <- files do
      path = Path.join(root, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end

    readings = :counters.new(1, [])

    World.put_app_env(:cpu_counters, fn ->
      n = :counters.get(readings, 1)
      :counters.add(readings, 1, 1)

      # An hour of CPU time since the reading before: more than the container's one CPU.
      File.write!(
        Path.join([root, container, "cpu.stat"]),
        "usage_usec #{5_000_000 + (n + 1) * 3_600_000_000}\n"
      )

      {:ok, {n * 90, n * 100, 16}}
    end)

    World.put_app_env(:host_root, root)
    context
  end

  step "the MC reports its host resources for load balancing", context do
    {reply, context} = World.call(context, "server.getHostResources")
    Map.put(context, :reply, reply)
  end

  step "it reports the container's cgroup limits rather than the host machine's totals",
       context do
    assert {:ok, host} = context.reply
    assert host["cpuCount"] == 1
    assert host["cpuUtilization"] == 1.0
    assert host["totalMemoryBytes"] == 4 * @gib
    assert host["availableMemoryBytes"] == 3 * @gib

    # What the MC offers another machine that places a thread is the same.
    assert Map.delete(HalC2.Diagnostics.host_reading(), "sampledAt") ==
             Map.delete(host, "sampledAt")

    context
  end

  # --- placing a new thread ------------------------------------------------------------

  step "load balancing is on", context do
    World.update_settings(context, %{"loadBalancingEnabled" => true})
  end

  step "{string} is busy and {string} is idle", %{args: [busy, idle]} = context do
    load(context, busy, 0.9, 0.2)
    load(context, idle, 0.1, 0.9)
  end

  step "both machines are equally idle", context do
    for {machine, _} <- context.machines, do: load(context, machine, 0.1, 0.9)
    context
  end

  step "{string} is somewhat busier than {string}", %{args: [busier, other]} = context do
    load(context, busier, 0.5, 0.9)
    load(context, other, 0.2, 0.9)
  end

  step "{string} is at 95% CPU", %{args: [machine]} = context do
    load(context, machine, 0.95, 0.9)
  end

  step "{string} has 5% of memory free", %{args: [machine]} = context do
    load(context, machine, 0.1, 0.05)
  end

  step "{string} is set to manual only", %{args: [machine]} = context do
    weigh(context, %{machine => 0})
  end

  step "the user prefers {string} and sets {string} to less often",
       %{args: [preferred, less]} = context do
    weigh(context, %{preferred => 100, less => 25})
  end

  step "{string} does not answer in time", %{args: [machine]} = context do
    # The machine stays in the cluster and says nothing: its MC is paused.
    pid = to_string(Machines.on(context, machine, :os, :getpid, []))
    {_, 0} = System.cmd("kill", ["-STOP", pid])
    ExUnit.Callbacks.on_exit(fn -> System.cmd("kill", ["-CONT", pid]) end)
    context
  end

  step "{string} does not have the chosen provider signed in", %{args: [machine]} = context do
    Machines.on(context, machine, HalC2.ProviderUsageLimits, :remember_account, [
      @instance,
      %{"status" => "unauthenticated", "message" => "Run claude login."}
    ])

    Machines.on(context, machine, :sys, :get_state, [HalC2.ProviderUsageLimits])
    context
  end

  step "the user starts a new thread in {string} on {string}",
       %{args: [project, machine]} = context do
    # This machine has the agent as its peers do (`Machines` starts them with a stand-in),
    # whatever is installed where the scenarios run.
    World.put_app_env(:claude_command, ["python3", "-u", @fake_claude])

    picked = %{
      "environmentId" => environment(context, machine),
      "projectId" => context.checkouts[machine][project].id
    }

    {reply, context} =
      World.call(context, "hal-c2.placeThread", Map.put(picked, "instanceId", @instance))

    Map.merge(context, %{picked: picked, placed: reply})
  end

  step "the user starts a new thread in {string} on {string} with Codex and the chosen provider at once",
       %{args: [project, machine]} = context do
    World.put_app_env(:claude_command, ["python3", "-u", @fake_claude])

    picked = %{
      "environmentId" => environment(context, machine),
      "projectId" => context.checkouts[machine][project].id
    }

    {reply, context} =
      World.call(
        context,
        "hal-c2.placeThread",
        Map.put(picked, "instanceIds", ["codex", @instance])
      )

    Map.merge(context, %{picked: picked, placed: reply})
  end

  step "the thread starts on {string}", %{args: [machine]} = context do
    assert context.picked["environmentId"] == environment(context, machine)
    assert context.placed == {:ok, context.picked}
    context
  end

  step "the thread starts on {string} in its checkout of {string}",
       %{args: [machine, project]} = context do
    assert context.placed ==
             {:ok,
              %{
                "environmentId" => environment(context, machine),
                "projectId" => context.checkouts[machine][project].id
              }}

    context
  end

  # --- placing again at the first send -------------------------------------------------

  step "another eligible machine became less busy while the user wrote an automatic draft",
       context do
    # The cluster restarts this MC, so the feature's background's socket goes.
    context =
      context
      |> World.disconnect()
      |> Machines.cluster("laptop", ["server"])
      |> MovingBetweenMachines.same_repository("api")
      |> World.update_settings(%{"loadBalancingEnabled" => true})
      |> load("server", 0.9, 0.2)
      |> load("laptop", 0.1, 0.9)

    # When the draft was opened, "laptop" had the most room.
    context = place(context, "api", "laptop")
    laptop = environment(context, "laptop")
    assert {:ok, %{"environmentId" => ^laptop}} = context.placed

    context
    |> load("laptop", 0.9, 0.2)
    |> load("server", 0.1, 0.9)
  end

  step "the user sends the first message", context do
    place(context, "api", "laptop")
  end

  step "the choice uses fresh load readings and the chosen machine's context", context do
    assert context.placed ==
             {:ok,
              %{
                "environmentId" => environment(context, "server"),
                "projectId" => context.checkouts["server"]["api"].id
              }}

    context
  end

  # The client launches one thread per model where the MC said, each a worktree from the
  # base the user chose.
  step "the selected models and worktree base are preserved", context do
    {:ok, %{"environmentId" => environment, "projectId" => project}} = context.placed

    Enum.reduce(@models, context, fn selection, context ->
      id = "th-balanced-#{System.unique_integer([:positive])}"

      input = %{
        "commandId" => "cmd-#{id}",
        "threadId" => id,
        "projectId" => project,
        "title" => "Balanced",
        "modelSelection" => selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "workspaceStrategy" => %{"type" => "worktree", "baseRef" => @base},
        "initialMessage" => %{"messageId" => "msg-#{id}", "text" => "Hi", "attachments" => []}
      }

      {reply, client} =
        Mc.call(World.client(context), environment, "orchestration.launchThread", input)

      assert {:ok, %{"threadId" => ^id}} = reply

      assert [%{"modelSelection" => ^selection, "projectId" => ^project}] =
               Machines.on(context, "server", Machines, :entities, [id, "thread"])

      assert %{"baseRef" => @base} =
               Machines.on(context, "server", HalC2.WorktreeSetup, :subscribe, [id, self()])

      World.put_client(context, client)
    end)
  end

  # Asks where a new thread with `@models` starts, from `machine`'s checkout of `project`.
  defp place(context, project, machine) do
    World.put_app_env(:claude_command, ["python3", "-u", @fake_claude])

    picked = %{
      "environmentId" => environment(context, machine),
      "projectId" => context.checkouts[machine][project].id,
      "instanceIds" => Enum.map(@models, & &1["instanceId"])
    }

    {reply, context} = World.call(context, "hal-c2.placeThread", picked)
    Map.put(context, :placed, reply)
  end

  defp environment(context, machine) do
    case Machines.machine(context, machine) do
      :local -> context.mc.environment
      %{environment: environment} -> environment
    end
  end

  # What `machine` reports of itself: the share of its processors in use and of its
  # memory that is free.
  defp load(context, machine, cpu, free) do
    resources = %{
      "cpuCount" => 8,
      "cpuUtilization" => cpu,
      "totalMemoryBytes" => @memory,
      "availableMemoryBytes" => round(@memory * free)
    }

    case Machines.machine(context, machine) do
      :local ->
        World.put_app_env(:host_resources, resources)

      _peer ->
        Machines.on(context, machine, Application, :put_env, [:hal_c2, :host_resources, resources])
    end

    context
  end

  defp weigh(context, weights) do
    weights =
      Map.new(weights, fn {machine, weight} -> {environment(context, machine), weight} end)

    World.update_settings(context, %{"loadBalancingWeights" => weights})
  end
end
