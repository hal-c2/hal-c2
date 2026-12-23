defmodule HalC2.DeviceClaimsPropTest do
  @moduledoc """
  Who holds which device, against a model of the devices each thread lists open and the
  thread whose agent drives each. Threads open devices, have their agent drive them (which
  takes the device for the thread, unless another thread's agent has it), close them, power
  them off, are archived, unarchived and deleted, while a device's release may fail; the MC
  is stopped and started, or crashes, which leaves agent-device running without it.

  After every command each thread lists what the model says, and agent-device holds for
  each device the thread the model says: no device is left held by a thread that no longer
  lists it, and none is taken from a thread that did not give it up. A device never powers
  off unless a command asks.

  agent-device and the hub are the fakes in `test/support`, behind tools installed in the
  scratch home, with two connected phones.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Devices, Orchestration}
  alias HalC2.Orchestration.Effects

  @moduletag timeout: :infinity

  @support Path.expand("../../test/support", __DIR__)
  @threads ~w(t1 t2 t3)
  @devices ~w(phone-1 phone-2)

  setup_all do
    HalC2.Prop.trap_real_clis()
    :ok
  end

  property "a device is held only by a thread that lists it, until that thread lets go",
    numtests: HalC2.Prop.numtests(25),
    max_size: 20 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            env = setup()
            {history, state, result} = run_commands(__MODULE__, cmds)
            teardown(env)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp setup do
    home = HalC2.Prop.scratch_home("device-claims")
    tools = Path.join(HalC2.Paths.cache_dir(), "tools")

    for {name, version, entry, fake} <- [
          {"expo-device-hub", "0.10.1", "dist/server/cli.mjs", "fake_device_hub.mjs"},
          {"agent-device", "0.21.12", "bin/agent-device.mjs", "fake_agent_device.mjs"}
        ] do
      root = Path.join([tools, name, version])
      file = Path.join([root, "node_modules", name, entry])
      File.mkdir_p!(Path.dirname(file))
      File.cp!(Path.join(@support, fake), file)
      File.write!(Path.join(root, ".install-complete"), version <> "\n")
    end

    sdk = Path.join(home, "sdk")

    for tool <- ~w(platform-tools/adb emulator/emulator cmdline-tools/latest/bin/avdmanager) do
      file = Path.join(sdk, tool)
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, "#!/bin/sh\nexit 0\n")
      File.chmod!(file, 0o755)
    end

    phones =
      for id <- @devices,
          do: %{
            "id" => id,
            "name" => id,
            "platform" => "android",
            "booted" => true,
            "physical" => true
          }

    env =
      for {name, value} <- [
            {"ANDROID_HOME", sdk},
            {"ANDROID_SDK_ROOT", nil},
            {"FAKE_HUB_SIMULATORS", nil},
            {"FAKE_HUB_EMULATORS", JSON.encode!(phones)},
            {"FAKE_AGENT_DEVICE_OUTLIVES_STOP", nil}
          ] do
        previous = System.get_env(name)
        put_env(name, value)
        {name, previous}
      end

    Application.put_env(:hal_c2, :os_type, {:unix, :linux})
    Application.put_env(:hal_c2, :effect_retry_ms, 1)

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Settings,
      HalC2.Orchestration.TurnWatch,
      {Registry, keys: :unique, name: HalC2.Codex.Registry},
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Claude.Registry},
        id: :claude_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Acp.Registry},
        id: :acp_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Pi.Registry}, id: :pi_registry),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Terminal.Registry},
        id: :terminal_registry
      ),
      {DynamicSupervisor, name: HalC2.Terminal.Supervisor, strategy: :one_for_one},
      HalC2.Terminal.Hub,
      HalC2.WorkspaceLease,
      Effects,
      Devices
    ])

    {:ok, _} = Devices.configure(%{"enabled" => true, "agentAccessEnabled" => true})

    for thread <- @threads do
      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "thread.create",
          "threadId" => thread,
          "projectId" => "project-1",
          "title" => thread
        })
    end

    env
  end

  defp teardown(env) do
    HalC2.Prop.stop_services()
    for {name, value} <- env, do: put_env(name, value)
    Application.delete_env(:hal_c2, :os_type)
    Application.delete_env(:hal_c2, :effect_retry_ms)
  end

  defp put_env(name, nil), do: System.delete_env(name)
  defp put_env(name, value), do: System.put_env(name, value)

  # --- model ------------------------------------------------------------------

  # open: the {thread, device} pairs listed. held: device => the thread whose agent drives
  # it. stuck: the devices agent-device fails to release. off: the devices powered off.
  # threads: thread => :live | :archived | :deleted.
  def initial_state,
    do: %{
      open: [],
      held: %{},
      stuck: [],
      off: [],
      threads: Map.new(@threads, &{&1, :live})
    }

  def command(_state) do
    thread = oneof(@threads)
    device = oneof(@devices)

    frequency([
      {8, {:call, __MODULE__, :drive, [thread, device]}},
      {3, {:call, __MODULE__, :open, [thread, device]}},
      {5, {:call, __MODULE__, :close, [thread, device]}},
      {2, {:call, __MODULE__, :close_all, [thread]}},
      {3, {:call, __MODULE__, :archive, [thread]}},
      {2, {:call, __MODULE__, :unarchive, [thread]}},
      {2, {:call, __MODULE__, :delete, [thread]}},
      {1, {:call, __MODULE__, :power_off, [thread, device]}},
      {3, {:call, __MODULE__, :stick, [device]}},
      {2, {:call, __MODULE__, :unstick, []}},
      {1, {:call, __MODULE__, :restart, []}},
      {2, {:call, __MODULE__, :crash, []}}
    ])
  end

  def precondition(state, {:call, _, fun, [thread, device]}) when fun in [:drive, :open],
    do: state.threads[thread] == :live and device not in state.off

  def precondition(state, {:call, _, :power_off, [thread, device]}),
    do: {thread, device} in state.open

  def precondition(state, {:call, _, :archive, [thread]}), do: state.threads[thread] == :live

  def precondition(state, {:call, _, :unarchive, [thread]}),
    do: state.threads[thread] == :archived

  def precondition(state, {:call, _, :delete, [thread]}), do: state.threads[thread] != :deleted
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :open, [thread, device]}),
    do: opened(state, thread, device)

  def next_state(state, _result, {:call, _, :drive, [thread, device]}) do
    state = opened(state, thread, device)
    %{state | held: Map.put_new(state.held, device, thread)}
  end

  def next_state(state, _result, {:call, _, :close, [thread, device]}),
    do: let_go(state, [{thread, device}])

  def next_state(state, _result, {:call, _, :close_all, [thread]}),
    do: let_go(state, of(state, thread))

  def next_state(state, _result, {:call, _, :archive, [thread]}),
    do: state |> let_go(of(state, thread)) |> put_in([:threads, thread], :archived)

  def next_state(state, _result, {:call, _, :unarchive, [thread]}),
    do: put_in(state.threads[thread], :live)

  def next_state(state, _result, {:call, _, :delete, [thread]}),
    do: state |> let_go(of(state, thread)) |> put_in([:threads, thread], :deleted)

  # The thread closes the device first, so it does whoever else keeps it from going off.
  def next_state(state, _result, {:call, _, :power_off, [thread, device]}) do
    closed = let_go(state, [{thread, device}])

    if stuck?(state, device),
      do: closed,
      else: %{
        closed
        | open: Enum.reject(closed.open, fn {_, open} -> open == device end),
          held: Map.delete(closed.held, device),
          off: [device | closed.off]
      }
  end

  def next_state(state, _result, {:call, _, :stick, [device]}),
    do: %{state | stuck: Enum.uniq([device | state.stuck])}

  def next_state(state, _result, {:call, _, :unstick, []}), do: %{state | stuck: []}

  # A new hub lists its phones booted again.
  def next_state(state, _result, {:call, _, restart, []}) when restart in [:restart, :crash],
    do: %{state | open: [], held: %{}, stuck: [], off: []}

  defp opened(state, thread, device),
    do: %{state | open: Enum.uniq([{thread, device} | state.open])}

  defp of(state, thread), do: for({^thread, _} = open <- state.open, do: open)

  # The pairs let go of leave the list with their hold, unless agent-device fails to
  # release a device its own thread drives.
  defp let_go(state, pairs) do
    Enum.reduce(pairs, state, fn {thread, device} = pair, state ->
      holds = state.held[device] == thread

      cond do
        pair not in state.open -> state
        holds and device in state.stuck -> state
        holds -> %{state | open: state.open -- [pair], held: Map.delete(state.held, device)}
        true -> %{state | open: state.open -- [pair]}
      end
    end)
  end

  defp stuck?(state, device), do: device in state.stuck and Map.has_key?(state.held, device)

  def postcondition(state, {:call, _, _, _} = call, {reply, seen}) do
    after_it = next_state(state, reply, call)

    seen == %{
      open: Enum.sort(after_it.open),
      held: after_it.held,
      booted: Enum.sort(@devices -- after_it.off)
    } and replied?(state, call, reply)
  end

  # The agent's command is refused only while another thread holds the device.
  defp replied?(state, {:call, _, :drive, [thread, device]}, reply),
    do: reply == if(state.held[device] in [nil, thread], do: :ok, else: :in_use)

  defp replied?(state, {:call, _, :close, [thread, device]}, reply),
    do: closed?(reply, state.held[device] == thread and device in state.stuck)

  defp replied?(state, {:call, _, :close_all, [thread]}, reply),
    do: closed?(reply, Enum.any?(state.stuck, &(state.held[&1] == thread)))

  defp replied?(state, {:call, _, :power_off, [_thread, device]}, reply),
    do: closed?(reply, stuck?(state, device))

  defp replied?(_state, _call, reply), do: reply == :ok

  defp closed?(reply, failed), do: match?({:error, _}, reply) == failed

  # --- commands ---------------------------------------------------------------

  def open(thread, device) do
    {:ok, _} =
      Devices.open(%{"threadId" => thread, "deviceId" => device, "platform" => "android"})

    {:ok, seen()}
  end

  def drive(thread, device) do
    {:ok, _} = open(thread, device)
    {:ok, args, _command} = Devices.agent_target(thread, "local", device)
    ["--config", config, "--session", session] = args

    params = %{"command" => "snapshot", "session" => session, "device" => device}
    config = config |> File.read!() |> JSON.decode!()

    reply =
      case ask(config["daemonBaseUrl"] <> "/rpc", %{"params" => params}) do
        %{"result" => _} -> :ok
        %{"error" => %{"message" => "Device " <> _}} -> :in_use
      end

    {reply, seen()}
  end

  def close(thread, device), do: closing(%{"threadId" => thread, "deviceId" => device})
  def close_all(thread), do: closing(%{"threadId" => thread})

  def power_off(thread, device),
    do: closing(%{"threadId" => thread, "deviceId" => device, "shutdown" => true})

  defp closing(input) do
    reply = with {:ok, nil} <- Devices.close(input), do: :ok
    {reply, seen()}
  end

  def archive(thread), do: change(thread, "archive")
  def unarchive(thread), do: change(thread, "unarchive")
  def delete(thread), do: change(thread, "delete")

  defp change(thread, change) do
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.#{change}", "threadId" => thread})
    :ok = Effects.drain(thread, 30_000)
    {:ok, seen()}
  end

  def stick(device) do
    stuck = Enum.uniq([device | Process.get(:stuck, [])])
    # With no daemon yet, starting one: there is nothing to fail otherwise.
    {:ok, _, _} = Devices.agent_target("nobody", "local", device)
    stuck(stuck)
  end

  def unstick, do: if(daemon(), do: stuck([]), else: {:ok, seen()})

  defp stuck(devices) do
    Process.put(:stuck, devices)
    ask(daemon() <> "/fake/config", %{"failRelease" => devices})
    {:ok, seen()}
  end

  def restart do
    HalC2.Prop.restart_service(Devices)
    Process.delete(:stuck)
    {:ok, seen()}
  end

  # What a crash leaves: agent-device still running, and holding what it held.
  def crash do
    System.put_env("FAKE_AGENT_DEVICE_OUTLIVES_STOP", "1")
    HalC2.Prop.restart_service(Devices)
    System.delete_env("FAKE_AGENT_DEVICE_OUTLIVES_STOP")
    Process.delete(:stuck)
    # The next agent to ask for a device gets an agent-device that holds none.
    {:ok, _} = Devices.list(%{})
    {:ok, _, _} = Devices.agent_target("nobody", "local", "phone-1")
    {:ok, seen()}
  end

  # What clients list, what agent-device holds and which phones are on.
  defp seen do
    {:ok, %{"sessions" => sessions, "devices" => devices}} = Devices.list(%{})

    %{
      open: Enum.sort(for s <- sessions, do: {s["threadId"], s["deviceId"]}),
      held: held(),
      booted: Enum.sort(for %{"booted" => true, "id" => id} <- devices, do: id)
    }
  end

  defp held do
    names =
      for thread <- @threads, device <- @devices, base = daemon(), base != nil, into: %{} do
        {:ok, ["--config", _, "--session", name], _} =
          Devices.agent_target(thread, "local", device)

        {name, thread}
      end

    if base = daemon(),
      do: Map.new(ask(base <> "/fake/sessions"), fn {name, device} -> {device, names[name]} end),
      else: %{}
  end

  defp daemon do
    file = Path.join([HalC2.Paths.data_dir(), "device", "agent-device", "daemon.json"])

    with {:ok, text} <- File.read(file),
         do: "http://127.0.0.1:#{JSON.decode!(text)["httpPort"]}",
         else: (_ -> nil)
  end

  defp ask(url, body \\ nil) do
    headers = [{~c"authorization", ~c"Bearer fake-token"}]

    {method, request} =
      if body,
        do: {:post, {to_charlist(url), headers, ~c"application/json", JSON.encode!(body)}},
        else: {:get, {to_charlist(url), headers}}

    {:ok, {_, _, answer}} =
      :httpc.request(method, request, [timeout: 5_000], body_format: :binary)

    JSON.decode!(answer)
  end
end
