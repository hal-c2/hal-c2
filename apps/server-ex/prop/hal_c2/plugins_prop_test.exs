defmodule HalC2.PluginsPropTest do
  @moduledoc """
  `HalC2.Plugins`, the plugin host, against a model of what it holds: the packages on
  disk, the version of each it loaded (compiled, waiting to compile, or refused), what
  runs, the settings document's `plugins.<id>` (enabled, granted, settings) and the
  secret store, and the topics clients follow.

  Commands write packages (good ones, ones of two kinds, new versions, ones whose manifest is broken or
  whose code does not compile, updates that ask for more or fewer permissions), rescan,
  install one while a process is parked in the code now loaded (an update the host
  refuses must leave that version loaded), install one and hold its compile once its
  plugin module is made (`install_watched/3`: the two versions hold their state in
  different shapes, and until the update stops it the process of the version before
  answers from its own code and state, whether or not the update then loads; meanwhile
  another version is installed, the plugin is turned off or the host starts again, and
  what the last of these asks for is what runs), install one the cache cannot copy (a later
  scan must load it), install one from an uploaded zip (`plugins.install`: a zip of one
  package is the same install, and one with an entry outside its folder (in its central
  directory or only in an entry's local header), a link, two folders, no manifest or a
  size it does not inflate to is refused with the plugins directory and the host unchanged), enable with whatever a client sends as accepted permissions, disable, restart, save
  settings, or fill them (`fillMissing`: only the keys nothing is saved for; every
  accepted save moves the plugin's `settingsRevision` on; a package that never ran has no
  code to check them with, so it is not turned on with settings its code refuses, and no
  plugin runs on them) (version 2 of a package takes them live, so its process stays; version 1
  is restarted with them), call the running plugin (whose process must run with the
  settings saved last, after a crash too), read its files, follow, publish and drop topics,
  kill a client (what a plugin published is forgotten once it does not run, held or
  removed, and only a running plugin publishes), crash a plugin's process once or until its
  supervisor gives up, crash
  a worker announced the way a host from before an update in place heard of them,
  hand the running plugins a turn (`observe/1`: every package hears turns, and only
  those granted `turns:observe` may, with the settings saved last) and ask them to shape
  a run (`shape_run/1`: version 2 of a package answers from the settings it runs with,
  so a save it takes live must reach that too), ask from a process that does not trap
  exits while one of them raises, dies with a process it linked, or answers what is not
  JSON (it is left out, and the asker lives), ask while the supervisor shapes are asked
  under restarts (none is asked, and the asker lives), kill the process a plugin hears turns in
  (it starts again with the settings saved last), install and turn on a package that hears Slack, hand the running plugins Slack events (`slack_event/2`, in one series, as the Slack
  courier does) that each plugin holds until the test releases it, check that a
  package's code compiles without enabling it (`plugins.compile`: what runs and is
  loaded must be as it was, whatever the code does as it compiles), kill the host
  itself (what its last scan found must still read while it is down) or its whole
  supervisor, as the host over its restart limit does (who follows a topic still hears
  it), restart Settings
  and edit the document by hand (the host is still its watcher, so it hears the edit), break settings.json and mend it (a document the MC cannot read refuses every
  save: enabling, disabling and saving settings answer `ServerSettingsError` and change
  nothing, and a new version's dropped permissions stay granted), and write the settings
  document as a client does, with `plugins.<id>` changed or dropped (the host's part is
  kept: what is enabled, granted and set changes only through the host). After every step the listing, the document, the code that is loaded and
  running, what the packages' code did at compile time, the host's monitors, the hooks
  of the running plugins (`HalC2.Plugins.Feed`), and the
  events still waiting for a plugin must agree with the model: an event belongs to the
  run of the plugin it was handed to, and is dropped when that run stops.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Plugins
  alias __MODULE__.{Client, Packages}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @ids ["alpha", "beta", "Gamma"]
  @code_ids ["alpha", "beta"]
  @marker "••••••"
  @defaults %{"count" => 1, "mode" => "a", "tags" => []}
  @valid [:ok, :two_kinds, :ui, :compile_error, :throws, :two_modules, :second_broken]
  # The packages whose code compiles to a plugin module with a process.
  @working [:ok, :two_kinds]
  @hooks ["turns:observe", "runs:shape"]

  setup do
    saved =
      for key <- [:bundled_plugins, :bundled_packages, :settings_check_ms],
          do: {key, Application.fetch_env(:hal_c2, key)}

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)
  end

  property "the plugin host loads, runs, refuses and restores packages as the model says",
    numtests: HalC2.Prop.numtests(100),
    max_size: 60 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            problems = Process.get({__MODULE__, :problems})
            stop()

            (result == :ok)
            |> when_fail(
              IO.puts("""
              #{HalC2.Prop.report(cmds, history, state, result)}
              Mismatches:
              #{inspect(problems, pretty: true, limit: :infinity)}
              """)
            )
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # The file check of the settings document is driven by nobody: the host is the only writer.
  defp start do
    Process.delete({__MODULE__, :problems})
    Application.put_env(:hal_c2, :settings_check_ms, nil)
    Application.put_env(:hal_c2, :bundled_plugins, [])
    Application.put_env(:hal_c2, :bundled_packages, [])
    home = HalC2.Prop.scratch_home("plugins")
    File.write!(Path.join(home, "outside.txt"), "outside every package")
    File.mkdir_p!(plugins_dir())
    Process.put({__MODULE__, :marks}, {Path.join(home, "marks.log"), 0})
    HalC2.Prop.start_services([HalC2.Heir, HalC2.Settings, Plugins])
    sync()
    Process.put({__MODULE__, :clients}, %{0 => Client.start(), 1 => Client.start()})
    Process.register(self(), Packages.probe())
    Process.put({__MODULE__, :previous}, %{})
    Process.put({__MODULE__, :tasks}, [])
  end

  defp stop do
    for {_, pid} <- Process.delete({__MODULE__, :clients}) || %{}, do: Process.exit(pid, :kill)
    HalC2.Prop.stop_services()
    Application.delete_env(:hal_c2, Packages.failing())
    Process.unregister(Packages.probe())
    flush_heard()
  end

  defp flush_heard do
    receive do
      {:prop_heard, _id, _n, _pid} -> flush_heard()
      {:prop_observed, _id, _n, _mode} -> flush_heard()
    after
      0 -> :ok
    end
  end

  # --- model ------------------------------------------------------------------

  # disk: the package each directory holds, `{variant, version, permissions}`.
  # held: what the host holds for each id (`entry/2`). config: `plugins.<id>` of the
  # settings document, with the secret the store holds. accepted: every permission a
  # client accepted for an id. last: what each topic last carried; subs and inbox:
  # what each client follows and has been sent. runs: how many runs have started, each
  # held entry's `run` its own. queue: the Slack events handed to each id and not yet
  # heard to the end, `{run, n}` in order; next: the number of the next event. broken:
  # settings.json cannot be read; gone: it was removed since, so the document lives only
  # in Settings until the host's next save writes it; refused: the id this step turned on
  # and back off because its code, compiled to start it, refused its settings; unrevoked: the ids whose dropped
  # permissions a scan could not take back while it was (hal-c2/hal-c2#1225).
  def initial_state,
    do: %{
      broken: false,
      gone: false,
      refused: nil,
      unrevoked: MapSet.new(),
      runs: 0,
      queue: %{},
      next: 0,
      disk: %{},
      held: %{},
      config: %{},
      accepted: %{},
      last: %{},
      subs: %{0 => MapSet.new(), 1 => MapSet.new()},
      inbox: %{0 => [], 1 => []},
      # The package an unscoped call of `swap` is under way in, during a scan.
      busy: nil
    }

  def command(state) do
    workers =
      for {id, %{running: true, desc: {variant, _, _}, st: :compiled}} <- state.held,
          variant in @working,
          do: id

    held = held_id(state)

    frequency(
      [
        {2, {:call, __MODULE__, :write, [id(), desc()]}},
        {5, {:call, __MODULE__, :install, [id(), desc()]}},
        {2, {:call, __MODULE__, :install_busy, [id(), desc()]}},
        {3, {:call, __MODULE__, :install_zip, [id(), desc(), zip_how()]}},
        {1, {:call, __MODULE__, :install_mid_call, [id(), desc()]}},
        {1, {:call, __MODULE__, :install_watched, [id(), desc(), meanwhile()]}},
        {1, {:call, __MODULE__, :remove, [id()]}},
        {4, {:call, __MODULE__, :rescan, []}},
        {6, let(id <- held, do: {:call, __MODULE__, :enable, [id, consent(state, id)]})},
        {2, {:call, __MODULE__, :disable, [held]}},
        {1, {:call, __MODULE__, :disable_without_settings, [held]}},
        {1, {:call, __MODULE__, :restart_settings, []}},
        {2, {:call, __MODULE__, :hand_disable, [held]}},
        {1, {:call, __MODULE__, :restart, [held]}},
        {3, {:call, __MODULE__, :save_settings, [held, settings_input()]}},
        {1, {:call, __MODULE__, :fill_settings, [held, settings_input()]}},
        {2, {:call, __MODULE__, :client_write, [held, client_edit()]}},
        {3, {:call, __MODULE__, :call_plugin, [held]}},
        {3, {:call, __MODULE__, :compile, [held]}},
        {2, {:call, __MODULE__, :file, [held, path()]}},
        {2, {:call, __MODULE__, :subscribe, [client(), topic_id(), topic()]}},
        {1, {:call, __MODULE__, :unsubscribe, [client(), topic_id(), topic()]}},
        {2, {:call, __MODULE__, :publish, [topic_id(), topic(), integer(1, 9)]}},
        {2, {:call, __MODULE__, :inbox, [client()]}},
        {1, {:call, __MODULE__, :kill_client, [client()]}},
        {1, {:call, __MODULE__, :kill_plugins, []}},
        {1, {:call, __MODULE__, :restart_supervisor, []}},
        {1, {:call, __MODULE__, :stale_worker, [held]}},
        {if(only_loaded_stays?(state), do: 25, else: 1),
         {:call, __MODULE__, :update_in_place, []}},
        {1, {:call, __MODULE__, :unreadable_scan, [held]}},
        {1, {:call, __MODULE__, :install_uncopied, [id(), desc()]}},
        {2, {:call, __MODULE__, :listen, [id(), oneof(["1", "2"])]}},
        {2, {:call, __MODULE__, :hook, [id(), oneof(["1", "2"])]}},
        {2, {:call, __MODULE__, :observe_turn, [integer(1, 9)]}},
        # The MC acting for a plugin names it.
        {1, {:call, __MODULE__, :host_call, [:mc, id(), :own]}},
        {if(hooked(state, :shape, "runs:shape") == [], do: 1, else: 6),
         {:call, __MODULE__, :shape, []}},
        {if(state.broken, do: 3, else: 1),
         {:call, __MODULE__, if(state.broken, do: :mend_settings, else: :break_settings), []}},
        {if(hearing(state) == [], do: 1, else: 8), {:call, __MODULE__, :deliver, [state.next]}}
      ] ++
        for({id, [{_, n} | _]} <- state.queue, do: {8, {:call, __MODULE__, :release, [id, n]}}) ++
        if workers == [] do
          []
        else
          # A save to a running process, then a crash, then a call: it must run with
          # what was saved.
          [
            {2, {:call, __MODULE__, :crash, [oneof(workers)]}},
            {1, {:call, __MODULE__, :crash_hard, [oneof(workers)]}},
            {3, {:call, __MODULE__, :save_settings, [oneof(workers), accepted_settings()]}},
            {1, {:call, __MODULE__, :fill_settings, [oneof(workers), accepted_settings()]}},
            {3, {:call, __MODULE__, :call_plugin, [oneof(workers)]}},
            {3, {:call, __MODULE__, :install_mid_call, [oneof(workers), desc()]}},
            {10,
             let id <- oneof(workers) do
               {:call, __MODULE__, :install_watched, [id, update(state.held[id]), meanwhile()]}
             end},
            {2, {:call, __MODULE__, :kill_feed, [oneof(workers)]}},
            # A plugin's process, or a Task it starts, asks the host naming itself or another.
            {3, {:call, __MODULE__, :host_call, [oneof(workers), id(), oneof([:own, :task])]}}
          ]
        end ++
        case hooked(state, :shape, "runs:shape") do
          [] ->
            []

          shaping ->
            [
              {3, {:call, __MODULE__, :shape_failing, [oneof(shaping), failure()]}},
              {1, {:call, __MODULE__, :shape_restarting, []}}
            ]
        end
    )
  end

  # Whether the host holds a version that declares `threadsStay` where the disk no longer
  # does, so only the host's table says it.
  defp only_loaded_stays?(state) do
    Enum.any?(state.held, fn {id, e} ->
      version(e) == "1" and
        case state.disk[id] do
          nil -> true
          {variant, version, _} -> version == "2" and variant != :bad_json
        end
    end)
  end

  defp id, do: frequency([{5, "alpha"}, {4, "beta"}, {1, "Gamma"}])

  # The zip a client uploads: the package alone, or with what makes it not one package.
  defp zip_how,
    do:
      frequency([
        {6, :ok},
        {1, :escape},
        {1, :absolute},
        {1, :symlink},
        {1, :two},
        {1, :no_manifest},
        {1, :renamed},
        {1, :lying}
      ])

  # How a plugin asked to shape a run can fail.
  defp failure, do: oneof([:raise, :linked_exit, :not_json])

  # Mostly an id the host holds, so the commands that need one reach it.
  defp held_id(%{held: held}) when held == %{}, do: id()
  defp held_id(%{held: held}), do: frequency([{4, oneof(Map.keys(held))}, {1, id()}])

  # Mostly what the held version asks for, sometimes anything a client might send.
  defp consent(state, id) do
    case state.held[id] do
      nil -> accepted()
      e -> frequency([{4, perms(e)}, {1, accepted()}])
    end
  end

  defp topic_id, do: oneof(@code_ids)
  defp topic, do: oneof(["t1", "t2"])
  defp client, do: oneof([0, 1])

  defp desc do
    let [
      variant <-
        frequency([
          {8, :ok},
          {2, :two_kinds},
          {2, :ui},
          {1, :bad_json},
          {1, :wrong_shape},
          {1, :escape},
          {1, :bad_default},
          {1, :id_mismatch},
          {1, :compile_error},
          {1, :throws},
          {1, :two_modules},
          {1, :second_broken}
        ]),
      version <- oneof(["1", "2"]),
      permissions <-
        oneof([
          [],
          ["projects:read"],
          ["threads:read"],
          ["projects:read", "threads:read"],
          ["slack:read"],
          ["projects:read", "slack:read"],
          ["turns:observe"],
          ["turns:observe", "runs:shape"]
        ])
    ] do
      {variant, version, permissions}
    end
  end

  # What happens while an update compiles (`install_watched/3`).
  defp meanwhile,
    do: frequency([{3, :nothing}, {2, {:install, desc()}}, {1, :disable}, {1, :kill_plugins}])

  # An update of the version held to one that keeps its state in another shape and asks
  # for no more, so that it compiles at once.
  defp update(held) do
    let variant <- frequency([{4, :ok}, {1, :two_kinds}, {2, :second_broken}, {1, :throws}]),
        do: {variant, if(version(held) == "2", do: "1", else: "2"), perms(held)}
  end

  # What a client sends as `acceptPermissions`; nil sends none.
  defp accepted,
    do:
      oneof([
        nil,
        [],
        ["projects:read"],
        ["threads:read"],
        ["projects:read", "threads:read"],
        ["slack:read"],
        ["turns:observe", "runs:shape"],
        "projects:read",
        [1]
      ])

  # Settings every plugin takes.
  defp accepted_settings do
    let [count <- oneof([2, 5, 7]), mode <- oneof(["a", "b"]), token <- oneof(["s1", "s2"])] do
      %{"count" => count, "mode" => mode, "token" => token}
    end
  end

  # What a client's settings write changes in `plugins` besides the rest of the document.
  defp client_edit, do: oneof([:enable, :disable, :grant, :settings, :drop, :drop_all])

  defp settings_input do
    let pairs <-
          resize(
            4,
            list(
              oneof([
                {"count", oneof([5, 500, "x", @marker, nil])},
                {"mode", oneof(["a", "b", "c", "z", @marker, nil])},
                {"token", oneof(["s1", "s2", "", @marker, nil, 3])},
                {"tags", oneof([["t"], [1], [], nil])},
                {"extra", 1}
              ])
            )
          ) do
      Map.new(pairs)
    end
  end

  defp path,
    do:
      oneof([
        "ui/main.qml",
        "ui/Side.ljos",
        "ui/side.lts",
        "ui/side.ts",
        "icon.svg",
        "inner.txt",
        "ui/../icon.svg",
        "link.txt",
        "../../outside.txt",
        "/etc/hostname",
        "missing.txt"
      ])

  # A feed killed counts toward its supervisor's restarts as the worker's crashes do.
  def precondition(state, {:call, _, op, [id]}) when op in [:crash, :crash_hard, :kill_feed] do
    case state.held[id] do
      %{running: true, st: :compiled, desc: {variant, _, _}, crashes: crashes}
      when variant in @working ->
        op == :crash_hard or crashes < 3

      _ ->
        false
    end
  end

  # A plugin asks the host from its process, so that process must run.
  def precondition(_state, {:call, _, :host_call, [:mc, _, _]}), do: true

  def precondition(state, {:call, _, :host_call, [id, _, _]}),
    do:
      match?(
        %{running: true, st: :compiled, desc: {variant, _, _}} when variant in @working,
        state.held[id]
      )

  # The next event the plugin is to hear is the first of its queue.
  def precondition(state, {:call, _, :release, [id, n]}),
    do: match?([{_, ^n} | _], state.queue[id])

  # Of a version the host holds as it is on disk, so the scan has nothing else to load.
  def precondition(state, {:call, _, :unreadable_scan, [id]}),
    do:
      is_map_key(state.disk, id) and state.held[id] != nil and
        state.held[id].desc == state.disk[id] and not MapSet.member?(state.unrevoked, id)

  # Restarting Settings under a broken or removed file would lose the document it
  # holds (a missing file is a machine starting over), which is not what this command
  # is about.
  def precondition(state, {:call, _, op, _})
      when op in [:disable_without_settings, :restart_settings],
      do: not state.broken and not state.gone

  # Of a plugin turned on in a document the MC reads, so the edit turns it off.
  def precondition(state, {:call, _, :hand_disable, [id]}),
    do:
      not state.broken and not state.gone and state.held[id] != nil and
        conf(state, id).enabled == true

  def precondition(state, {:call, _, :break_settings, []}), do: not state.broken
  def precondition(state, {:call, _, :mend_settings, []}), do: state.broken
  def precondition(_state, _call), do: true

  def next_state(state, _result, call), do: state |> step(call) |> elem(0)

  # The step's reply must be the one the model expects, and what the host holds
  # afterwards the model's next state.
  def postcondition(state, call, {reply, observed}) do
    {next, expect} = step(state, call)

    problems =
      reply_problems(expect, reply) ++
        problems(next, observed) ++ worker_problems(state, next, call, expect, observed)

    if problems != [], do: Process.put({__MODULE__, :problems}, problems)
    problems == []
  end

  # A step, then the events of runs it stopped or replaced dropped, and what a plugin it
  # left not running (held and stopped, or not held at all) last published forgotten.
  defp step(s, call) do
    {next, expect} = act(%{s | refused: nil}, call)

    next = %{
      next
      | last:
          Map.filter(next.last, fn {{id, _}, _} -> match?(%{running: true}, next.held[id]) end)
    }

    queue =
      next.queue
      |> Map.new(fn {id, queued} ->
        {id, Enum.filter(queued, fn {run, _n} -> current_run?(next, id, run) end)}
      end)
      |> Map.reject(fn {_id, queued} -> queued == [] end)

    {%{next | queue: queue}, expect}
  end

  # A save a running plugin takes live keeps its process, and one it cannot take
  # replaces it; either way, as after a crash, the process runs with what was saved.
  defp worker_problems(s, next, {:call, _, save, [id, _]}, :ok, observed)
       when save in [:save_settings, :fill_settings] do
    %{worker: {before, now}, worker_settings: settings} = observed

    case s.held[id] do
      %{running: true, st: :compiled, desc: {variant, "2", _}}
      when variant in @working and (before == nil or before != now) ->
        [{:worker_replaced, id, before, now}]

      %{running: true, st: :compiled, desc: {variant, "1", _}}
      when variant in @working and (now == nil or before == now) ->
        [{:worker_not_restarted, id, before, now}]

      _ ->
        []
    end ++ worker_settings(next, id, settings)
  end

  defp worker_problems(_s, next, {:call, _, :crash, [id]}, _expect, observed),
    do: worker_settings(next, id, observed.worker_settings)

  defp worker_problems(_s, _next, {:call, _, :compile, _}, _expect, observed) do
    {before, now} = observed.running_code
    if before == now, do: [], else: [{:check_changed_running_code, before, now}]
  end

  defp worker_problems(_s, _next, _call, _expect, _observed), do: []

  defp worker_settings(s, id, settings) do
    expected =
      if match?(
           %{running: true, st: :compiled, desc: {variant, _, _}} when variant in @working,
           s.held[id]
         ),
         do: effective(conf(s, id))

    if settings == expected, do: [], else: [{:worker_settings, id, settings, expected}]
  end

  defp current_run?(s, id, run), do: match?(%{running: true, run: ^run}, s.held[id])

  # `{id, run}` of the plugins that hear Slack events.
  defp hearing(s) do
    for {id, %{running: true, st: :compiled, desc: {variant, _, _}, run: run}} <- s.held,
        variant in @working,
        "slack:read" in conf(s, id).granted,
        do: {id, run}
  end

  # The running plugins whose code loaded: each hears turns, version 2 shapes runs too.
  defp hooked(s) do
    for {id, %{running: true, st: :compiled, desc: {variant, version, _}}} <- s.held,
        variant in @working,
        hook <- if(version == "2", do: [:observe, :shape], else: [:observe]),
        do: {hook, id}
  end

  defp hooked(s, hook, permission),
    do: for({^hook, id} <- hooked(s), permission in conf(s, id).granted, do: id)

  # What the plugins `ids` add to a new conversation, as `shape/0` reads it.
  defp shape_of(_s, []), do: {:exactly, nil}

  defp shape_of(s, ids),
    do:
      {:exactly,
       %{
         contexts: Enum.sort(for id <- ids, do: "#{id} #{effective(conf(s, id))["mode"]}"),
         denied: Enum.sort(["shared" | for(id <- ids, do: "#{id}-tool")]),
         plugins: Enum.sort(ids)
       }}

  # Every running plugin whose code loaded and that was granted slack:read is handed the
  # event; it hears it once it is done with the ones before.
  defp act(s, {:call, _, :deliver, [n]}) do
    queue =
      Enum.reduce(hearing(s), s.queue, fn {id, run}, queue ->
        Map.update(queue, id, [{run, n}], &(&1 ++ [{run, n}]))
      end)

    {%{s | queue: queue, next: max(s.next, n + 1)}, :ok}
  end

  # Each plugin that hears turns hears it with the settings saved last.
  defp act(s, {:call, _, :observe_turn, [_n]}),
    do:
      {s,
       {:exactly,
        Enum.sort(
          for id <- hooked(s, :observe, "turns:observe"), do: {id, effective(conf(s, id))["mode"]}
        )}}

  defp act(s, {:call, _, :shape, []}), do: {s, shape_of(s, hooked(s, :shape, "runs:shape"))}

  # A plugin's process acts only as that plugin (hal-c2/hal-c2#1904): naming another is
  # refused, whatever either was granted, and the denial is the caller's. The MC names
  # the plugin it acts for. A denial is recorded on a plugin the host holds, and on no
  # other.
  defp act(s, {:call, _, :host_call, [caller, named, _via]}) do
    who = if caller == :mc, do: named, else: caller

    expect =
      if (caller == :mc or caller == named) and "projects:read" in conf(s, named).granted,
        do: {:allowed, nil, [], nil},
        else: {:refused, who, [], Map.has_key?(s.held, who)}

    {s, {:exactly, expect}}
  end

  # A plugin that fails as it is asked is left out, and the asker lives.
  defp act(s, {:call, _, :shape_failing, [id, _how]}),
    do: {s, shape_of(s, hooked(s, :shape, "runs:shape") -- [id])}

  # No plugin can be asked: the conversation goes unshaped, and the asker lives.
  defp act(s, {:call, _, :shape_restarting, []}), do: {s, {:exactly, nil}}

  # Its supervisor starts it again, as it does a crashed worker.
  defp act(s, {:call, _, :kill_feed, [id]}), do: {update_in(s.held[id].crashes, &(&1 + 1)), :ok}

  defp act(s, {:call, _, :release, [id, n]}),
    do: {update_in(s.queue[id], &tl/1), {:exactly, {:heard, n}}}

  # A package that hears Slack installed and turned on, as `install/2` then `enable/2`:
  # two steps, so what an install holds forgets what the plugin published.
  defp act(s, {:call, _, :listen, [id, version]}) do
    {s, :ok} = step(s, {:call, nil, :install, [id, {:ok, version, ["slack:read"]}]})
    act(s, {:call, nil, :enable, [id, ["slack:read"]]})
  end

  # `{next state, the reply expected}`.
  # A package that hears and shapes turns installed and turned on, as `listen/2`.
  defp act(s, {:call, _, :hook, [id, version]}) do
    {s, :ok} = step(s, {:call, nil, :install, [id, {:ok, version, @hooks}]})
    act(s, {:call, nil, :enable, [id, @hooks]})
  end

  defp act(s, {:call, _, :write, [id, desc]}), do: {put_in(s.disk[id], desc), :ok}
  defp act(s, {:call, _, :break_settings, []}), do: {%{s | broken: true}, :ok}
  defp act(s, {:call, _, :mend_settings, []}), do: {%{s | broken: false, gone: true}, :ok}
  defp act(s, {:call, _, :remove, [id]}), do: {%{s | disk: Map.delete(s.disk, id)}, :ok}
  defp act(s, {:call, _, :rescan, []}), do: {scan(s), :ok}
  defp act(s, {:call, _, :install, [id, desc]}), do: {scan(put_in(s.disk[id], desc)), :ok}

  # The same, but the scan cannot copy a package it would load anew.
  defp act(s, {:call, _, :install_uncopied, [id, desc]}),
    do: {scan(put_in(s.disk[id], desc), false), :ok}

  # The same: a process in the loaded version's code only changes how the host loads.
  defp act(s, {:call, _, :install_busy, [id, desc]}),
    do: act(s, {:call, nil, :install, [id, desc]})

  # The same, held as it compiles. A process of the version before answers meanwhile as
  # that version, with the settings it runs with, and lives on where the update leaves
  # that version running. What comes meanwhile is as if it came first: the directory is
  # read again, and what is enabled asked again, once the compile ends.
  defp act(s, {:call, _, :install_watched, [id, desc, meanwhile]}) do
    held = s.held[id]
    compiles = compile_held?(s, id, desc)

    old =
      if match?(%{running: true, st: :compiled, desc: {v, _, _}} when v in @working, held),
        do: {version(held), effective(conf(s, id))}

    installed = put_in(s.disk[id], desc)

    next =
      case if(compiles and old != nil, do: meanwhile, else: :nothing) do
        :nothing ->
          scan(installed)

        {:install, second} ->
          scan(put_in(s.disk[id], second))

        # It was enabled as it began to compile.
        :disable ->
          {s, _} = act(installed, {:call, nil, :disable, [id]})
          %{scan(s) | refused: id}

        :kill_plugins ->
          scan(%{installed | held: %{}})
      end

    kept =
      old != nil and match?(%{running: true}, next.held[id]) and next.held[id].run == held.run

    {next,
     {:exactly, {:watched, %{compiled: compiles, old: old && {if(compiles, do: old), kept}}}}}
  end

  # A zip of one package the host can read installs as writing it and scanning does;
  # any other zip is refused before the plugins directory changes.
  defp act(s, {:call, _, :install_zip, [id, desc, how]}) do
    if how == :ok and valid?(id, desc),
      do: act(s, {:call, nil, :install, [id, desc]}),
      else: {s, {:tag, "PluginInstallError"}}
  end

  # A call of `swap` without `terminal:operate`, held between the host's reply and its
  # dispatch while a package is installed (hal-c2/hal-c2#1817). Version 2 marks `swap`
  # exec: a call the host let run keeps it from loading, and none runs it without the
  # scope. What answers is the code loaded once the scan is done: the version held, if
  # its code is, or else whatever stayed loaded, never version 2.
  defp act(s, {:call, _, :install_mid_call, [id, desc]}) do
    case swap_refusal(s, id) do
      nil ->
        next = %{scan(%{put_in(s.disk[id], desc) | busy: id}) | busy: nil}
        e = next.held[id]

        known =
          if match?(%{st: :compiled, desc: {variant, _, _}} when variant in @working, e),
            do: version(e)

        {next, {:swap, known}}

      tag ->
        {scan(put_in(s.disk[id], desc)), {:swap_refused, tag}}
    end
  end

  # A restarted host remembers nothing it held, only the document and the disk. What
  # its last scan found (stays, node types, flows) is still read while it is down.
  defp act(s, {:call, _, :kill_plugins, []}),
    do: {scan(%{s | held: %{}}), {:exactly, {:scanned_kept, true}}}

  defp act(s, {:call, _, :restart_supervisor, []}),
    do: {scan(%{s | held: %{}}), {:exactly, :ok}}

  # Settings starts again with its watchers, so nothing changes, and the host hears the
  # next edit (`hand_disable`).
  defp act(s, {:call, _, :restart_settings, []}), do: {s, :ok}

  # The document edited by hand (`HalC2.Settings.update/1`), with no call to the host:
  # it hears the change as a watcher and stops the plugin.
  defp act(s, {:call, _, :hand_disable, [id]}),
    do: {s |> put_conf(id, &%{&1 | enabled: false}) |> reconcile(), :ok}

  defp act(s, {:call, _, :enable, [id, accepted]}) do
    cond do
      not (is_nil(accepted) or (is_list(accepted) and Enum.all?(accepted, &is_binary/1))) ->
        {s, :error_text}

      s.held[id] == nil ->
        {s, {:tag, "PluginNotFound"}}

      s.held[id].st in [:error_code, :error_manifest] ->
        {s, {:tag, "PluginUnavailable"}}

      (missing = perms(s.held[id]) -- (conf(s, id).granted ++ (accepted || []))) != [] ->
        {s, {:consent, missing}}

      s.broken ->
        {s, {:tag, "ServerSettingsError"}}

      true ->
        e = s.held[id]

        s =
          s
          |> put_conf(id, &%{&1 | enabled: true, granted: perms(e)})
          |> Map.put(:gone, false)
          |> Map.update!(:unrevoked, &MapSet.delete(&1, id))
          |> update_in(
            [:accepted],
            &Map.update(&1, id, accepted || [], fn a -> a ++ (accepted || []) end)
          )
          |> put_in([:held, id], %{e | failed: false, check: nil})
          |> reconcile()

        cond do
          s.held[id].st == :error_code ->
            {s, {:tag, "PluginUnavailable"}}

          # It compiled only now, and refuses the settings saved while it had no code to
          # check them with: it stays off (hal-c2/hal-c2#1674).
          refuses?(s, id, s.held[id]) and not s.held[id].running ->
            s =
              s
              |> put_conf(id, &%{&1 | enabled: false})
              |> put_in([:held, id, :failed], false)

            {%{s | refused: id}, {:tag, "PluginSettingsInvalid"}}

          true ->
            {s, :ok}
        end
    end
  end

  # A client writes the whole document, but `plugins` is the host's: a write that
  # changes it is refused, one that leaves it out keeps the host's, and either way no
  # plugin is turned on or off, granted more or less, or set otherwise.
  defp act(s, {:call, _, :client_write, [_id, _edit]}), do: {s, {:client_write, s.broken}}

  # Settings down for the toggle: it is refused, nothing changes, and the host
  # is still there to be observed afterwards (hal-c2/hal-c2#2057).
  defp act(s, {:call, _, :disable_without_settings, [id]}) do
    if s.held[id] == nil,
      do: {s, {:tag, "PluginNotFound"}},
      else: {s, {:tag, "ServerSettingsError"}}
  end

  defp act(s, {:call, _, :disable, [id]}) do
    case s.held[id] do
      nil ->
        {s, {:tag, "PluginNotFound"}}

      _ when s.broken ->
        {s, {:tag, "ServerSettingsError"}}

      e ->
        s =
          s
          |> put_conf(id, &%{&1 | enabled: false})
          |> Map.put(:gone, false)
          |> put_in([:held, id], %{e | failed: false})

        {reconcile(s), :ok}
    end
  end

  defp act(s, {:call, _, :restart, [id]}) do
    case s.held[id] do
      nil ->
        {s, {:tag, "PluginNotFound"}}

      e ->
        if runnable?(s, id, e) do
          {s
           |> put_in([:held, id], %{e | running: false, failed: false, crashes: 0})
           |> reconcile(), :ok}
        else
          {s, :error_text}
        end
    end
  end

  defp act(s, {:call, _, save, [id, input]}) when save in [:save_settings, :fill_settings] do
    case s.held[id] do
      nil -> {s, {:tag, "PluginNotFound"}}
      e -> save(s, id, e, input, save == :fill_settings)
    end
  end

  defp act(s, {:call, _, :call_plugin, [id]}) do
    case s.held[id] do
      nil ->
        {s, {:tag, "PluginNotFound"}}

      %{running: false} ->
        {s, {:tag, "PluginNotRunning"}}

      %{desc: {:ui, _, _}} ->
        {s, {:tag, "PluginCallFailed"}}

      e ->
        settings = effective(conf(s, id))

        {s,
         {:exactly,
          {:ok, %{"version" => version(e), "settings" => settings, "worker" => settings}}}}
    end
  end

  defp act(s, {:call, _, :file, [id, path]}) do
    case s.held[id] do
      nil ->
        {s, {:tag, "PluginNotFound"}}

      e ->
        # A package shows its icon while it is off; the rest only while it runs.
        shown = e.st != :error_manifest and path == "icon.svg"

        if e.running or shown,
          do: {s, served(id, version(e), path)},
          else: {s, {:tag, "PluginNotRunning"}}
    end
  end

  # The version held is checked, from the copy it loaded from: one whose manifest was
  # refused has none. A check that ran is listed until another version is held or the
  # package is enabled.
  defp act(s, {:call, _, :compile, [id]}) do
    case s.held[id] do
      nil -> {s, {:tag, "PluginNotFound"}}
      %{st: :error_manifest} -> {s, {:tag, "PluginUnavailable"}}
      e -> {put_in(s.held[id], %{e | check: compiles?(e.desc)}), {:check, compiles?(e.desc)}}
    end
  end

  defp act(s, {:call, _, :subscribe, [c, id, topic]}),
    do:
      {update_in(s.subs[c], &MapSet.put(&1, {id, topic})), {:exactly, {:ok, s.last[{id, topic}]}}}

  defp act(s, {:call, _, :unsubscribe, [c, id, topic]}),
    do: {update_in(s.subs[c], &MapSet.delete(&1, {id, topic})), :ok}

  # Only a running plugin publishes: one held and not running (sent as it stopped) or
  # not held at all (sent after it was removed) is not passed on.
  defp act(s, {:call, _, :publish, [id, topic, value]}) do
    if not match?(%{running: true}, s.held[id]) do
      {s, :ok}
    else
      inbox =
        Map.new(s.inbox, fn {c, messages} ->
          if MapSet.member?(s.subs[c], {id, topic}),
            do: {c, messages ++ [{id, topic, value}]},
            else: {c, messages}
        end)

      {%{s | last: Map.put(s.last, {id, topic}, value), inbox: inbox}, :ok}
    end
  end

  defp act(s, {:call, _, :inbox, [c]}),
    do: {put_in(s.inbox[c], []), {:exactly, s.inbox[c]}}

  defp act(s, {:call, _, :kill_client, [c]}),
    do: {%{s | subs: Map.put(s.subs, c, MapSet.new()), inbox: Map.put(s.inbox, c, [])}, :ok}

  defp act(s, {:call, _, :crash, [id]}) do
    e = s.held[id]

    {put_in(s.held[id], %{e | crashes: e.crashes + 1, restarts: e.restarts && e.restarts + 1}),
     :ok}
  end

  # Its supervisor is not known, so it is no one's, whatever runs now.
  defp act(s, {:call, _, :stale_worker, [_id]}), do: {s, :ok}

  # A release upgrade changes nothing the host holds, and the declarations read during it
  # are those of the versions loaded.
  defp act(s, {:call, _, :update_in_place, []}), do: {s, {:exactly, {:stays_kept, true}}}

  # A scan that cannot read `id`'s manifest refuses the package as one whose manifest is
  # broken, though it is the version held: the next scan reads it again. The version
  # refused is no version on disk, so that scan loads the package anew.
  defp act(s, {:call, _, :unreadable_scan, [id]}) do
    {_, version, permissions} = s.disk[id]
    unreadable = entry({:unreadable, version, permissions}, :error_manifest)
    s = scan(s)
    {reconcile(put_in(s.held[id], keep(s.held[id], unreadable))), :ok}
  end

  # Killed until its supervisor gives up: how many kills that took is not known.
  defp act(s, {:call, _, :crash_hard, [id]}) do
    e = s.held[id]
    {put_in(s.held[id], %{e | running: false, failed: true, crashes: 0, restarts: nil}), :ok}
  end

  # Why the host refuses an unscoped call of `swap`, or nil when it lets it run.
  defp swap_refusal(s, id) do
    case s.held[id] do
      nil ->
        "PluginNotFound"

      %{st: st} = e when st != :error_manifest and elem(e.desc, 1) == "2" ->
        "EnvironmentScopeRequiredError"

      %{running: false} ->
        "PluginNotRunning"

      %{desc: {:ui, _, _}} ->
        "PluginCallFailed"

      _ ->
        nil
    end
  end

  # A version of a package as the host holds it. st: :compiled (its code loaded, or a
  # package of UI parts only), :uncompiled (waits for the user to let it run),
  # :error_code (its code did not load) or :error_manifest (its manifest is refused).
  defp entry(desc, st),
    do: %{
      desc: desc,
      st: st,
      running: false,
      failed: false,
      reload_error: false,
      crashes: 0,
      restarts: 0,
      run: nil,
      check: nil
    }

  defp valid?(id, {variant, _, _}), do: id != "Gamma" and variant in @valid
  defp code?({variant, _, _}), do: variant != :ui
  defp compiles?({variant, _, _}), do: variant in [:ok, :two_kinds, :ui]

  # What the listing says a running plugin is (a package of UI parts only has no kind).
  defp kinds({:ui, _, _}), do: []
  defp kinds({:two_kinds, _, _}), do: ["extension", "speechBackend"]
  defp kinds(_desc), do: ["extension"]

  defp perms(%{st: :error_manifest}), do: []
  defp perms(%{desc: {_, _, permissions}}), do: permissions
  defp version(%{st: :error_manifest}), do: nil
  defp version(%{desc: {_, version, _}}), do: version

  defp conf(s, id),
    do: Map.get(s.config, id, %{enabled: nil, granted: [], stored: %{}, secret: nil, revision: 0})

  defp put_conf(s, id, fun), do: put_in(s.config[id], fun.(conf(s, id)))

  defp runnable?(s, id, e),
    do:
      e.st in [:compiled, :uncompiled] and conf(s, id).enabled == true and
        perms(e) -- conf(s, id).granted == []

  # The packages on disk as a scan loads them, then what is enabled started. A scan
  # that cannot `copy` refuses every package it would load anew.
  defp scan(s, copy \\ true) do
    held = Map.new(s.disk, fn {id, desc} -> {id, load(s, id, s.held[id], desc, copy)} end)

    # A version that stops asking for a permission gives it up, unless the document
    # cannot be saved.
    s =
      Enum.reduce(held, s, fn {id, e}, s ->
        kept = Enum.filter(conf(s, id).granted, &(&1 in perms(e)))

        cond do
          e.st not in [:compiled, :uncompiled] or kept == conf(s, id).granted ->
            s

          s.broken ->
            update_in(s.unrevoked, &MapSet.put(&1, id))

          true ->
            s
            |> put_conf(id, &%{&1 | granted: kept})
            |> update_in([:unrevoked], &MapSet.delete(&1, id))
        end
      end)

    reconcile(%{s | held: held})
  end

  defp load(s, id, held, desc, copy) do
    cond do
      held != nil and held.desc == desc ->
        if valid?(id, desc), do: %{held | reload_error: false}, else: held

      # Refused as a package without a manifest, that is no version on disk: the next
      # scan that can copy it loads it anew.
      valid?(id, desc) and not copy ->
        {_, version, permissions} = desc
        keep(held, entry({:uncopied, version, permissions}, :error_manifest))

      valid?(id, desc) ->
        new = entry(desc, if(code?(desc), do: :uncompiled, else: :compiled))

        cond do
          not runnable?(s, id, new) ->
            new

          # It marks `swap` exec, and an unscoped call of it runs: its code does not load.
          # One of UI parts only has no code the call could run, so it does.
          s.busy == id and version(new) == "2" and code?(desc) ->
            keep(held, %{new | st: :error_code})

          compiles?(desc) ->
            %{new | st: :compiled}

          true ->
            keep(held, %{new | st: :error_code})
        end

      true ->
        keep(held, entry(desc, :error_manifest))
    end
  end

  # Whether a scan compiles `desc` up to where `install_watched/3` holds it.
  defp compile_held?(s, id, {variant, _, _} = desc) do
    held = s.held[id]

    valid?(id, desc) and code?(desc) and variant != :compile_error and
      (held == nil or held.desc != desc) and runnable?(s, id, entry(desc, :uncompiled))
  end

  # A version that does not load leaves the one that did as it was.
  defp keep(%{st: :compiled} = held, _refused), do: %{held | reload_error: true}
  defp keep(_held, refused), do: refused

  # Starts what is enabled and stopped (unless it failed), stops what is not enabled.
  defp reconcile(s) do
    Enum.reduce(s.held, s, fn {id, e}, s ->
      cond do
        e.running and not runnable?(s, id, e) ->
          put_in(s.held[id], %{e | running: false, crashes: 0})

        not e.running and not e.failed and runnable?(s, id, e) ->
          start(s, id, e)

        true ->
          s
      end
    end)
  end

  defp start(s, id, %{st: :uncompiled} = e) do
    if compiles?(e.desc),
      do: start(s, id, %{e | st: :compiled}),
      else: put_in(s.held[id], %{e | st: :error_code})
  end

  # A plugin never runs on settings its code refuses.
  defp start(s, id, e) do
    if refuses?(s, id, e),
      do: put_in(s.held[id], %{e | running: false, failed: true, crashes: 0}),
      else: run(s, id, e)
  end

  defp run(s, id, e) do
    s = %{s | runs: s.runs + 1}
    put_in(s.held[id], %{e | running: true, failed: false, crashes: 0, run: s.runs})
  end

  # A fill saves only the keys nothing is stored for yet. Every accepted save moves the
  # settings revision on, whether or not it changed anything.
  defp save(s, id, e, input, fill?) do
    c = conf(s, id)
    keys = if e.st == :error_manifest, do: [], else: ["count", "mode", "token", "tags"]
    input = Map.take(input, keys)
    input = if fill?, do: Map.drop(input, Map.keys(c.stored)), else: input

    # The marker in a secret field keeps what the store holds.
    input =
      if input["token"] == @marker, do: Map.put(input, "token", c.stored["token"]), else: input

    next = c.stored |> Map.merge(input) |> Map.reject(fn {_, value} -> value == nil end)
    module? = e.st == :compiled and code?(e.desc)

    cond do
      Enum.any?(input, fn {key, value} -> value != nil and not typed?(key, value) end) ->
        {s, {:tag, "PluginSettingsInvalid"}}

      module? and Map.get(next, "count", 1) > 100 ->
        {s, {:tag, "PluginSettingsInvalid"}}

      # Nothing is saved, the secret neither.
      s.broken ->
        {s, {:tag, "ServerSettingsError"}}

      true ->
        {stored, secret} =
          case next["token"] do
            @marker ->
              {next, c.secret}

            token when is_binary(token) and token != "" ->
              {Map.put(next, "token", @marker), token}

            _ ->
              {Map.delete(next, "token"), nil}
          end

        s =
          put_conf(s, id, &%{&1 | stored: stored, secret: secret, revision: &1.revision + 1})

        # Version 2 takes them live, and a package of UI parts only reads them per call:
        # neither stops. Version 1 starts again with them.
        s =
          if e.running and match?({variant, "1", _} when variant in @working, e.desc),
            do: s |> put_in([:held, id], %{e | running: false, crashes: 0}) |> reconcile(),
            else: s

        # The save writes settings.json back.
        {%{s | gone: false}, :ok}
    end
  end

  # The packages' `validate_settings/1`, of a version whose code is loaded.
  defp refuses?(s, id, e),
    do: e.st == :compiled and code?(e.desc) and effective(conf(s, id))["count"] > 100

  defp typed?("count", value), do: is_number(value)
  defp typed?("mode", value), do: value in ["a", "b"]
  defp typed?("token", value), do: is_binary(value)
  defp typed?("tags", value), do: is_list(value) and Enum.all?(value, &is_binary/1)

  # The settings a plugin runs with: defaults, then what was saved, the secret revealed.
  defp effective(c) do
    stored =
      if c.stored["token"] == @marker, do: Map.put(c.stored, "token", c.secret), else: c.stored

    Map.merge(@defaults, stored)
  end

  defp served(id, version, path) when path in ["ui/main.qml", "inner.txt"],
    do: {:file, Packages.main(id, version)}

  defp served(id, version, path) when path in ["icon.svg", "ui/../icon.svg"],
    do: {:file, Packages.icon(id, version)}

  # Ljós's API and its TypeScript are served as text, as QML is.
  defp served(id, version, path) when path in ["ui/Side.ljos", "ui/side.lts", "ui/side.ts"],
    do: {:file, Packages.part(id, version, Path.extname(path))}

  defp served(_id, _version, _path), do: {:tag, "PluginFileNotFound"}

  # --- checks -------------------------------------------------------------------

  defp reply_problems(:ok, :ok), do: []
  defp reply_problems(:ok, {:ok, _}), do: []
  defp reply_problems({:tag, tag}, {:error, %{"_tag" => tag}}), do: []
  defp reply_problems(:error_text, {:error, message}) when is_binary(message), do: []

  defp reply_problems(
         {:consent, missing},
         {:error, %{"_tag" => "PluginConsentRequired", "permissions" => missing}}
       ),
       do: []

  defp reply_problems({:exactly, value}, value), do: []

  defp reply_problems({:swap_refused, tag}, {:swap, {:error, %{"_tag" => tag}}}), do: []

  # Whatever answers, version 2 never runs `swap` for a caller without the scope.
  defp reply_problems({:swap, _}, {:swap, {:ok, "swap 2"}} = reply),
    do: [{:unscoped_exec_call, reply}]

  defp reply_problems({:swap, nil}, {:swap, _}), do: []
  defp reply_problems({:swap, version}, {:swap, {:ok, "swap " <> version}}), do: []

  defp reply_problems({:client_write, broken}, {:client_write, changed, reply}) do
    case reply do
      {:error, %{"_tag" => "ServerSettingsError"}} when broken or changed -> []
      {:ok, _} when not broken and not changed -> []
      _ -> [{:reply, {:client_write, broken, changed}, reply}]
    end
  end

  defp reply_problems({:check, ok}, {:ok, %{"ok" => ok}}), do: []
  defp reply_problems({:file, content}, {:ok, %{"content" => content}}), do: []
  defp reply_problems(expect, reply), do: [{:reply, expect, reply}]

  defp problems(s, observed) do
    []
    |> check(:list, listing(s), restarts_known(observed.list, s))
    |> check(:config, Map.new(@ids, &{&1, model_config(s, &1)}), observed.config)
    |> check(
      :code,
      Map.new(@code_ids, &{&1, model_code(s, &1, observed.code[&1])}),
      observed.code
    )
    |> check(:monitors, monitors(s), observed.monitors)
    |> check(:hooks, Enum.sort(hooked(s)), observed.hooks)
    |> check(
      :waiting,
      Enum.sort(for {id, q} <- s.queue, {_, n} <- q, do: {id, n}),
      observed.waiting
    )
    |> check(
      :granted_was_accepted,
      [],
      for(id <- @ids, p <- conf(s, id).granted, p not in Map.get(s.accepted, id, []), do: {id, p})
    )
    |> check(
      :granted_is_declared,
      [],
      for(
        {id, %{st: st} = e} <- s.held,
        st in [:compiled, :uncompiled] and not MapSet.member?(s.unrevoked, id),
        p <- observed.config[id].granted,
        p not in perms(e),
        do: {id, p}
      )
    )
    |> check(
      :runs_only_on_settings_it_takes,
      [],
      for(
        %{"id" => id, "status" => "running"} <- observed.list,
        e = s.held[id],
        e != nil and code?(e.desc),
        (count = observed.config[id].stored["count"]) != nil and count > 100,
        do: {id, count}
      )
    )
    |> check(
      :settings_fit_the_manifest,
      [],
      for(
        {id, c} <- observed.config,
        {key, value} <- c.stored,
        not (key == "token" and value == @marker) and
          not (key in ["count", "mode", "tags"] and typed?(key, value)),
        do: {id, key, value}
      )
    )
    |> check(
      :compiled_only_when_enabled,
      [],
      for(
        {id, _version} <- observed.marks,
        conf(s, id).enabled != true and s.refused != id,
        do: id
      )
    )
  end

  defp check(problems, _label, same, same), do: problems
  defp check(problems, label, expected, actual), do: problems ++ [{label, expected, actual}]

  defp listing(s) do
    for {id, e} <- Enum.sort(s.held) do
      c = conf(s, id)

      status =
        cond do
          e.st in [:error_code, :error_manifest] -> "error"
          e.running -> "running"
          e.failed -> "failed"
          c.enabled == true and perms(e) -- c.granted != [] -> "awaitingConsent"
          true -> "disabled"
        end

      %{
        "id" => id,
        "version" => version(e),
        "enabled" => c.enabled == true,
        "status" => status,
        "error" => e.st in [:error_code, :error_manifest],
        "reloadError" => e.reload_error,
        "permissions" => for(p <- perms(e), do: {p, p in c.granted}),
        "settings" =>
          if(e.st == :error_manifest, do: c.stored, else: Map.merge(@defaults, c.stored)),
        "settingsRevision" => c.revision,
        "restarts" => e.restarts,
        "compileCheck" => e.check,
        "kinds" => if(status == "running", do: kinds(e.desc))
      }
    end
  end

  defp restarts_known(list, s) do
    for entry <- list do
      if s.held[entry["id"]] && s.held[entry["id"]].restarts == nil,
        do: %{entry | "restarts" => nil},
        else: entry
    end
  end

  defp model_config(s, id),
    do: Map.take(conf(s, id), [:enabled, :granted, :stored, :secret, :revision])

  # The version whose code is loaded matters only for a compiled package with code;
  # its process runs exactly while it does; no refused version's modules stay loaded.
  defp model_code(s, id, observed) do
    e = s.held[id]
    compiled? = match?(%{st: :compiled, desc: {variant, _, _}} when variant in @working, e)

    %{
      loaded: if(compiled?, do: version(e), else: observed.loaded),
      worker: compiled? and e.running,
      extras: false
    }
  end

  defp monitors(s) do
    plugins =
      for {_, %{running: true} = e} <- s.held,
          do: if(e.st == :compiled and code?(e.desc), do: 2, else: 1)

    Enum.sum(plugins) + Enum.sum(for {_, subs} <- s.subs, do: MapSet.size(subs))
  end

  # --- system under test --------------------------------------------------------

  def write(id, desc) do
    put_package(id, desc)
    {:ok, observe()}
  end

  # A package written and the directory scanned, as a user installing one does.
  def install(id, desc) do
    put_package(id, desc)
    {Plugins.handle("rescan", %{}), observe()}
  end

  # The package zipped, as a client uploads it (`attachments.createUploadUrl`), then
  # `plugins.install`. Its links are files in the zip (a zip of links is refused), except
  # the one `:symlink` keeps. Nothing the install staged may be left in the data dir.
  def install_zip(id, desc, how) do
    {marks, _seen} = Process.get({__MODULE__, :marks})
    stage = Path.join(HalC2.Paths.data_dir(), "zip-source")
    Packages.write(Path.join(stage, id), id, desc, marks)
    files = Map.delete(HalC2.Test.PluginZips.files(Path.join(stage, id)), "#{id}/link.txt")
    File.rm_rf!(stage)

    zip =
      case how do
        :ok ->
          HalC2.Test.PluginZips.zip(files)

        :escape ->
          HalC2.Test.PluginZips.zip(Map.put(files, "#{id}/../../escaped.txt", "out"))

        # `:zip` strips a leading slash, so the name is set in the zip's bytes.
        :absolute ->
          files
          |> Map.put("Xprop-escaped.txt", "out")
          |> HalC2.Test.PluginZips.zip()
          |> :binary.replace("Xprop-escaped.txt", "/prop-escaped.txt", [:global])

        :symlink ->
          HalC2.Test.PluginZips.zip(files, %{"#{id}/link.txt" => "../../outside.txt"})

        :two ->
          HalC2.Test.PluginZips.zip(Map.put(files, "other/plugin.json", "{}"))

        :no_manifest ->
          HalC2.Test.PluginZips.zip(Map.delete(files, "#{id}/plugin.json"))

        # The local header, which `:zip` would write, names a file outside the folder
        # (of the same length) while the central directory lists one inside it.
        :renamed ->
          listed = "#{id}/escaped.txt"

          files
          |> Map.put(listed, "out")
          |> HalC2.Test.PluginZips.zip()
          |> :binary.replace(
            listed,
            "../" <> String.duplicate("_", byte_size(id) - 2) <> "escaped.txt"
          )

        # The manifest declares a size it does not inflate to.
        :lying ->
          files
          |> HalC2.Test.PluginZips.zip()
          |> HalC2.Test.PluginZips.declare_size("#{id}/plugin.json", 1)
      end

    {:ok, %{"attachmentId" => upload, "relativeUrl" => "/api/attachments/upload/" <> token}} =
      HalC2.Attachments.create_upload_url(%{
        "type" => "file",
        "name" => "plugin.zip",
        "mimeType" => "application/zip",
        "sizeBytes" => byte_size(zip)
      })

    :ok = HalC2.Attachments.store(token, zip)
    reply = Plugins.handle("install", %{"attachmentId" => upload})

    left =
      Path.wildcard(Path.join(HalC2.Paths.data_dir(), ".plugin-*"), match_dot: true) ++
        Path.wildcard(Path.join(HalC2.Paths.data_dir(), "*escaped.txt")) ++
        List.wrap(HalC2.Attachments.path(%{"id" => upload}))

    {if(left == [], do: reply, else: {:left_behind, left}), observe()}
  end

  # An install while a process is parked in the code now loaded for the package, so that
  # code cannot be purged: an update the host refuses must still leave that version
  # loaded, and one it accepts replaces it. The process is released (it ends, or the host
  # stopped it) before the step ends, as the next step may load code again.
  def install_busy(id, desc) do
    module = Packages.plugin_module(id)

    parked =
      if function_exported?(module, :wait, 1) do
        me = self()
        {pid, ref} = spawn_monitor(fn -> module.wait(me) end)

        receive do
          {:parked, ^pid} -> {pid, ref}
        after
          10_000 -> exit(:process_never_parked)
        end
      end

    result = install(id, desc)

    if parked do
      {pid, ref} = parked
      send(pid, :go)

      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      after
        10_000 -> exit(:parked_process_never_ended)
      end
    end

    result
  end

  # An install whose compile is held once the package's plugin module is made, until the
  # process of the version before has answered and `meanwhile` is done. The reply says
  # whether it compiled that far, and of a process that ran before what it answered
  # meanwhile and whether it lives on; one that does not must have been stopped, not have
  # crashed.
  def install_watched(id, desc, meanwhile) do
    old = Process.whereis(plugin_module(id))
    monitor = old && Process.monitor(old)
    gate = open_gate(id)
    put_package(id, desc)
    rescan = rescan_task()

    {compiled, answer, tasks} =
      receive do
        {:compiling, ^gate} ->
          answer = old && answer(old, id)
          tasks = if old, do: meanwhile(meanwhile, id), else: []
          send(gate, :go)
          {true, answer, tasks}

        {ref, _reply} when ref == rescan.ref ->
          Process.demonitor(ref, [:flush])
          {false, nil, []}
      end

    if compiled, do: Task.await(rescan, :infinity)
    for %Task{} = task <- tasks, do: Task.await(task, :infinity)

    for ref <- tasks, is_reference(ref) do
      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      end
    end

    observed = observe()
    close_gate(id, gate)

    {{:watched, %{compiled: compiled, old: old && {answer, lives_on(old, monitor)}}}, observed}
  end

  defp lives_on(old, monitor) do
    receive do
      {:DOWN, ^monitor, _, _, :shutdown} -> false
      {:DOWN, ^monitor, _, _, reason} -> {:crashed, reason}
    after
      0 ->
        Process.demonitor(monitor, [:flush])
        Process.alive?(old)
    end
  end

  # The version and settings the process at `old` answers with; the plugin's calls answer
  # through the host the same meanwhile.
  defp answer(old, id) do
    {version, settings} = GenServer.call(old, :state)

    case Plugins.handle("call", %{"id" => id, "method" => "about"}) do
      {:ok, %{"version" => ^version, "worker" => ^settings}} -> {version, settings}
      other -> {:served, other}
    end
  catch
    :exit, reason -> {:exit, reason}
  end

  # What is to be waited for once the compile goes on.
  defp meanwhile(:nothing, _id), do: []

  defp meanwhile({:install, desc}, id) do
    put_package(id, desc)
    [rescan_task()]
  end

  defp meanwhile(:disable, id) do
    Plugins.handle("disable", %{"id" => id})
    []
  end

  # The compile the host began outlives it, to no effect.
  defp meanwhile(:kill_plugins, _id) do
    compiles = for pid <- Task.Supervisor.children(Plugins.Shapes), do: Process.monitor(pid)
    kill_host()
    compiles
  end

  # A host that stops answers nobody.
  defp rescan_task do
    Task.async(fn ->
      try do
        Plugins.handle("rescan", %{})
      catch
        :exit, _ -> :stopped
      end
    end)
  end

  # Where the package `id` stops as it compiles (`Packages.gate/2`), in whichever VM: the
  # first compile until it is sent `:go`, those after it not at all.
  defp open_gate(id) do
    me = self()

    gate =
      spawn_link(fn ->
        {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
        {:ok, port} = :inet.port(listener)
        send(me, {:gate, self(), port})
        {:ok, socket} = :gen_tcp.accept(listener)
        send(me, {:compiling, self()})

        receive do
          :go -> :ok = :gen_tcp.send(socket, "go")
        end

        pass(listener)
      end)

    receive do
      {:gate, ^gate, port} -> File.write!(gate_file(id), "#{port}")
    end

    gate
  end

  defp pass(listener) do
    {:ok, socket} = :gen_tcp.accept(listener)
    :ok = :gen_tcp.send(socket, "go")
    pass(listener)
  end

  defp close_gate(id, gate) do
    File.rm!(gate_file(id))
    Process.unlink(gate)
    Process.exit(gate, :kill)
  end

  defp gate_file(id) do
    {marks, _seen} = Process.get({__MODULE__, :marks})
    Packages.gate_file(id, marks)
  end

  defp put_package(id, desc) do
    {marks, _seen} = Process.get({__MODULE__, :marks})
    Packages.write(Path.join(plugins_dir(), id), id, desc, marks)
  end

  def remove(id) do
    File.rm_rf!(Path.join(plugins_dir(), id))
    {:ok, observe()}
  end

  def rescan, do: {Plugins.handle("rescan", %{}), observe()}

  # The MC never noticed: the settings file check is off in this test.
  def break_settings do
    File.write!(settings_file(), "{ not json")
    {:ok, observe()}
  end

  # Removed, the file is the MC's document again, as the error tells the user.
  def mend_settings do
    File.rm!(settings_file())
    {:ok, observe()}
  end

  def enable(id, nil), do: {Plugins.handle("enable", %{"id" => id}), observe()}

  def enable(id, accepted),
    do: {Plugins.handle("enable", %{"id" => id, "acceptPermissions" => accepted}), observe()}

  def disable(id), do: {Plugins.handle("disable", %{"id" => id}), observe()}

  # Settings' server stops and starts again under its supervisor, its heir left running
  # with the watchers, the host among them.
  def disable_without_settings(id) do
    :ok = Supervisor.terminate_child(HalC2.Settings.Supervisor, HalC2.Settings)
    reply = Plugins.handle("disable", %{"id" => id})
    {:ok, _} = Supervisor.restart_child(HalC2.Settings.Supervisor, HalC2.Settings)
    {reply, observe()}
  end

  def restart_settings do
    :ok = Supervisor.terminate_child(HalC2.Settings.Supervisor, HalC2.Settings)
    {:ok, _} = Supervisor.restart_child(HalC2.Settings.Supervisor, HalC2.Settings)
    {:ok, observe()}
  end

  def hand_disable(id) do
    {:ok, _} =
      HalC2.Settings.update(fn settings ->
        update_in(settings, ["plugins", id], &Map.put(&1, "enabled", false))
      end)

    {:ok, observe()}
  end

  # What a client does: reads the document, changes `plugins.<id>` and writes it back.
  # The reply carries whether the client changed the key it sent.
  def client_write(id, edit) do
    {:ok, %{"settings" => settings, "version" => version}} =
      HalC2.Rpc.handle("hal-c2.readSettings", %{})

    edited = edit_plugins(settings, id, edit)
    changed = Map.has_key?(edited, "plugins") and edited["plugins"] != settings["plugins"]

    reply =
      HalC2.Rpc.handle("hal-c2.writeSettings", %{"settings" => edited, "version" => version})

    {{:client_write, changed, reply}, observe()}
  end

  defp edit_plugins(settings, _id, :drop_all), do: Map.delete(settings, "plugins")

  defp edit_plugins(settings, id, :drop),
    do: Map.update(settings, "plugins", %{}, &Map.delete(&1, id))

  defp edit_plugins(settings, id, edit) do
    plugins = settings["plugins"] || %{}
    entry = plugins[id] || %{}

    entry =
      case edit do
        :enable ->
          Map.put(entry, "enabled", true)

        :disable ->
          Map.put(entry, "enabled", false)

        :grant ->
          Map.put(
            entry,
            "granted",
            Enum.uniq(
              (entry["granted"] || []) ++ ["projects:read", "slack:read", "turns:observe"]
            )
          )

        :settings ->
          Map.put(entry, "settings", %{"count" => 7})
      end

    Map.put(settings, "plugins", Map.put(plugins, id, entry))
  end

  def restart(id), do: {Plugins.handle("restart", %{"id" => id}), observe()}

  def save_settings(id, input) do
    before = Process.whereis(plugin_module(id))
    reply = Plugins.handle("saveSettings", %{"id" => id, "settings" => input})
    now = Process.whereis(plugin_module(id))

    observed =
      Map.merge(observe(), %{worker: {before, now}, worker_settings: running_settings(id)})

    {reply, observed}
  end

  # A one-time take-over of older settings: only what nothing is saved for yet.
  def fill_settings(id, input) do
    before = Process.whereis(plugin_module(id))

    reply =
      Plugins.handle("saveSettings", %{"id" => id, "settings" => input, "fillMissing" => true})

    now = Process.whereis(plugin_module(id))

    observed =
      Map.merge(observe(), %{worker: {before, now}, worker_settings: running_settings(id)})

    {reply, observed}
  end

  # What the plugin's process runs with, if one runs.
  defp running_settings(id) do
    GenServer.call(plugin_module(id), :settings)
  catch
    :exit, _ -> nil
  end

  def call_plugin(id),
    do: {Plugins.handle("call", %{"id" => id, "method" => "about"}), observe()}

  # A call of `swap` without `terminal:operate` from a process held between the host's
  # reply and its dispatch while the package is installed. The host is suspended until
  # the call's request reaches it, so the caller can be suspended before the reply; the
  # rescan is asked after the request, so the host has replied when it is done.
  def install_mid_call(id, desc) do
    host = Process.whereis(Plugins)
    :ok = :sys.suspend(host)
    :erlang.trace(host, true, [:receive])
    me = self()

    caller =
      spawn(fn ->
        send(
          me,
          {:swap_answered, self(), Plugins.handle("call", %{"id" => id, "method" => "swap"}, [])}
        )
      end)

    try do
      receive do
        {:trace, ^host, :receive, {:"$gen_call", {^caller, _}, {:context, ^id, "swap", false}}} ->
          :ok
      after
        10_000 -> exit(:call_never_reached_host)
      end

      true = :erlang.suspend_process(caller)
    after
      :erlang.trace(host, false, [:receive])
      ref = :erlang.trace_delivered(host)

      receive do
        {:trace_delivered, ^host, ^ref} -> flush_traces(host)
      end

      :sys.resume(host, 60_000)
    end

    put_package(id, desc)
    Plugins.handle("rescan", %{})
    true = :erlang.resume_process(caller)

    receive do
      {:swap_answered, ^caller, reply} -> {{:swap, reply}, observe()}
    after
      10_000 -> exit(:call_never_answered)
    end
  end

  defp flush_traces(host) do
    receive do
      {:trace, ^host, _, _} -> flush_traces(host)
    after
      0 -> :ok
    end
  end

  # Asks `HalC2.Plugins.Host.projects/1` naming `named`, from the process of the plugin
  # `caller` (`:own`) or a Task it starts (`:task`), or from this process as the MC.
  # Answers whether it was refused, the plugin the refusal names, the plugins whose
  # denials changed other than that one, and whether that one's denials hold the
  # permission now.
  def host_call(caller, named, via) do
    before = denials()

    reply =
      if caller == :mc,
        do: HalC2.Plugins.Host.projects(named),
        else: GenServer.call(plugin_module(caller), {:host, named, via})

    observed = observe()
    now = denials()

    outcome =
      case reply do
        {:ok, []} ->
          {:allowed, nil, [], nil}

        {:error, message} ->
          [who | _] = String.split(message, " ", parts: 2)
          others = for id <- @ids, id != who, before[id] != now[id], do: id
          {:refused, who, others, Map.has_key?(now, who) and "projects:read" in now[who]}
      end

    {outcome, observed}
  end

  defp denials do
    sync()
    Map.new(GenServer.call(Plugins, :list), &{&1["id"], &1["denied"] || []})
  end

  # A check runs the package's code in a VM of its own: the code loaded and the processes
  # running here are compared before and after. What the code appends to the marks file
  # as it compiles is not undone, and is not the host compiling it, so it is dropped.
  def compile(id) do
    before = Map.new(@code_ids, &{&1, running_code(&1)})
    reply = Plugins.handle("compile", %{"id" => id})
    new_marks()
    now = Map.new(@code_ids, &{&1, running_code(&1)})
    {reply, Map.put(observe(), :running_code, {before, now})}
  end

  defp running_code(id) do
    module = plugin_module(id)
    {:code.is_loaded(module) != false and module.module_info(:md5), Process.whereis(module)}
  end

  def file(id, path), do: {Plugins.handle("file", %{"id" => id, "path" => path}), observe()}

  def subscribe(c, id, topic), do: {ask(c, {:subscribe, id, topic}), observe()}
  def unsubscribe(c, id, topic), do: {ask(c, {:unsubscribe, id, topic}), observe()}

  def publish(id, topic, value) do
    Plugins.publish(id, topic, value)
    {:ok, observe()}
  end

  def inbox(c) do
    sync()
    {ask(c, :inbox), observe()}
  end

  def kill_client(c) do
    clients = Process.get({__MODULE__, :clients})
    pid = clients[c]
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    end

    Process.put({__MODULE__, :clients}, Map.put(clients, c, Client.start()))
    {:ok, observe()}
  end

  # The plugin's process is killed once; its supervisor starts it again.
  def crash(id) do
    worker = Process.whereis(plugin_module(id))
    sup = parent(worker)
    ref = Process.monitor(worker)
    Process.exit(worker, :kill)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    end

    await_restart(plugin_module(id), sup)
    {:ok, Map.put(observe(), :worker_settings, running_settings(id))}
  end

  # A killed worker's `:DOWN` can reach the test before its exit reaches the supervisor,
  # so a supervisor that answers may not have heard of the kill yet: ask until it restarted.
  # The worker's name appears before its start returns and is announced to the host, so a
  # last answer says the restart is over. The deadline only keeps a wrong host from hanging
  # the run.
  defp await_restart(module, sup, deadline \\ deadline()) do
    if past?(deadline), do: raise("the plugin's supervisor never restarted its worker")
    :sys.get_state(sup, 60_000)

    if Process.whereis(module),
      do: :sys.get_state(sup, 60_000),
      else: await_restart(module, sup, deadline)
  end

  defp deadline, do: System.monotonic_time(:millisecond) + 60_000
  defp past?(deadline), do: System.monotonic_time(:millisecond) > deadline

  # A worker announced in the form a host from before an update in place took, queued
  # across the update, crashes.
  def stale_worker(id) do
    worker = spawn(fn -> receive do: (:never -> :ok) end)
    ref = Process.monitor(worker)
    GenServer.cast(Plugins, {:worker, id, worker})
    :sys.get_state(Plugins)
    Process.exit(worker, :boom)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    end

    {:ok, observe()}
  end

  # The host updated in place by a release upgrade from a version without the table of
  # `threadsStay` declarations: `init/1` does not run again, so the table is not there
  # until `code_change/3` makes it. Every later step then needs the host to have kept
  # working; the reply says whether the host, not yet resumed, has the table and the
  # declarations read as before the upgrade. The plugins' own supervisors are suspended meanwhile, as an upgrade that changes them holds them. The host asks only
  # a provider's supervisor and this model has no providers, so a host that waits on one
  # is caught by `HalC2.Upgrade.CodeChangeTest`, not here.
  def update_in_place do
    before = stays()

    :sys.replace_state(Plugins, fn state ->
      :ets.delete(HalC2.Plugins.Stays)
      state
    end)

    held = for {_, %{sup: sup}} <- :sys.get_state(Plugins).plugins, sup != nil, do: sup

    # Resumed whatever happens, so a step that fails here is the one reported.
    kept =
      try do
        Enum.each(held, &:sys.suspend/1)
        :ok = :sys.suspend(Plugins)
        :ok = :sys.change_code(Plugins, Plugins, "before", [], 4_000)
        :ets.whereis(HalC2.Plugins.Stays) != :undefined and stays() == before
      after
        Enum.each(held, &:sys.resume(&1, 60_000))
        :sys.resume(Plugins, 60_000)
      end

    {{:stays_kept, kept}, observe()}
  end

  # A scan while `id`'s manifest cannot be read, as when an install replaces the package
  # under it; readable again afterwards.
  # An install the scan cannot copy, as when the cache is briefly full or unwritable;
  # it takes copies again afterwards.
  def install_uncopied(id, desc) do
    put_package(id, desc)
    copies = Path.join(HalC2.Paths.cache_dir(), "plugin-packages")
    File.mkdir_p!(copies)
    dirs = [copies | Path.wildcard(Path.join(copies, "*"))]
    Enum.each(dirs, &File.chmod!(&1, 0o500))

    try do
      Plugins.handle("rescan", %{})
    after
      Enum.each(dirs, &File.chmod!(&1, 0o755))
    end

    {:ok, observe()}
  end

  def unreadable_scan(id) do
    manifest = Path.join([plugins_dir(), id, "plugin.json"])
    File.chmod!(manifest, 0o000)

    try do
      Plugins.handle("rescan", %{})
    after
      File.chmod!(manifest, 0o644)
    end

    {:ok, observe()}
  end

  # The plugin's process is killed until its supervisor gives up.
  def crash_hard(id) do
    sup = parent(Process.whereis(plugin_module(id)))
    ref = Process.monitor(sup)
    kill_until_down(plugin_module(id), sup, ref, deadline())
    {:ok, observe()}
  end

  # With no worker to kill, the supervisor has yet to hear of the last kill
  # (`await_restart/3`), and it either restarts the worker or gives up. The deadline only
  # keeps a wrong host from hanging the run.
  defp kill_until_down(module, sup, sup_ref, deadline) do
    if past?(deadline), do: raise("the plugin's supervisor never gave up")

    if worker = Process.whereis(module) do
      ref = Process.monitor(worker)
      Process.exit(worker, :kill)

      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      end
    end

    try do
      :sys.get_state(sup)
    catch
      :exit, _ -> :ok
    end

    receive do
      {:DOWN, ^sup_ref, _, _, _} -> :ok
    after
      0 -> kill_until_down(module, sup, sup_ref, deadline)
    end
  end

  # The host stops and starts again under its supervisor, its heir left running. A
  # stop, not a kill: kills would count toward the supervisor's restart limit. The
  # plugins' runs outlive the host, and the new one stops them as it starts. The reply
  # says whether what the scan found read the same while the host was down.
  def kill_plugins do
    before = scanned()
    down = kill_host()
    {{:scanned_kept, down == before}, observe()}
  end

  # The application's supervisor starts the host's again, heir and runs with it.
  def restart_supervisor do
    HalC2.Prop.stop_service(Plugins)
    HalC2.Prop.start_service(Plugins)
    {:ok, observe()}
  end

  # What the host's last scan found, as read while it is down.
  defp kill_host do
    :ok = Supervisor.terminate_child(HalC2.Plugins.Supervisor, Plugins)
    down = scanned()
    {:ok, _} = Supervisor.restart_child(HalC2.Plugins.Supervisor, Plugins)
    down
  end

  defp scanned,
    do: {stays(), Plugins.node_types(), Plugins.shipped_flows()}

  defp stays, do: Map.new(@ids, &{&1, Plugins.threads_stay?(&1)})

  def listen(id, version) do
    put_package(id, {:ok, version, ["slack:read"]})
    Plugins.handle("rescan", %{})
    {Plugins.handle("enable", %{"id" => id, "acceptPermissions" => ["slack:read"]}), observe()}
  end

  def hook(id, version) do
    put_package(id, {:ok, version, @hooks})
    Plugins.handle("rescan", %{})
    {Plugins.handle("enable", %{"id" => id, "acceptPermissions" => @hooks}), observe()}
  end

  # A turn's event handed to the plugins that hear turns; each has heard it once its
  # feed answers. The reply is who heard it.
  def observe_turn(n) do
    :ok = Plugins.observe(%{"type" => "turn.started", "n" => n})

    for {pid, _} <- HalC2.Plugins.Feed.lookup(:observe) do
      try do
        :sys.get_state(pid)
      catch
        :exit, _ -> :gone
      end
    end

    {heard_turn(n, []), observe()}
  end

  defp heard_turn(n, ids) do
    receive do
      {:prop_observed, id, ^n, mode} -> heard_turn(n, [{id, mode} | ids])
    after
      0 -> Enum.sort(ids)
    end
  end

  # What the plugins that shape runs add to a new conversation, without their order.
  def shape, do: {shaped(), observe()}

  defp shaped do
    case Plugins.shape_run(%{"threadId" => "prop"}) do
      nil ->
        nil

      %{"context" => context, "deniedTools" => denied, "plugins" => plugins} ->
        %{
          contexts: context |> String.split("\n\n") |> Enum.sort(),
          denied: Enum.sort(denied),
          plugins: Enum.sort(plugins)
        }
    end
  end

  # A shape asked from a process that does not trap exits while plugin `id` fails `how`
  # as it answers. The reply is what the others added, or how the asker died.
  def shape_failing(id, how) do
    Application.put_env(:hal_c2, Packages.failing(), {id, how})
    probe = self()
    {asker, ref} = spawn_monitor(fn -> send(probe, {:shaped, self(), shaped()}) end)

    reply =
      receive do
        {:shaped, ^asker, reply} -> reply
        {:DOWN, ^ref, _, _, reason} -> {:asker_died, reason}
      end

    Process.demonitor(ref, [:flush])
    Application.delete_env(:hal_c2, Packages.failing())
    {reply, observe()}
  end

  # A shape asked from a process that does not trap exits while the supervisor the
  # plugins' shapes run under is down, as it is while it restarts.
  def shape_restarting do
    :ok = Supervisor.terminate_child(HalC2.Plugins.Supervisor, HalC2.Plugins.Shapes)
    probe = self()
    {asker, ref} = spawn_monitor(fn -> send(probe, {:shaped, self(), shaped()}) end)

    reply =
      receive do
        {:shaped, ^asker, reply} -> reply
        {:DOWN, ^ref, _, _, reason} -> {:asker_died, reason}
      end

    Process.demonitor(ref, [:flush])
    {:ok, _} = Supervisor.restart_child(HalC2.Plugins.Supervisor, HalC2.Plugins.Shapes)
    {reply, observe()}
  end

  # The process plugin `id` hears turns in is killed; its supervisor starts it again.
  def kill_feed(id) do
    [{feed, _}] = Registry.lookup(HalC2.Plugins.Hooks, {:observe, id})
    sup = parent(feed)
    ref = Process.monitor(feed)
    Process.exit(feed, :kill)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    end

    await_feed(id, feed, sup)
    {:ok, observe()}
  end

  # As `await_restart/3`: asked until the feed that registers is a new one.
  defp await_feed(id, old, sup, deadline \\ deadline()) do
    if past?(deadline), do: raise("the plugin's supervisor never restarted its feed")
    :sys.get_state(sup, 60_000)

    case Registry.lookup(HalC2.Plugins.Hooks, {:observe, id}) do
      [{feed, _}] when feed != old -> :ok
      _ -> await_feed(id, old, sup, deadline)
    end
  end

  # Event `n` is handed on, after the ones before it, as the Slack courier hands them.
  def deliver(n) do
    previous = Process.get({__MODULE__, :previous})
    handed = Plugins.slack_event(%{"type" => "slack.status", "n" => n}, previous)
    Process.put({__MODULE__, :previous}, handed)
    tasks = for {id, pid} <- handed, previous[id] != pid, do: {{id, n}, pid}
    Process.put({__MODULE__, :tasks}, Process.get({__MODULE__, :tasks}) ++ tasks)
    {:ok, observe()}
  end

  # Waits for plugin `id` to hear event `n`, lets it finish, and waits until it has. The
  # bound only keeps a wrong host from hanging the run.
  def release(id, n) do
    reply =
      case List.keyfind(Process.get({__MODULE__, :tasks}), {id, n}, 0) do
        nil ->
          :never_handed

        {_, pid} ->
          ref = Process.monitor(pid)

          receive do
            {:prop_heard, ^id, heard, ^pid} ->
              send(pid, :go)

              receive do
                {:DOWN, ^ref, _, _, _} -> {:heard, heard}
              end

            {:DOWN, ^ref, _, _, reason} ->
              {:gone, reason}
          after
            10_000 -> :not_heard
          end
      end

    {reply, observe()}
  end

  defp parent(worker) do
    {:dictionary, dictionary} = Process.info(worker, :dictionary)
    hd(dictionary[:"$ancestors"])
  end

  defp ask(c, message) do
    pid = Process.get({__MODULE__, :clients})[c]
    ref = Process.monitor(pid)
    send(pid, {message, self(), ref})

    receive do
      {^ref, reply} ->
        Process.demonitor(ref, [:flush])
        reply

      {:DOWN, ^ref, _, _, reason} ->
        {:client_died, reason}
    end
  end

  # Casts the host was sent before this are handled; twice, for what its own
  # handling of them sent it (a started worker reports itself).
  defp sync do
    :sys.get_state(Plugins)
    :sys.get_state(Plugins)
    :ok
  end

  defp observe do
    sync()

    %{
      list: Plugins |> GenServer.call(:list) |> Enum.map(&project/1),
      config: Map.new(@ids, &{&1, observed_config(&1)}),
      code: Map.new(@code_ids, &{&1, code(&1)}),
      marks: new_marks(),
      monitors: observed_monitors(),
      waiting: waiting(),
      hooks: hooks()
    }
  end

  defp project(entry) do
    %{
      "id" => entry["id"],
      "version" => entry["version"],
      "enabled" => entry["enabled"],
      "status" => entry["status"],
      "error" => entry["error"] != nil,
      "reloadError" => entry["reloadError"] != nil,
      "permissions" => for(p <- entry["permissions"], do: {p["id"], p["granted"]}),
      "settings" => entry["settings"],
      "settingsRevision" => entry["settingsRevision"],
      "restarts" => entry["restarts"],
      "compileCheck" => entry["compileCheck"] && entry["compileCheck"]["ok"],
      "kinds" => if(entry["status"] == "running", do: Enum.sort(entry["kinds"]))
    }
  end

  defp observed_config(id) do
    c = get_in(HalC2.Settings.settings(), ["plugins", id]) || %{}

    secret =
      case File.read(secret_path(id)) do
        {:ok, value} -> value
        {:error, _} -> nil
      end

    %{
      enabled: c["enabled"],
      granted: c["granted"] || [],
      stored: c["settings"] || %{},
      secret: secret,
      revision: c["settingsRevision"] || 0
    }
  end

  defp secret_path(id) do
    name = Base.url_encode64("#{id}/token", padding: false)
    Path.join([HalC2.Paths.data_dir(), "secrets", "plugin-#{name}.bin"])
  end

  defp code(id) do
    module = plugin_module(id)

    %{
      loaded: if(:code.is_loaded(module), do: module.version()),
      worker: Process.whereis(module) != nil,
      extras:
        Enum.any?(
          [Module.concat(module, Extra), Module.concat(module, Broken)],
          &(:code.is_loaded(&1) != false)
        )
    }
  end

  defp new_marks do
    {path, seen} = Process.get({__MODULE__, :marks})

    case File.read(path) do
      {:ok, text} ->
        Process.put({__MODULE__, :marks}, {path, byte_size(text)})

        text
        |> binary_part(seen, byte_size(text) - seen)
        |> String.split("\n", trim: true)
        |> Enum.map(&List.to_tuple(String.split(&1, " ")))

      {:error, _} ->
        []
    end
  end

  # The events handed on whose processes still run: queued, or being heard.
  defp waiting do
    for({key, pid} <- Process.get({__MODULE__, :tasks}), Process.alive?(pid), do: key)
    |> Enum.sort()
  end

  # The hooks of live feeds: a stopped feed's entry may outlive it until the registry
  # hears of its exit, and is never handed anything.
  defp hooks do
    HalC2.Plugins.Hooks
    |> Registry.select([{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.filter(fn {_key, pid} -> Process.alive?(pid) end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  rescue
    ArgumentError -> []
  end

  defp observed_monitors do
    {:monitors, monitors} = Process.info(Process.whereis(Plugins), :monitors)
    length(monitors)
  end

  defp plugins_dir, do: Path.join(HalC2.Paths.data_dir(), "plugins")
  defp settings_file, do: Path.join(HalC2.Paths.config_dir(), "settings.json")
  defp plugin_module(id), do: Packages.plugin_module(id)

  defmodule Client do
    @moduledoc false
    # A stand-in for a client socket following plugin topics: subscribes from its own
    # process, as a socket does, and keeps what it was sent until asked.

    def start, do: spawn(fn -> loop([]) end)

    defp loop(inbox) do
      receive do
        {:hal_c2_plugin_topic, _node, id, topic, value} ->
          loop(inbox ++ [{id, topic, value}])

        {{:subscribe, id, topic}, from, ref} ->
          send(from, {ref, HalC2.Plugins.subscribe_topic(self(), id, topic)})
          loop(inbox)

        {{:unsubscribe, id, topic}, from, ref} ->
          HalC2.Plugins.unsubscribe_topic(self(), id, topic)
          send(from, {ref, :ok})
          loop(inbox)

        {:inbox, from, ref} ->
          send(from, {ref, inbox})
          loop([])
      end
    end
  end

  defmodule Packages do
    @moduledoc false
    # Writes the package `{variant, version, permissions}` to a directory, replacing
    # what it held. Every package has a page, an icon, a link to one of its files and a
    # link that leads out of it. Its plugin module writes `<id> <version>` to the marks
    # file when it compiles and answers `about` with its version and settings.

    @settings [
      %{"key" => "count", "label" => "Count", "type" => "number", "default" => 1},
      %{
        "key" => "mode",
        "label" => "Mode",
        "type" => "choice",
        "default" => "a",
        "options" => [
          %{"value" => "a", "label" => "A"},
          %{"value" => "b", "label" => "B"},
          %{"value" => "c", "label" => "C", "disabled" => true}
        ]
      },
      %{"key" => "token", "label" => "Token", "type" => "secret"},
      %{"key" => "tags", "label" => "Tags", "type" => "list", "default" => []}
    ]

    def plugin_module(id), do: Module.concat(HalC2PropPlugin, Macro.camelize(id))
    def probe, do: HalC2.PluginsPropTest.Probe

    @doc "The app env key naming the plugin that fails as it is asked to shape, and how."
    def failing, do: :prop_shape_fails

    # Where a plugin's `handle_event` waits to be released, by a tail call: a process
    # waiting in the plugin's own code keeps that code in use, and the host stops it when
    # it loads over that code (`install_busy/2` covers that), which would end the held
    # event the model keeps.
    def hold do
      receive do
        :go -> :ok
      end
    end

    def main(id, version), do: "#{id} #{version} main"
    def icon(id, version), do: "<svg>#{id} #{version}</svg>"
    # A part in Ljós's API (`.ljos`) or its TypeScript (`.lts`, `.ts`), with a
    # character no ASCII guess would keep.
    def part(id, version, ext), do: "// Ljós #{id} #{version} #{ext}"

    def write(dir, id, {variant, version, permissions}, marks) do
      File.rm_rf!(dir)
      File.mkdir_p!(Path.join(dir, "ui"))
      File.write!(Path.join(dir, "plugin.json"), manifest(id, variant, version, permissions))
      File.write!(Path.join(dir, "ui/main.qml"), main(id, version))
      File.write!(Path.join(dir, "icon.svg"), icon(id, version))

      for name <- ~w(Side.ljos side.lts side.ts),
          do: File.write!(Path.join([dir, "ui", name]), part(id, version, Path.extname(name)))

      File.ln_s!("ui/main.qml", Path.join(dir, "inner.txt"))
      File.ln_s!("../../outside.txt", Path.join(dir, "link.txt"))

      for {name, source} <- sources(id, variant, version, marks) do
        File.mkdir_p!(Path.join(dir, "mc"))
        File.write!(Path.join([dir, "mc", name]), source)
      end

      :ok
    end

    defp manifest(id, variant, version, permissions) do
      base = %{
        "id" => id,
        "name" => "Prop #{id}",
        "version" => version,
        "description" => "A package the property installs.",
        "apiVersion" => 1,
        "icon" => "icon.svg",
        "permissions" =>
          for(p <- permissions, do: %{"id" => p, "reason" => "The property asks."}),
        "settings" => @settings,
        # Version 2 needs the shell's scope for `swap` (`install_mid_call/2`).
        "execCalls" => if(version == "2", do: ["swap"], else: []),
        # Version 1 keeps its threads on the machine, also while the disk holds a version
        # 2 that is not loaded (`update_in_place/0`).
        "threadsStay" => version == "1",
        "contributes" => %{
          "pages" => [%{"id" => "main", "title" => "Main", "qml" => "ui/main.qml"}]
        }
      }

      case variant do
        :bad_json ->
          "{not json #{version}"

        :wrong_shape ->
          JSON.encode!(%{base | "icon" => 7})

        :escape ->
          JSON.encode!(%{base | "icon" => "../outside.svg"})

        :bad_default ->
          JSON.encode!(%{base | "settings" => [bad_count() | tl(@settings)]})

        :id_mismatch ->
          JSON.encode!(%{base | "id" => if(id == "alpha", do: "beta", else: "alpha")})

        _ ->
          JSON.encode!(base)
      end
    end

    defp bad_count,
      do: %{"key" => "count", "label" => "Count", "type" => "number", "default" => "x"}

    defp sources(_id, :ui, _version, _marks), do: []

    defp sources(id, :compile_error, _version, _marks),
      do: [{"a.ex", broken(plugin_module(id))}]

    # Its module body throws as it compiles: a package that does not load, and
    # the host lives to say so (hal-c2/hal-c2#656).
    defp sources(id, :throws, _version, marks),
      do: [{"a.ex", gate(id, marks) <> throwing(plugin_module(id))}]

    defp sources(id, :two_modules, version, marks),
      do: [{"a.ex", plugin(id, version, marks) <> extra(Module.concat(plugin_module(id), Extra))}]

    defp sources(id, :second_broken, version, marks),
      do: [
        {"a.ex", plugin(id, version, marks)},
        {"b.ex", broken(Module.concat(plugin_module(id), Broken))}
      ]

    # A plugin of two kinds declares the callbacks they share once (`HalC2.Plugins.Kind`).
    defp sources(id, :two_kinds, version, marks) do
      source =
        String.replace(
          plugin(id, version, marks),
          "  @behaviour HalC2.Plugins.Extension\n",
          """
            @behaviour HalC2.Plugins.Kind
            @behaviour HalC2.Plugins.SpeechBackend.Own
            @behaviour HalC2.Plugins.Extension.Own

            def transcribe(_recording, _settings), do: {:error, "no speech here"}
          """
        )

      [{"a.ex", source}]
    end

    defp sources(id, _variant, version, marks), do: [{"a.ex", plugin(id, version, marks)}]

    def gate_file(id, marks), do: "#{marks}.#{id}"

    # Waits as it compiles while `install_watched/3` holds it: the modules before it in
    # its file are made, and loaded in the VM that compiles.
    defp gate(id, marks) do
      """
      with {:ok, port} <- File.read(#{inspect(gate_file(id, marks))}) do
        {:ok, socket} =
          :gen_tcp.connect({127, 0, 0, 1}, String.to_integer(port), [:binary, active: false])

        {:ok, "go"} = :gen_tcp.recv(socket, 2)
      end

      """
    end

    # Version 2's process holds its settings in another shape than version 1's, and
    # neither takes the other's.
    defp plugin(id, version, marks) do
      {state, held} =
        if version == "2",
          do: {"{:two, settings}", "{:two, settings} = state"},
          else: {"settings", "%{} = settings = state"}

      """
      defmodule #{inspect(plugin_module(id))} do
        @moduledoc false
        @behaviour HalC2.Plugins.Extension
        use GenServer

        File.write!(#{inspect(marks)}, #{inspect("#{id} #{version}\n")}, [:append])

        def version, do: #{inspect(version)}

        # Parks the caller in this version's own code, which keeps it from being purged.
        def wait(parent) do
          send(parent, {:parked, self()})

          receive do
            :go -> :ok
          end

          :ok
        end

        def start_link(settings), do: GenServer.start_link(__MODULE__, settings, name: __MODULE__)

        def init(settings), do: {:ok, #{state}}

        def handle_call(:settings, _from, #{held}), do: {:reply, settings, state}
        def handle_call(:state, _from, #{held}), do: {:reply, {version(), settings}, state}
        def handle_call({:settings, settings}, _from, _old), do: {:reply, :ok, #{state}}

        def handle_call({:host, as, :own}, _from, state),
          do: {:reply, HalC2.Plugins.Host.projects(as), state}

        def handle_call({:host, as, :task}, _from, state),
          do: {:reply, Task.await(Task.async(fn -> HalC2.Plugins.Host.projects(as) end)), state}

        #{if version == "2", do: "def settings_changed(pid, settings, _old), do: GenServer.call(pid, {:settings, settings})"}

        def validate_settings(%{"count" => count}) when is_number(count) and count > 100,
          do: {:error, "count is at most 100"}

        def validate_settings(_settings), do: :ok

        def call("about", _input, context) do
          {:ok,
           %{
             "version" => #{inspect(version)},
             "settings" => context.settings,
             "worker" => GenServer.call(__MODULE__, :settings)
           }}
        end

        def call("swap", _input, _context), do: {:ok, "swap " <> version()}

        def call(method, _input, _context), do: {:error, "no method " <> method}

        def observe(event, context),
          do: send(#{inspect(probe())}, {:prop_observed, context.id, event["n"], context.settings["mode"]})

        #{if version == "2", do: shape_run()}

        def handle_event(event, context) do
          send(#{inspect(probe())}, {:prop_heard, context.id, event["n"], self()})
          #{inspect(__MODULE__)}.hold()
        end
      end

      #{gate(id, marks)}
      """
    end

    defp shape_run do
      """
      def shape_run(_run, context) do
        case Application.get_env(:hal_c2, #{inspect(failing())}) do
          {id, how} when id == context.id -> fail(how)
          _ -> %{"context" => context.id <> " " <> context.settings["mode"], "deniedTools" => [context.id <> "-tool", "shared"]}
        end
      end

      defp fail(:raise), do: raise("shaping failed")
      defp fail(:not_json), do: %{"context" => self()}

      defp fail(:linked_exit) do
        spawn_link(fn -> exit(:shaping_failed) end)

        receive do
          :never -> %{}
        end
      end
      """
    end

    defp extra(module) do
      """
      defmodule #{inspect(module)} do
        @moduledoc false
        @behaviour HalC2.Plugins.Extension
        def call(_method, _input, _context), do: {:ok, nil}
      end
      """
    end

    defp broken(module) do
      """
      defmodule #{inspect(module)} do
        def broken(, do: :x
      end
      """
    end

    defp throwing(module) do
      """
      defmodule #{inspect(module)} do
        throw(:not_today)
      end
      """
    end
  end
end
