defmodule HalC2.PluginMigrationPropTest do
  @moduledoc """
  The laws of `HalC2.Plugins.Migration`, the pure rule that takes a core
  feature's settings over into a bundled plugin's on the first MC start that
  has it: it runs once, the old keys leave the document, the moved values
  land without overwriting the plugin's own, it is turned on only when a key
  that names use was in use — or the feature's data is in the store's meta,
  for a feature that kept no settings (`from_store_meta`, passed here as the
  generated `meta_used?`) — recorded off only when no such use was there and
  a key says the user turned the feature off (`false`), and left with no
  recorded choice otherwise (and a choice the user had already made always
  wins), and it grants exactly the declared permissions the plugin asks for.
  Eligibility is computed from the input alone, never from what the
  migration returned. The host's
  scan applying it is covered by `test/hal_c2/plugins_bundled_test.exs` and
  `features/plugins/bundled-packages.feature`, and a scan whose save of it is
  refused by `HalC2.PluginMigrationHeldPropTest` below.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Plugins.Migration

  @id "clock"
  @keys ~w(a b c)
  @targets ~w(t1 t2)
  @perms ~w(p1 p2)

  defp value, do: oneof([nil, false, true, "", "x", 0, []])

  defp subset(pool) do
    let(
      flags <- vector(length(pool), boolean()),
      do: for({item, true} <- Enum.zip(pool, flags), do: item)
    )
  end

  defp document do
    let {top, enabled, granted, own, migrated, other} <-
          {list({elements(@keys ++ ["keep"]), value()}), oneof([:absent, true, false]),
           subset(@perms), list({elements(@targets), value()}), oneof([:absent, true]),
           list({elements(~w(x y)), value()})} do
      config =
        %{"granted" => granted, "settings" => Map.new(own)}
        |> put("enabled", enabled)
        |> put("migrated", migrated)

      Map.merge(Map.new(top), %{
        "plugins" => %{@id => config, "other" => %{"settings" => Map.new(other)}}
      })
    end
  end

  defp put(map, _key, :absent), do: map
  defp put(map, key, value), do: Map.put(map, key, value)

  defp migration do
    # Targets are distinct, as the manifest's check holds them.
    move =
      let pairs <- list({elements(@keys), elements(@targets)}) do
        pairs |> Enum.uniq_by(fn {_key, to} -> to end) |> Map.new()
      end

    let {from, move, grant, asked} <-
          {subset(@keys), move, subset(@perms), subset(@perms)} do
      {%{from_settings_keys: from, move_settings: move, grant_permissions: grant}, asked}
    end
  end

  defp in_use?(doc, from),
    do: Enum.any?(from, &(doc[&1] not in [nil, false, "", [], %{}]))

  # Turned off, as distinct from never configured: a `from` key set to
  # `false`, with none of them in use.
  defp turned_off?(doc, from),
    do: not in_use?(doc, from) and Enum.any?(from, &(doc[&1] == false))

  defp old_keys(migration),
    do: Enum.uniq(migration.from_settings_keys ++ Map.keys(migration.move_settings))

  property "a migration runs once, moves and drops the old keys, and grants no more than declared",
    numtests: HalC2.Prop.numtests(200) do
    forall {doc, {migration, asked}, meta_used?} <- {document(), migration(), boolean()} do
      {result, next} = Migration.apply(doc, @id, migration, asked, meta_used?)
      {again, same} = Migration.apply(next, @id, migration, asked, meta_used?)

      old = old_keys(migration)
      present = Enum.filter(old, &(Map.has_key?(doc, &1) and doc[&1] != nil))

      # Eligibility from the input alone: an old key present, or the
      # feature's meta, and not already migrated. Every assertion below uses
      # this, so a migration that always no-ops (or always runs) fails here.
      ran =
        (present != [] or meta_used?) and get_in(doc, ["plugins", @id, "migrated"]) != true

      result_ok = if ran, do: result == :migrated, else: result == :noop

      used? = meta_used? or in_use?(doc, migration.from_settings_keys)

      moved_ok =
        Enum.all?(migration.move_settings, fn {key, to} ->
          own = get_in(doc, ["plugins", @id, "settings"]) || %{}
          expected = if Map.has_key?(own, to), do: own[to], else: doc[key]
          not ran or expected == nil or get_in(next, ["plugins", @id, "settings", to]) == expected
        end)

      granted = get_in(next, ["plugins", @id, "granted"]) || []
      before = get_in(doc, ["plugins", @id, "granted"]) || []

      # Exactly the prior grants, plus (only for a used feature, the
      # meta-only path included) the declared permissions the plugin asks
      # for: no more, and no fewer.
      expected_granted =
        if ran and used? do
          MapSet.union(
            MapSet.new(before),
            MapSet.intersection(MapSet.new(migration.grant_permissions), MapSet.new(asked))
          )
        else
          MapSet.new(before)
        end

      grant_ok = MapSet.new(granted) == expected_granted

      prior_choice = get_in(doc, ["plugins", @id, "enabled"])

      expected_enabled =
        cond do
          prior_choice != nil -> prior_choice
          ran and used? -> true
          ran and turned_off?(doc, migration.from_settings_keys) -> false
          true -> nil
        end

      enabled_ok = get_in(next, ["plugins", @id, "enabled"]) == expected_enabled

      (result_ok and again == :noop and same == next and
         (not ran or Enum.all?(old, &(not Map.has_key?(next, &1)))) and
         (not ran or get_in(next, ["plugins", @id, "migrated"]) == true) and
         (result != :noop or next == doc) and
         next["keep"] == doc["keep"] and
         get_in(next, ["plugins", "other"]) == get_in(doc, ["plugins", "other"]) and
         moved_ok and grant_ok and enabled_ok)
      |> when_fail(
        IO.puts("""
        document: #{inspect(doc)}
        migration: #{inspect(migration)} asked: #{inspect(asked)} meta_used?: #{inspect(meta_used?)}
        result: #{inspect(result)} next: #{inspect(next)}
        """)
      )
    end
  end

  # An old key may name a setting nested in a map, written with dots
  # (`observability.otlpTracesUrl`): the same laws over the value at that path.
  @nested ~w(otlpTracesUrl otlpMetricsUrl otlpLogsUrl)
  @dotted %{
    from_settings_keys: Enum.map(@nested, &"observability.#{&1}"),
    move_settings: Map.new(@nested, &{"observability.#{&1}", &1}),
    grant_permissions: ["p1"]
  }

  defp nested_document do
    let {leaves, extra, own, keep} <-
          {list({elements(@nested), value()}), oneof([:absent, {"unrelated", "stays"}]),
           list({elements(@nested), value()}), value()} do
      observability =
        Map.new(leaves)
        |> then(fn map ->
          if extra == :absent, do: map, else: Map.put(map, "unrelated", "stays")
        end)

      %{
        "observability" => observability,
        "keep" => keep,
        "plugins" => %{@id => %{"granted" => [], "settings" => Map.new(own)}}
      }
    end
  end

  property "a dotted migration moves the nested values and prunes only what it empties",
    numtests: HalC2.Prop.numtests(200) do
    forall doc <- nested_document() do
      {result, next} = Migration.apply(doc, @id, @dotted, ["p1", "p2"])
      {again, same} = Migration.apply(next, @id, @dotted, ["p1", "p2"])

      leaves = doc["observability"] || %{}
      own = get_in(doc, ["plugins", @id, "settings"]) || %{}
      present = Enum.filter(@nested, &(leaves[&1] != nil))
      ran = result == :migrated and present != []
      used = Enum.any?(@nested, &(leaves[&1] not in [nil, false, "", [], %{}]))
      turned_off = not used and Enum.any?(@nested, &(leaves[&1] == false))

      expected_enabled =
        cond do
          ran and used -> true
          ran and turned_off -> false
          true -> nil
        end

      moved_ok =
        Enum.all?(@nested, fn field ->
          expected = if Map.has_key?(own, field), do: own[field], else: leaves[field]

          not ran or expected == nil or
            get_in(next, ["plugins", @id, "settings", field]) == expected
        end)

      left_ok =
        not ran or
          case next["observability"] do
            nil -> not Map.has_key?(leaves, "unrelated")
            rest -> rest == %{"unrelated" => "stays"}
          end

      (result in [:migrated, :noop] and again == :noop and same == next and
         (result != :noop or next == doc) and next["keep"] == doc["keep"] and
         moved_ok and left_ok and
         get_in(next, ["plugins", @id, "enabled"]) == expected_enabled and
         (get_in(next, ["plugins", @id, "granted"]) || []) ==
           if(ran and used, do: ["p1"], else: []))
      |> when_fail(
        IO.puts("""
        document: #{inspect(doc)}
        result: #{inspect(result)} next: #{inspect(next)}
        """)
      )
    end
  end
end

defmodule HalC2.PluginMigrationHeldPropTest do
  @moduledoc """
  The host's scan of one default-on bundled package whose migration takes
  over a core feature (`clockEnabled`), against a model of whether that
  migration has been saved: while a scan's save of it is refused (the
  document the MC holds still reads, but settings.json under it is broken,
  as in the regression in `test/hal_c2/plugins_bundled_test.exs`), the
  package is held and never runs on its own default, and the old key and
  the choice the migration would record stay as they were. Once a later
  scan saves it, the migrated choice decides: a feature that was in use
  runs, one the user had turned off stays off. With no old key there is
  nothing to save, so nothing is held and the default runs it. Breaking or
  mending the file alone changes nothing until a scan (a rescan, or the
  host starting again) tries the save again.

  A case may instead begin with settings the MC cannot read at all
  (`HalC2.Settings` started over a broken file, so its document says
  nothing about what the file holds): whether the migration would record
  off is then unknown, so the package is held until the file reads again
  (mended here with the seeded choice, and taken up by the settings file
  check) and a scan saves the migration.

  The package's `mc/` module marks its own compilation, which runs its
  code: a package that has never run in the case has never been compiled,
  and one that runs has (at the scan, or as it starts after its migration
  was saved). Compilation is cumulative — the code server keeps a module
  it has loaded — so the model only asks whether it has ever compiled.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Plugins

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  property "a bundled migration that cannot be saved holds its package until a scan saves it",
    numtests: HalC2.Prop.numtests(100),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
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
      end
    end
  end

  # The settings document's file check is driven by nobody, and the only
  # bundled package is the default-on clock written in the scratch home.
  defp start do
    Process.delete({__MODULE__, :problems})
    Process.delete({__MODULE__, :choice})
    forget_compiled()
    home = HalC2.Prop.scratch_home("plugin-migration-held")
    root = Path.join(home, "bundled")
    write_package(root)
    HalC2.Prop.put_env(:settings_check_ms, nil)
    HalC2.Prop.put_env(:bundled_plugins, [])
    HalC2.Prop.put_env(:bundled_packages, ["clock"])
    HalC2.Prop.put_env(:bundled_packages_dir, root)
    HalC2.Prop.start_services([HalC2.Settings, Plugins])
    sync()
  end

  defp stop do
    HalC2.Prop.stop_services()
    forget_compiled()
  end

  # The compiled module and its mark outlive the host that compiled it, so
  # a case (and the run's first scan, in `begin/2`) starts by forgetting both.
  defp forget_compiled do
    :persistent_term.erase(:hal_c2_plugin_migration_held_prop_clock)
    :code.purge(HalC2PluginMigrationHeldPropTest.Clock)
    :code.delete(HalC2PluginMigrationHeldPropTest.Clock)
    :code.purge(HalC2PluginMigrationHeldPropTest.Clock)
    :ok
  end

  defp write_package(root) do
    package = Path.join(root, "clock")
    File.mkdir_p!(Path.join(package, "ui"))
    File.mkdir_p!(Path.join(package, "mc"))
    File.write!(Path.join([package, "ui/Clock.qml"]), "import QtQuick\nItem {}\n")

    File.write!(
      Path.join([package, "mc/clock.ex"]),
      """
      defmodule HalC2PluginMigrationHeldPropTest.Clock do
        @behaviour HalC2.Plugins.Extension
        :persistent_term.put(:hal_c2_plugin_migration_held_prop_clock, :compiled)
        def call(_method, _input, _context), do: {:ok, %{}}
      end
      """
    )

    File.write!(
      Path.join(package, "plugin.json"),
      JSON.encode!(%{
        "id" => "clock",
        "name" => "Clock",
        "version" => "1.0.0",
        "apiVersion" => 1,
        "description" => "On by default, and takes the old clock over.",
        "defaultEnabled" => true,
        "migration" => %{"fromSettingsKeys" => ["clockEnabled"]},
        "contributes" => %{
          "pages" => [%{"id" => "clock", "title" => "Clock", "qml" => "ui/Clock.qml"}]
        }
      })
    )
  end

  # --- model ------------------------------------------------------------------

  # choice: what the seeded `clockEnabled` says (`:absent` seeds none).
  # broken: settings.json under the running MC cannot be saved. unreadable:
  # the MC started over a file it cannot read, so its document says nothing
  # about it. saved: a scan has saved the migration. held: the last scan
  # could not save it (or could not read the settings), so the package is
  # kept stopped. compiled: its `mc/` module has been compiled at some
  # point in the case (it compiles exactly when it is let run).
  def initial_state,
    do: %{
      phase: :before,
      choice: nil,
      broken: false,
      unreadable: false,
      saved: false,
      held: false,
      compiled: false
    }

  # The first command seeds the old feature's key, then starts the host
  # again with the file sound, broken under the running MC, or unreadable
  # from the start: the first scan that could migrate.
  def command(%{phase: :before}) do
    {:call, __MODULE__, :begin,
     [oneof([true, false, :absent]), elements([:ok, :broken, :unreadable])]}
  end

  def command(state) do
    frequency([
      {4, {:call, __MODULE__, :rescan, []}},
      {2, {:call, __MODULE__, :restart_plugins, []}},
      {if(state.broken or state.unreadable, do: 3, else: 1),
       {:call, __MODULE__,
        if(state.broken or state.unreadable, do: :mend_settings, else: :break_settings), []}}
    ])
  end

  def precondition(state, {:call, _, :begin, _}), do: state.phase == :before

  def precondition(state, {:call, _, :break_settings, []}),
    do: not state.broken and not state.unreadable

  def precondition(state, {:call, _, :mend_settings, []}),
    do: state.broken or state.unreadable

  def precondition(state, _call), do: state.phase == :started

  def next_state(state, _result, call), do: act(state, call)

  def postcondition(state, call, {reply, observed}) do
    next = act(state, call)

    expected = %{
      running: running?(next),
      held: next.held,
      # While the settings cannot be read the document the MC holds says
      # nothing about the file, so the old key is not in it either.
      old_key: not next.unreadable and next.choice != :absent and not next.saved,
      migrated: next.saved,
      recorded: if(next.saved, do: next.choice, else: nil),
      compiled: next.compiled
    }

    problems = if reply == :ok or match?({:ok, _}, reply), do: [], else: [{:reply, reply}]

    problems =
      if Map.take(observed, Map.keys(expected)) == expected,
        do: problems,
        else: problems ++ [{:observed, expected, observed}]

    if problems != [], do: Process.put({__MODULE__, :problems}, problems)
    problems == []
  end

  defp act(_s, {:call, _, :begin, [choice, mode]}) do
    scan(%{
      phase: :started,
      choice: choice,
      broken: mode == :broken,
      unreadable: mode == :unreadable,
      saved: false,
      held: false,
      compiled: false
    })
  end

  defp act(s, {:call, _, :break_settings, []}), do: %{s | broken: true}
  defp act(s, {:call, _, :mend_settings, []}), do: %{s | broken: false, unreadable: false}
  defp act(s, {:call, _, :rescan, []}), do: scan(s)
  defp act(s, {:call, _, :restart_plugins, []}), do: scan(s)

  # A scan tries the save: refused while the file is broken (held, nothing
  # recorded), saved once it is not. While the settings cannot be read the
  # choice is unknown, so the package is held whatever the key would say.
  # No old key, or one already saved, leaves nothing to hold.
  defp scan(s) do
    scanned =
      cond do
        s.unreadable -> %{s | held: true}
        s.choice == :absent or s.saved -> %{s | held: false}
        s.broken -> %{s | held: true}
        true -> %{s | saved: true, held: false}
      end

    %{scanned | compiled: scanned.compiled or running?(scanned)}
  end

  # Held never runs; a saved migration runs exactly what it recorded; with
  # nothing to migrate the bundled default runs it.
  defp running?(s) do
    cond do
      s.held -> false
      s.saved -> s.choice == true
      true -> s.choice == :absent
    end
  end

  # --- system under test --------------------------------------------------------

  def begin(choice, mode) do
    # Kept for `mend_settings/0`: a file mended from unreadable is written
    # with the seeded choice, which the held document no longer holds.
    Process.put({__MODULE__, :choice}, choice)

    if mode == :unreadable do
      # Settings starts again over a file it cannot read; the host's first
      # scan then runs while `HalC2.Settings.unreadable?/0` holds.
      File.mkdir_p!(Path.dirname(settings_file()))
      File.write!(settings_file(), "{not json")
      HalC2.Prop.restart_service(HalC2.Settings)
    else
      seed =
        if choice == :absent,
          do: %{"unrelated" => "x"},
          else: %{"clockEnabled" => choice}

      {:ok, _} = HalC2.Settings.update(fn settings -> Map.merge(settings, seed) end)
      if mode == :broken, do: File.write!(settings_file(), "{not json")
    end

    # The scan `start/0` ran had no old key, so the default compiled and
    # ran the package; that compilation is not this case's.
    forget_compiled()
    restart_host()
    {:ok, observe()}
  end

  # The document the MC holds still reads, but every save is refused: the
  # seam the bundled regression uses.
  def break_settings do
    File.write!(settings_file(), "{not json")
    {:ok, observe()}
  end

  def mend_settings do
    if HalC2.Settings.unreadable?() do
      choice = Process.get({__MODULE__, :choice})

      doc =
        if choice == :absent,
          do: %{"unrelated" => "x"},
          else: %{"clockEnabled" => choice}

      File.write!(settings_file(), JSON.encode!(doc))
      # The file check takes the mended file up, waited for as in
      # `HalC2.SettingsPropTest`: a read after it sees the new document.
      send(HalC2.Settings, :check)
      :sys.get_state(HalC2.Settings)
    else
      File.write!(settings_file(), JSON.encode!(HalC2.Settings.settings()))
    end

    {:ok, observe()}
  end

  def rescan, do: {Plugins.handle("rescan", %{}), observe()}

  def restart_plugins do
    restart_host()
    {:ok, observe()}
  end

  # The host stops and starts again under its supervisor, as
  # `HalC2.PluginsPropTest.kill_plugins/0` does; this returns once the
  # plugins' runs of the last host have stopped.
  defp restart_host do
    runs = :sys.get_state(Plugins).supervisor
    ref = Process.monitor(runs)
    :ok = Supervisor.terminate_child(HalC2.Plugins.Supervisor, Plugins)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    after
      10_000 -> exit(:plugin_runs_never_stopped)
    end

    {:ok, _} = Supervisor.restart_child(HalC2.Plugins.Supervisor, Plugins)
    :ok
  end

  # Casts the host was sent before this are handled; twice, for what its
  # own handling of them sent it. A restarted host's first scan runs in
  # `handle_continue`, before either is answered.
  defp sync do
    :sys.get_state(Plugins)
    :sys.get_state(Plugins)
    :ok
  end

  defp observe do
    sync()
    {:ok, %{"plugins" => plugins}} = Plugins.handle("list", %{})
    entry = Enum.find(plugins, &(&1["id"] == "clock"))
    settings = HalC2.Settings.settings()

    %{
      running: entry["status"] == "running",
      status: entry["status"],
      held: :sys.get_state(Plugins).plugins["clock"].migration_held,
      old_key: Map.has_key?(settings, "clockEnabled"),
      migrated: get_in(settings, ["plugins", "clock", "migrated"]) == true,
      recorded: get_in(settings, ["plugins", "clock", "enabled"]),
      compiled: :persistent_term.get(:hal_c2_plugin_migration_held_prop_clock, nil) == :compiled
    }
  end

  defp settings_file, do: Path.join(HalC2.Paths.config_dir(), "settings.json")
end
