defmodule HalC2.CliProxyApiPortPropTest do
  @moduledoc """
  The port the CLIProxyAPI plugin (`plugins/cliproxyapi/mc/cliproxyapi.ex`) runs its
  proxy on, as a state machine over the real package under `HalC2.Plugins`, with
  `test/support/fake_cli_proxy_api.sh` for the binary and `HalC2.Test.FakeCliProxyApi`
  for another CLIProxyAPI's management API, as `features/plugins/cliproxyapi.feature`
  runs them.

  The plugin starts without a port in its settings, on a port it picks or on the
  fake's, which refuses its key. Then another program takes the port the proxy runs on
  (the port is bound here, and the fake run on it fails as it starts), the user
  retries, sets a port of their own or clears it, and turns the plugin off and on.

  After every step:

  - without a port set, the proxy runs on the port the plugin keeps in its data folder,
    the same one across restarts until another program takes it;
  - a taken port the plugin picked is traded for a free one at most once until the
    settings change, the user retries or the plugin starts again; a second one taken
    leaves the proxy failed;
  - a port the user set that is taken leaves the proxy `failed` and `taken`, with no
    restart waiting, and is never traded;
  - the refusal of the key by the proxy on the fake's port is shown while the proxy runs
    there, and a trade clears it.

  Every wait is on the plugin's `status` topic, never a sleep.
  """
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Test.FakeCliProxyApi, as: Fake

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @id "cliproxyapi"
  @package Path.expand("../../../../plugins/cliproxyapi", __DIR__)
  @binary Path.expand("../../test/support/fake_cli_proxy_api.sh", __DIR__)
  @proxy HalC2Plugins.CliProxyApi.Proxy
  @wait_ms 15_000

  property "the proxy's port is the plugin's to keep and trade once, the user's to keep",
    numtests: HalC2.Prop.numtests(15) do
    trap_exit do
      forall cmds <- commands(__MODULE__) do
        HalC2.Prop.explain(
          fn ->
            {history, state, result} =
              try do
                begin_case()
                run_commands(__MODULE__, cmds)
              after
                end_case()
              end

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # -- The model -----------------------------------------------------------------
  #
  # `user`: a port is set; `on_fake`: the plugin's port is the fake's; `auto_held` and
  # `user_held`: another program holds the plugin's port, the user's; `repicked`: the
  # plugin traded its port since the settings last changed, the user retried or it
  # started.

  def initial_state,
    do: %{
      started: false,
      user: false,
      on_fake: false,
      auto_held: false,
      user_held: false,
      repicked: false
    }

  def command(%{started: false}), do: {:call, __MODULE__, :start, [boolean()]}

  def command(s) do
    frequency(
      [
        {4, {:call, __MODULE__, :take, []}},
        {2, {:call, __MODULE__, :retry, []}},
        {2, {:call, __MODULE__, :set_port, []}},
        {2, {:call, __MODULE__, :restart, []}}
      ] ++ if(s.user, do: [{2, {:call, __MODULE__, :clear_port, []}}], else: [])
    )
  end

  def precondition(s, {:call, _, :start, _}), do: not s.started
  def precondition(%{started: false}, _call), do: false
  def precondition(s, {:call, _, :take, []}), do: not held?(s)
  def precondition(s, {:call, _, :clear_port, []}), do: s.user
  def precondition(_s, _call), do: true

  def next_state(s, _result, {:call, _, :start, [on_fake]}),
    do: %{s | started: true, on_fake: on_fake}

  def next_state(s, _result, {:call, _, :take, []}) do
    cond do
      s.user -> %{s | user_held: true}
      s.repicked -> %{s | auto_held: true}
      true -> traded(s)
    end
  end

  def next_state(s, _result, {:call, _, :retry, []}), do: started(s)

  def next_state(s, _result, {:call, _, :set_port, []}),
    do: %{s | user: true, user_held: false, repicked: false}

  def next_state(s, _result, {:call, _, :clear_port, []}), do: started(%{s | user: false})
  def next_state(s, _result, {:call, _, :restart, []}), do: started(s)

  # The proxy started again with nothing traded yet: on a held port the plugin picked,
  # it trades it.
  defp started(s) do
    s = %{s | repicked: false}
    if not s.user and s.auto_held, do: traded(s), else: s
  end

  defp traded(s), do: %{s | auto_held: false, repicked: true, on_fake: false}

  defp held?(s), do: if(s.user, do: s.user_held, else: s.auto_held)

  def postcondition(_s, {:call, _, :start, [on_fake]}, seen) do
    seen.settled and seen.port == seen.picked and seen.picked == seen.config and
      on_fake == (seen.picked == seen.fake) and running?(seen, on_fake)
  end

  def postcondition(s, {:call, _, name, _} = call, seen) do
    next = next_state(s, nil, call)

    port =
      cond do
        name == :set_port -> seen.port == seen.chosen
        next.user -> seen.port == seen.before.port
        true -> seen.port == seen.picked
      end

    seen.settled and port and seen.picked != nil and
      traded?(s, next, name) == (seen.picked != seen.before.picked) and
      if(held?(next),
        do: failed?(seen),
        else: running?(seen, not next.user and next.on_fake)
      )
  end

  # Whether the step traded the port the plugin keeps.
  defp traded?(s, next, :take), do: not s.user and next.repicked and not s.repicked
  defp traded?(_s, _next, :set_port), do: false
  defp traded?(s, next, _name), do: not next.user and s.auto_held

  defp running?(seen, blocked) do
    is_integer(seen.status["pid"]) and seen.alive and seen.port == seen.config and
      seen.status["state"] == if(blocked, do: "blocked", else: "starting")
  end

  # Down until the user acts: no restart waits, no proxy runs.
  defp failed?(seen) do
    seen.status["state"] == "failed" and seen.status["pid"] == nil and
      match?(%{"state" => "failed", "pid" => nil, "taken" => true}, seen.proxy) and
      seen.timer == nil
  end

  # -- Commands ------------------------------------------------------------------

  def start(on_fake) do
    fake = Process.get(:fake)
    if on_fake, do: File.write!(Path.join(dir(), "port"), "#{fake.port}\n")
    {:ok, _} = plugins("saveSettings", %{"id" => @id, "settings" => settings()})
    turn_on()
    observe(settle())
  end

  # Another program binds the port the proxy runs on, and the proxy restarts, as after
  # a crash: the fake run there fails as it starts.
  def take do
    before = observe(status())
    hold(before.port)
    flush()
    System.cmd("kill", ["-USR1", to_string(before.status["pid"])])
    observe(settle()) |> Map.put(:before, before)
  end

  def retry do
    before = observe(status())
    flush()
    {:ok, _} = call("retry")
    observe(settle()) |> Map.put(:before, before)
  end

  def set_port do
    before = observe(status())
    chosen = free_port(before.picked)
    flush()
    {:ok, _} = plugins("saveSettings", %{"id" => @id, "settings" => %{"port" => chosen}})
    seen = observe(settle(&(port(&1) == chosen)))
    Map.merge(seen, %{before: before, chosen: chosen})
  end

  def clear_port do
    before = observe(status())
    flush()
    {:ok, _} = plugins("saveSettings", %{"id" => @id, "settings" => %{"port" => nil}})
    observe(settle(&(port(&1) != before.port))) |> Map.put(:before, before)
  end

  def restart do
    before = observe(status())
    {:ok, _} = plugins("disable", %{"id" => @id})
    flush()
    turn_on()
    observe(settle()) |> Map.put(:before, before)
  end

  # -- One case ------------------------------------------------------------------

  defp begin_case do
    HalC2.Prop.scratch_home("cliproxyapi-port")
    sup = HalC2.Prop.start_services([HalC2.Settings, HalC2.Plugins])

    fake =
      Fake.start(fn spec ->
        {:ok, pid} = Supervisor.start_child(sup, Supervisor.child_spec(spec, id: :fake))
        pid
      end)

    Fake.update(fake, &%{&1 | refuse: "invalid management key"})
    Process.put(:fake, fake)
    Process.put(:held, %{})

    # No PATH lookup and no download: the fake binary is in the settings. The drain
    # timer is an hour, so only the plugin's own reactions run.
    HalC2.Prop.put_env(:cliproxyapi,
      releases: fake.base <> "/releases",
      path: "",
      drain_ms: 3_600_000,
      backoff_ms: {10, 10}
    )

    plugins_dir = Path.join(HalC2.Paths.data_dir(), "plugins")
    File.mkdir_p!(plugins_dir)
    File.cp_r!(@package, Path.join(plugins_dir, @id))
    {:ok, _} = plugins("rescan", %{})
    File.mkdir_p!(dir())
  end

  defp end_case do
    HalC2.Prop.stop_services()

    for {_port, socket} <- Process.delete(:held) || %{}, socket != nil, do: :socket.close(socket)

    flush()
  end

  defp settings, do: %{"mode" => "run", "binaryPath" => @binary}

  defp turn_on do
    {:ok, _} =
      plugins("enable", %{"id" => @id, "acceptPermissions" => ["providers:configure"]})

    {:ok, _} = HalC2.Plugins.subscribe_topic(self(), @id, "status")
  end

  # Bound, not listening: no free port is picked on it, and a call to it is refused at
  # once. The fake's port is its server's already.
  defp hold(port) do
    socket =
      if port != Process.get(:fake).port do
        {:ok, socket} = :socket.open(:inet, :stream, :tcp)
        :ok = :socket.bind(socket, %{family: :inet, addr: {127, 0, 0, 1}, port: port})
        socket
      end

    Process.put(:held, Map.put(Process.get(:held), port, socket))

    File.write!(Path.join(dir(), "fake-taken-#{port}"), "")
  end

  # A port no one uses for the user to set, not the one the plugin keeps.
  defp free_port(kept) do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    if port == kept or Map.has_key?(Process.get(:held), port), do: free_port(kept), else: port
  end

  # The status the page shows once the proxy settled: failed, or running on a port no
  # program holds (a run on a held one is about to fail). `extra` tells it from what the
  # plugin showed before the step. `nil` when it never settles.
  defp settle(extra \\ fn _ -> true end) do
    status = status()
    if settled?(status, extra), do: status, else: await(extra)
  end

  defp await(extra) do
    receive do
      {:hal_c2_plugin_topic, _, @id, "status", value} ->
        if settled?(value, extra), do: status(), else: await(extra)
    after
      @wait_ms -> nil
    end
  end

  defp settled?(status, extra) do
    (status["state"] == "failed" or
       (is_integer(status["pid"]) and status["state"] != "restarting" and
          not Map.has_key?(Process.get(:held), port(status)))) and extra.(status)
  end

  # What the plugin shows and keeps, and what its proxy is.
  defp observe(nil), do: %{settled: false, picked: picked()}

  defp observe(status) do
    pid = status["pid"]

    %{
      settled: true,
      status: status,
      port: port(status),
      picked: picked(),
      config: config_port(),
      fake: Process.get(:fake).port,
      proxy: GenServer.call(@proxy, :status),
      timer: :sys.get_state(@proxy).timer,
      alive: is_integer(pid) and alive?(pid)
    }
  end

  defp status do
    {:ok, %{"status" => status}} = call("status")
    status
  end

  defp port(status), do: URI.parse(status["address"]).port

  defp picked do
    case File.read(Path.join(dir(), "port")) do
      {:ok, text} -> String.to_integer(String.trim(text))
      _ -> nil
    end
  end

  defp config_port do
    case File.read(Path.join(dir(), "config.yaml")) do
      {:ok, text} -> JSON.decode!(text)["server"]["port"]
      _ -> nil
    end
  end

  defp dir, do: HalC2.Plugins.Host.data_dir(@id)

  defp plugins(method, input), do: HalC2.Plugins.handle(method, input)

  defp call(method),
    do: plugins("call", %{"id" => @id, "method" => method, "input" => %{}})

  defp alive?(pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", to_string(pid)], stderr_to_stdout: true))

  defp flush do
    receive do
      {:hal_c2_plugin_topic, _, _, _, _} -> flush()
    after
      0 -> :ok
    end
  end
end
