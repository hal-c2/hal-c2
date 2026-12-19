defmodule HalC2.MaintenanceFlowSyncPropTest do
  @moduledoc """
  The Maintenance plugin's schedule (`plugins/maintenance/mc/maintenance.ex`), which
  its settings and the `schedule` node of its shipped `maintenance` flow both set,
  against a model of what the user last asked for. Commands save the settings' schedule,
  edit the node on the canvas, send the plugin change notices of the flow (a stray one,
  or its stream stopping, which ends the plugin's watch), and crash the plugin, whose
  supervisor starts it again.

  Any command may carry a second canvas edit that lands while the plugin is busy with
  it: held at the plugin's k-th access of the flow's stream (between its reads and its
  writes, during its start-up sync too), or after the command when the plugin made
  fewer. After every step the node and the schedule the plugin shows are the user's
  latest wish:

  - a canvas edit made after anything else wins, whatever the plugin was doing;
  - a settings save that changes the schedule writes it to the node, except `manual`,
    which leaves the node as it is; a save that keeps the schedule is no wish about it;
  - a save racing a canvas edit may lose or win, but the plugin then shows the node
    it left, and keeps showing it across restarts and notices;
  - a restart or a notice changes nothing;
  - a canvas edit that leaves the node's config as it is asks for nothing, but one
    the canvas undoes before the plugin reads the node is still the user's (#3020).

  It finds three races. The start-up sync read the node untouched and wrote the
  settings over a canvas edit landing between its read and its write (#2938, a
  `restart` with a canvas edit at its sync's k-th access). A settings save read the
  node back after writing it, and with `manual` saved the start-up sync read it a
  second time; either took a canvas edit landing in between for the plugin's own (a
  `save` or a `restart` with a canvas edit at that read).
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Flows, Plugins, StreamState, Streams}
  alias HalC2.Flows.Rpc

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @id "maintenance"
  @server HalC2Plugins.Maintenance
  @package Path.expand("../../../../plugins/maintenance", __DIR__)
  @flow "plugin:maintenance:maintenance"
  @stream Flows.stream_id(@flow)

  @schedules [
    :manual,
    {:daily, "06:00"},
    {:daily, "07:30"},
    {:weekly, "monday", "06:00"},
    {:weekly, "wednesday", "07:30"}
  ]
  # Node configs as `{timeOfDay, weekdays}`; two weekdays are a cadence the settings
  # cannot spell.
  @canvas [{"07:30", []}, {"06:00", [3]}, {"06:00", [1]}, {"08:15", [1, 5]}]
  @weekdays %{"monday" => 1, "wednesday" => 3}
  # How long a step may take before the case fails as stuck.
  @wait 30_000

  property "the Maintenance schedule is the user's latest wish, canvas or settings",
    numtests: HalC2.Prop.numtests(15),
    max_size: 15 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds, node: node_config(), plugin: view()} end
        )
      end
    end
  end

  # The real plugin, installed and turned on with its default settings (weekly on
  # Monday at 06:00, the shipped node's schedule), its start-up sync done.
  defp start do
    HalC2.Prop.put_env(:settings_check_ms, nil)
    HalC2.Prop.put_env(:bundled_plugins, [])
    HalC2.Prop.put_env(:bundled_packages, [])
    home = HalC2.Prop.scratch_home("maintenance-flow-sync")

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      Streams,
      HalC2.Settings,
      HalC2.ScheduledTasks,
      Plugins,
      Flows.Supervisor
    ])

    {_, boot, _, _} =
      List.keyfind(Supervisor.which_children(Flows.Supervisor), {Flows.Boot, :start}, 0)

    :sys.get_state(boot)

    File.mkdir_p!(Path.join(HalC2.Paths.data_dir(), "plugins"))
    File.cp_r!(@package, Path.join([HalC2.Paths.data_dir(), "plugins", @id]))
    {:ok, _} = Plugins.handle("rescan", %{})
    {:ok, %{"plugins" => plugins}} = Plugins.handle("list", %{})
    permissions = Enum.find(plugins, &(&1["id"] == @id))["permissions"] |> Enum.map(& &1["id"])
    {:ok, _} = Plugins.handle("enable", %{"id" => @id, "acceptPermissions" => permissions})
    :sys.get_state(Plugins)
    synced(5)
  end

  # The plugin starts while the host is still making its flow, and retries its sync on
  # a timer; the host is done now, so its next try succeeds. This is that try, made now.
  defp synced(0), do: raise("the Maintenance plugin never synced its flow")

  defp synced(tries) do
    pid = Process.whereis(@server)

    if not :sys.get_state(pid).flow_synced do
      send(pid, :sync_flow)
      synced(tries - 1)
    end

    drain()
  end

  # --- model ------------------------------------------------------------------------

  # settings: the schedule saved in the settings. wish: what the user last asked for,
  # `{:settings, schedule}`, `{:canvas, config}`, or `{:race, schedule, config, winner}`
  # for a save and a canvas edit at once, `winner` being the command's result. node: the
  # node's config, `{:config, config}` or such a race. restarts: the plugin's crashes,
  # kept under the host's limit.
  def initial_state do
    shipped = {:weekly, "monday", "06:00"}

    %{
      settings: shipped,
      wish: {:settings, shipped},
      node: {:config, {"06:00", [1]}},
      restarts: 0
    }
  end

  def command(s) do
    at = frequency([{2, nil}, {3, {integer(0, 4), elements(@canvas)}}])

    frequency(
      [
        {3, {:call, __MODULE__, :save, [elements(@schedules), at]}},
        {3, {:call, __MODULE__, :canvas, [elements(@canvas), at]}},
        {2, {:call, __MODULE__, :notice, [elements([:changed, :stream_stop]), at]}}
      ] ++
        if(s.restarts < 2, do: [{2, {:call, __MODULE__, :restart, [at]}}], else: []) ++
        undone(s)
    )
  end

  # A canvas edit undone before the plugin first reads the node (#3020), which the
  # generic `at` rarely makes.
  defp undone(s) do
    case node_now(s.node) do
      nil -> []
      config -> [{1, {:call, __MODULE__, :canvas, [elements(@canvas), {0, config}]}}]
    end
  end

  def precondition(s, {:call, _, :restart, [_at]}), do: s.restarts < 2

  # Saving `manual` writes nothing to the node, so which of it and a canvas edit at
  # once came last cannot be told from the node.
  def precondition(s, {:call, _, :save, [:manual, {_, _}]}), do: s.settings == :manual

  def precondition(_s, _call), do: true

  def next_state(s, result, {:call, _, :save, [schedule, at]}) do
    changed? = schedule != s.settings
    s = %{s | settings: schedule}

    s =
      cond do
        not changed? -> s
        schedule == :manual -> %{s | wish: {:settings, schedule}}
        true -> %{s | wish: {:settings, schedule}, node: {:config, node_of(schedule)}}
      end

    case at do
      {_k, config} when changed? and schedule != :manual ->
        %{
          s
          | wish: {:race, schedule, config, result},
            node: {:race, node_of(schedule), config, result}
        }

      at ->
        edited(s, at)
    end
  end

  def next_state(s, _result, {:call, _, :canvas, [config, at]}),
    do: s |> edited({0, config}) |> edited(at)

  def next_state(s, _result, {:call, _, :notice, [_kind, at]}), do: edited(s, at)

  def next_state(s, _result, {:call, _, :restart, [at]}),
    do: edited(%{s | restarts: s.restarts + 1}, at)

  defp edited(s, nil), do: s
  # An edit that leaves the node's config as it is asks for nothing new.
  defp edited(s, {_k, config}) do
    if node_now(s.node) == config,
      do: s,
      else: %{s | wish: {:canvas, config}, node: {:config, config}}
  end

  # The node's config, once a race's winner is known (while commands are generated
  # it is not).
  defp node_now({:config, config}), do: config
  defp node_now({:race, settings, _canvas, :settings}), do: settings
  defp node_now({:race, _settings, canvas, :canvas}), do: canvas
  defp node_now(_node), do: nil

  def postcondition(s, call, result) do
    s = next_state(s, result, call)
    node_config() == node_now(s.node) and view() == expected_view(s.wish)
  end

  defp expected_view({:settings, schedule}), do: schedule
  defp expected_view({:canvas, config}), do: schedule_of(config)
  defp expected_view({:race, schedule, _config, :settings}), do: schedule
  defp expected_view({:race, _schedule, config, :canvas}), do: schedule_of(config)

  defp node_of({:daily, time}), do: {time, []}
  defp node_of({:weekly, day, time}), do: {time, [@weekdays[day]]}

  defp schedule_of({time, []}), do: {:daily, time}

  defp schedule_of({time, [day]}),
    do: {:weekly, Enum.find_value(@weekdays, fn {name, n} -> if n == day, do: name end), time}

  defp schedule_of({time, days}), do: {:custom, time, days}

  # --- what the user sees -------------------------------------------------------------

  # The schedule node's config, as the canvas shows it.
  defp node_config do
    %{"config" => config} =
      StreamState.get(Streams.state(@stream), "flowNode")["schedule"]

    {config["timeOfDay"], config["weekdays"]}
  end

  # The schedule the plugin's page shows.
  defp view do
    case GenServer.call(@server, :snapshot)["schedule"] do
      %{"schedule" => "manual"} -> :manual
      %{"schedule" => "daily", "time" => time} -> {:daily, time}
      %{"schedule" => "weekly", "weekday" => day, "time" => time} -> {:weekly, day, time}
      %{"schedule" => "custom", "node" => n} -> {:custom, n["timeOfDay"], n["weekdays"]}
    end
  end

  # --- commands ---------------------------------------------------------------------

  # Saves the settings' schedule from the plugin's settings page. Answers which of it
  # and a canvas edit at once the node kept.
  def save(schedule, at) do
    fields =
      case schedule do
        :manual -> %{"schedule" => "manual"}
        {:daily, time} -> %{"schedule" => "daily", "weekday" => "monday", "time" => time}
        {:weekly, day, time} -> %{"schedule" => "weekly", "weekday" => day, "time" => time}
      end

    concurrently(at, fn ->
      {:ok, _} = Plugins.handle("saveSettings", %{"id" => @id, "settings" => fields})
    end)

    case at do
      {_k, config} -> if node_config() == config, do: :canvas, else: :settings
      nil -> :ok
    end
  end

  def canvas(config, at), do: concurrently(at, fn -> edit(config) end)

  # A change notice of the flow with nothing changed, or the flow's stream stopping,
  # as an idle one does, which ends the plugin's watch.
  def notice(:changed, at),
    do: concurrently(at, fn -> send(@server, {:hal_c2_stream, @stream, {:changed, 0}}) end)

  def notice(:stream_stop, at), do: concurrently(at, fn -> Streams.stop(@stream) end)

  # The plugin's process ends and its supervisor starts it again, as after a crash.
  def restart(at) do
    concurrently(at, fn ->
      pid = Process.whereis(@server)
      {:dictionary, dictionary} = Process.info(pid, :dictionary)
      [sup | _] = dictionary[:"$ancestors"]
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        @wait -> exit(:plugin_not_down)
      end

      :sys.get_state(sup)
    end)
  end

  defp edit({time, days}) do
    {:ok, _} =
      Rpc.handle("node.update", %{
        "flowId" => @flow,
        "nodeId" => "schedule",
        "config" => %{"timeOfDay" => time, "weekdays" => days}
      })
  end

  # Runs `fun`, then waits for the plugin to handle all it was sent. With `{k, config}`
  # the canvas sets `config` while the plugin waits on its k-th access of the flow's
  # stream from here on (`hold/3`), or once `fun` is done if it made fewer.
  defp concurrently(nil, fun) do
    fun.()
    drain()
    :ok
  end

  defp concurrently({k, config}, fun) do
    me = self()
    tag = make_ref()
    {:ok, gate} = Agent.start(fn -> %{k: k, n: 0, held: nil, open: true, test: me} end)
    HalC2.Prop.put_env(:streams_hook, {__MODULE__, :hold, [gate]})
    {runner, ref} = spawn_monitor(fn -> send(me, {tag, fun.()}) end)

    first =
      receive do
        {:held, _pid} -> :held
        {^tag, _result} -> :done
        {:DOWN, ^ref, :process, ^runner, reason} -> exit({:command_failed, reason})
      after
        @wait -> exit(:command_stuck)
      end

    # No hold after this: a plugin held now is held at the k-th access.
    held = Agent.get_and_update(gate, &{&1.held, %{&1 | open: false}})
    HalC2.Prop.put_env(:streams_hook, nil)
    edit(config)
    if held, do: send(held, :go)

    if first == :held do
      receive do
        {^tag, _result} -> :ok
        {:DOWN, ^ref, :process, ^runner, reason} -> exit({:command_failed, reason})
      after
        @wait -> exit(:command_stuck)
      end
    end

    receive do
      {:DOWN, ^ref, :process, ^runner, _} -> :ok
    after
      @wait -> exit(:command_stuck)
    end

    # A plugin held after `fun` was done says so on its way to wait for the go.
    if held && first == :done do
      receive do
        {:held, ^held} -> :ok
      after
        @wait -> exit(:hold_unannounced)
      end
    end

    Agent.stop(gate)
    drain()
    :ok
  end

  # A `:streams_hook`: counts the plugin's accesses of its flow's stream and holds the
  # k-th until the test's `:go`.
  def hold(gate, :ensured, @stream) do
    plugin = self()

    if plugin == Process.whereis(@server) do
      decision =
        Agent.get_and_update(gate, fn
          %{open: true, n: k, k: k} = g -> {{:hold, g.test}, %{g | n: k + 1, held: plugin}}
          g -> {:pass, %{g | n: g.n + 1}}
        end)

      case decision do
        {:hold, test} ->
          send(test, {:held, plugin})

          receive do
            :go -> :ok
          after
            @wait -> exit(:never_released)
          end

        :pass ->
          :ok
      end
    end

    :ok
  catch
    # The gate closed and stopped before this plugin got to ask it.
    :exit, _ -> :ok
  end

  def hold(_gate, _stage, _stream_id), do: :ok

  # Until the plugin has handled every message it holds: what it sent itself, and the
  # change notices of its own writes and the canvas's.
  defp drain do
    pid = Process.whereis(@server)

    try do
      :sys.get_state(pid)
    catch
      :exit, reason ->
        stuck =
          for p <- [pid, Process.whereis(Plugins)],
              do: Process.info(p, [:current_stacktrace, :message_queue_len, :messages])

        exit({:stuck, reason, stuck})
    end

    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, 0} -> :ok
      _ -> drain()
    end
  end
end
