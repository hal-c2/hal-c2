defmodule HalC2.ReleaseInstancesTest do
  # A new ChatGPT login on Codex, or a changed secret of one instance, stops the sessions
  # that instance runs (`Orchestration.release_instances/2`). A thread can have another
  # provider's session up beside it, whose background work goes on: that one was stopped
  # too, and its agent lost its HAL-C2 tools.
  use ExUnit.Case, async: false

  alias HalC2.{Mcp, Orchestration, Settings}
  alias HalC2.Orchestration.{Entities, IdleSessions}

  @moduletag :tmp_dir
  @thread "thread-1"
  @reason "Its secrets changed."

  # A thread's provider process as far as a release goes.
  defmodule Session do
    use GenServer

    @impl true
    def init({registry, thread_id}) do
      {:ok, _} = Registry.register(registry, thread_id, nil)
      {:ok, {registry, thread_id}}
    end

    # As the runtimes do, it leaves the registry before it answers.
    @impl true
    def handle_call(:release, _from, {registry, thread_id} = state) do
      :ok = Registry.unregister(registry, thread_id)
      {:stop, :normal, :ok, state}
    end
  end

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(Settings)
    start_supervised!(IdleSessions)
    start_supervised!(Mcp)

    for registry <- [HalC2.Codex.Registry, HalC2.Claude.Registry],
        do:
          start_supervised!(
            Supervisor.child_spec({Registry, keys: :unique, name: registry}, id: registry)
          )

    {:ok, _} =
      Settings.put(
        %{"providerInstances" => %{"codex-work" => %{"driver" => "codex", "enabled" => true}}},
        elem(Settings.get(), 1)
      )

    claude = session("claudeAgent", HalC2.Claude.Registry)
    codex = session("codex", HalC2.Codex.Registry)
    run(1, "claudeAgent", "completed")
    %{claude: claude, codex: codex}
  end

  test "an idle thread's session on another provider goes on", %{claude: claude, codex: codex} do
    run(2, "codex", "completed")

    assert Orchestration.release_instances(["codex"], @reason) == [@thread]

    refute Process.alive?(codex)
    assert %{"status" => "stopped", "stopReason" => @reason} = record("codex")
    assert Mcp.current(@thread, "codex") == nil
    assert_goes_on(claude, "claudeAgent")
  end

  test "a session mid-turn stops alone once its turn ends", %{claude: claude, codex: codex} do
    run(2, "codex", "running")

    assert Orchestration.release_instances(["codex"], @reason) == []
    assert_goes_on(codex, "codex")
    assert_goes_on(claude, "claudeAgent")

    run(2, "codex", "completed")
    Orchestration.release_marked(@thread)

    refute Process.alive?(codex)
    assert %{"status" => "stopped", "stopReason" => @reason} = record("codex")
    assert Mcp.current(@thread, "codex") == nil
    assert_goes_on(claude, "claudeAgent")
    assert IdleSessions.marked(@thread) == nil
  end

  test "sessions of two providers marked in one turn both stop once it ends",
       %{claude: claude, codex: codex} do
    run(2, "codex", "running")

    assert Orchestration.release_instances(["claudeAgent"], @reason) == []
    assert Orchestration.release_instances(["codex"]) == []

    run(2, "codex", "completed")
    Orchestration.release_marked(@thread)

    refute Process.alive?(codex)
    refute Process.alive?(claude)
    assert record("codex")["status"] == "stopped"
    assert record("claudeAgent")["status"] == "stopped"
    assert Mcp.current(@thread, "claudeAgent") == nil
  end

  test "a session that has gone over to another instance of its provider stops for that one only",
       %{claude: claude, codex: codex} do
    run(2, "codex", "completed")
    ready("codex-work")
    run(3, "codex-work", "completed")

    assert Orchestration.release_instances(["codex"], @reason) == []
    assert_goes_on(codex, "codex-work")

    assert Orchestration.release_instances(["codex-work"], @reason) == [@thread]
    refute Process.alive?(codex)
    assert_goes_on(claude, "claudeAgent")
  end

  test "a session whose last run did not get to start stops for either instance it may be on",
       %{codex: codex} do
    run(2, "codex", "completed")
    ready("codex-work")

    commit("run", "run-3", %{
      "ordinal" => 3,
      "status" => "failed",
      "providerInstanceId" => "codex-work"
    })

    assert Orchestration.release_instances(["codex"], @reason) == [@thread]
    refute Process.alive?(codex)
  end

  defp assert_goes_on(pid, instance) do
    assert Process.alive?(pid)
    assert record(instance)["status"] == "ready"
    assert %{} = Mcp.current(@thread, instance)
  end

  # A live session of the thread on `instance`, its agent holding HAL-C2's tools.
  defp session(instance, registry) do
    {:ok, pid} = GenServer.start(Session, {registry, @thread})
    ready(instance)
    pid
  end

  defp ready(instance) do
    commit("provider-session", Entities.provider_session_id(instance, @thread), %{
      "providerInstanceId" => instance,
      "status" => "ready"
    })

    Mcp.server(@thread, instance)
  end

  defp run(ordinal, instance, status) do
    commit("run", "run-#{ordinal}", %{
      "ordinal" => ordinal,
      "status" => status,
      "providerInstanceId" => instance,
      "startedAt" => Entities.now()
    })
  end

  defp record(instance),
    do:
      HalC2.Streams.get(
        @thread,
        "provider-session",
        Entities.provider_session_id(instance, @thread)
      )

  defp commit(kind, id, fields) do
    {:ok, _} =
      HalC2.Streams.commit(@thread, :thread, [{kind, id, %{"s" => Map.put(fields, "id", id)}}])
  end
end
