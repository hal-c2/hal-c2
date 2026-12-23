defmodule HalC2.Steps.Platform.AgentMemory do
  @moduledoc """
  Steps for the agents' memory, CPU and cgroup scenarios in
  `features/mc/platform/host-integration.feature`, and the service's in
  `features/settings/background-service.feature`: each agent and terminal runs in a scope
  of its own in an agents slice held below the machine (`HalC2.Subprocess.Scopes`). The user
  manager is `HalC2.Test.FakeSystemd`, whose `oom_kill/1` plays the kernel's out-of-memory
  kill of a scope; nothing here makes real units or real memory pressure.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Subprocess
  alias HalC2.Subprocess.{Orphans, Scopes}
  alias HalC2.Test.{FakeSystemd, Mc, Storage, SystemdUnit}
  alias HalC2.Test.Mc.{Terminal, World}

  @oom "Killed: out of memory."

  # The "MC runs on Linux under a systemd user manager" step itself lives in
  # `HalC2.Steps.Platform.AgentContainment`.
  step "the MC runs on Linux under a systemd user manager with cgroup v2", context do
    World.put_app_env(:cgroup_v2, true)
    install_fake_systemd(context)
  end

  # --- an agent's out-of-memory kill ------------------------------------------------------

  step "two threads each run an agent", context do
    context
    |> World.create_project("Demo")
    |> World.fake_providers()
    |> start_agents("claudeAgent", ["Greedy", "Calm"])
  end

  step "one agent uses more memory than the machine can give", context do
    :ok = FakeSystemd.oom_kill(context.agents["Greedy"].scope)
    context
  end

  step "that agent is killed and its turn fails with {string}", %{args: [message]} = context do
    World.await_runs(context, "Greedy", ["failed"])
    assert failure(World.latest_run(context, "Greedy")) == message
    context
  end

  step "the MC and the other agent keep running", context do
    %{runtime: runtime, scope: scope} = context.agents["Calm"]
    assert Process.alive?(runtime)
    assert {:ok, scopes} = Scopes.list()
    assert scope in scopes
    assert World.latest_run(context, "Calm")["status"] == "running"
    # The MC took the other kill as a failed turn, and still answers.
    assert {:ok, _} = World.dispatch_message(context, "Calm", "and then?").reply
    context
  end

  # --- an agent's own cgroups ----------------------------------------------------------

  step "an agent or a terminal of a thread starts a tool that makes its own cgroups, such as rootless kind",
       context do
    context =
      context
      |> World.create_project("Demo")
      |> World.fake_providers()
      |> start_agents("claudeAgent", ["Kind"])

    {_, context} = Terminal.open!(context, %{"threadId" => World.thread_id(context, "Kind")})
    context
  end

  step "the tool may create them under that agent's scope", context do
    for unit <- [context.agents["Kind"].scope, "halc2-term-"] do
      %{"properties" => properties} = wrap_of(unit)
      assert "Delegate=yes" in properties, "#{unit}: #{inspect(properties)}"
    end

    context
  end

  # Delegating hands the scope's cgroup subtree to the agent; its limits come from the
  # slice above it, which the agent cannot change.
  step "the scope keeps its memory limit", context do
    %{"slice" => slice, "properties" => properties} = wrap_of(context.agents["Kind"].scope)
    assert slice == Scopes.slice()
    refute Enum.any?(properties, &String.starts_with?(&1, "Memory"))
    assert memory_max(slice_properties(slice)) > 0
    context
  end

  # --- the MC's share of the machine ---------------------------------------------------

  # Nothing here burns CPU or forks: the share is what the agents' slice is given.
  step "its agents use all the CPU they can and start processes as fast as they can", context do
    {:ok, sub} = Subprocess.start(["sh", "-c", "read -r _"])
    assert is_binary(Subprocess.scope(sub))
    ExUnit.Callbacks.on_exit(fn -> FakeSystemd.stop_scope(Subprocess.scope(sub), :kill) end)
    context
  end

  # The MC's own unit keeps the default CPUWeight of 100.
  step "the MC gets ten times the agents' share of CPU", context do
    assert "CPUWeight=10" in slice_properties(Scopes.slice())
    context
  end

  step "the agents may use at most a quarter of the machine's processes, so the MC can still start git and providers",
       context do
    assert "TasksMax=25%" in slice_properties(Scopes.slice())
    {"git version " <> _, 0} = System.cmd("git", ["--version"])
    context
  end

  step "the background service asks the kernel to reclaim the agents' memory before the MC's",
       context do
    # The slice's high mark throttles and reclaims the agents first; the MC's unit
    # protects some of its own memory.
    assert memory_high(slice_properties(Scopes.slice())) > 0

    Mc.release(context.mc, service: false)
    World.put_app_env(:service_user_home, Mc.tmp_dir(context.mc, "user-home"))
    World.put_app_env(:service_platform, {:unix, :linux})
    for name <- ~w(HAL_C2_MC_HOME HAL_C2_HOME), do: World.put_os_env(name, nil)
    Storage.service_manager(context)

    assert {:ok, %{"unitPath" => unit}} = HalC2.Service.install()
    assert [low] = Regex.run(~r/^MemoryLow=(\d+)M$/m, File.read!(unit), capture: :all_but_first)
    assert String.to_integer(low) > 0
    context
  end

  # --- the background service (features/settings/background-service.feature) -------------

  step "the background service is running a provider's agent process", context do
    context = Storage.service(context, "install")

    context
    |> install_fake_systemd()
    |> World.create_project("Demo")
    |> World.fake_providers()
    |> start_agents("claudeAgent", ["Work"])
  end

  step "the system kills that agent process for using too much memory", context do
    :ok = FakeSystemd.oom_kill(context.agents["Work"].scope)
    World.await_runs(context, "Work", ["failed"])
    assert failure(World.latest_run(context, "Work")) == @oom
    context
  end

  # An agent without a scope of its own runs in the service's, which systemd would stop
  # for the kill by default. The MC answers and starts the thread's next agent.
  step "the service and the MC keep running", context do
    unit = File.read!(Storage.unit_path(context, :systemd, "hal-c2.service"))
    assert SystemdUnit.values(unit, "OOMPolicy") == ["continue"]
    context = World.dispatch_message(context, "Work", "wait")
    assert {:ok, _} = context.reply
    World.await_running(context, "Work")
    context
  end

  # --- one session's out-of-memory kill ------------------------------------------------

  step "a thread's agent was killed for using too much memory", context do
    context =
      context
      |> install_fake_systemd()
      |> World.create_project("Demo")
      |> World.fake_providers()
      |> start_agents("claudeAgent", ["Work"])

    :ok = FakeSystemd.oom_kill(context.agents["Work"].scope)
    World.await_runs(context, "Work", ["failed"])
    assert failure(World.latest_run(context, "Work")) == @oom
    context
  end

  # The new session's Claude exits with code 3 mid-turn (the fake's SIGUSR1).
  step "the thread starts a new agent session and that turn fails for another reason", context do
    before = wrapped()
    context = World.dispatch_message(context, "Work", "wait")
    assert {:ok, _} = context.reply
    World.await_running(context, "Work")
    assert started_scope(context, "claudeAgent", before) != context.agents["Work"].scope

    trace = context.fakes.logs["claude"]

    %{"pid" => pid} =
      context
      |> World.provider_log("claude")
      |> Enum.filter(&(is_map_key(&1, "pid") and "stream-json" in (&1["argv"] || [])))
      |> List.last()

    File.write!(trace <> ".exit", "3")
    {_, 0} = System.cmd("kill", ["-USR1", to_string(pid)])
    World.await_runs(context, "Work", ["failed", "failed"])
    context
  end

  step "the failure does not say {string}", %{args: [message]} = context do
    said = failure(World.latest_run(context, "Work"))
    assert is_binary(said) and said != ""
    refute said =~ message
    context
  end

  # --- Codex ---------------------------------------------------------------------------

  # Each Codex thread runs an app-server of its own, in a scope of its own.
  step "two threads run turns on one Codex account", context do
    context
    |> World.create_project("Demo")
    |> World.fake_providers()
    |> start_agents("codex", ["Greedy", "Calm"])
  end

  step "a tool in one thread uses more memory than the machine can give and is killed",
       context do
    :ok = FakeSystemd.oom_kill(context.agents["Greedy"].scope)
    World.await_runs(context, "Greedy", ["failed"])
    assert failure(World.latest_run(context, "Greedy")) == @oom
    context
  end

  step "the other thread's Codex turn keeps running", context do
    %{runtime: runtime, scope: scope} = context.agents["Calm"]
    assert Process.alive?(runtime)
    assert {:ok, scopes} = Scopes.list()
    assert scope in scopes
    assert World.latest_run(context, "Calm")["status"] == "running"
    context
  end

  # --- helpers -------------------------------------------------------------------------

  defp install_fake_systemd(context) do
    FakeSystemd.install!(probe: :ok)
    # Re-probe through Orphans, so it and Scopes agree on the fake user manager.
    ExUnit.Callbacks.stop_supervised(Orphans)
    ExUnit.Callbacks.start_supervised!(Orphans)
    ExUnit.Callbacks.on_exit(&FakeSystemd.uninstall!/0)
    context
  end

  # Launches each thread on `instance` with a turn that stays running, and keeps its
  # runtime and the scope its agent runs in.
  defp start_agents(context, instance, titles) do
    Enum.reduce(titles, context, fn title, context ->
      before = wrapped()
      context = World.launch_on(context, title, instance, "wait")
      World.await_running(context, title)
      scope = started_scope(context, instance, before)
      agent = %{runtime: runtime(context, instance, title), scope: scope}
      put_in(context, [Access.key(:agents, %{}), title], agent)
    end)
  end

  defp runtime(context, instance, title) do
    registry = if instance == "codex", do: HalC2.Codex.Registry, else: HalC2.Claude.Registry
    assert [{pid, _}] = Registry.lookup(registry, World.thread_id(context, title))
    pid
  end

  # The agent scopes the MC has started.
  defp wrapped do
    for %{"event" => "wrap", "unit" => "halc2-agent-" <> _ = unit} <- FakeSystemd.events(),
        do: unit
  end

  # The one agent scope started since `before`, once the provider in it is up: a run may
  # be running before its program is, and a kill before then would find nothing to kill.
  defp started_scope(context, instance, before) do
    assert [scope] = wrapped() -- before
    log = if instance == "codex", do: "codex", else: "claude"
    World.await_provider_log(context, log, &(&1["pid"] in FakeSystemd.tagged_pids(scope)))
    scope
  end

  # The first scope started whose name begins with `unit`.
  defp wrap_of(unit) do
    wrap =
      Enum.find(
        FakeSystemd.events(),
        &(&1["event"] == "wrap" and String.starts_with?(&1["unit"], unit))
      )

    assert wrap, "no #{unit} scope was started"
    wrap
  end

  defp slice_properties(slice) do
    assert %{"properties" => properties} =
             Enum.find(
               FakeSystemd.events(),
               &(&1["event"] == "slice_properties" and &1["slice"] == slice)
             )

    properties
  end

  defp memory_high(properties), do: memory(properties, "MemoryHigh=")
  defp memory_max(properties), do: memory(properties, "MemoryMax=")

  defp memory(properties, key) do
    Enum.find_value(properties, 0, fn property ->
      if String.starts_with?(property, key),
        do: property |> String.replace_prefix(key, "") |> String.to_integer()
    end)
  end

  defp failure(%{"failure" => %{"message" => message}}), do: message
  defp failure(%{"failure" => message}) when is_binary(message), do: message
  defp failure(run), do: flunk("the run has no failure: #{inspect(run)}")
end
