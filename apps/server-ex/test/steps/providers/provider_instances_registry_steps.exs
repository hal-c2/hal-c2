defmodule HalC2.Steps.Providers.ProviderInstancesRegistry do
  @moduledoc """
  Steps for `features/providers/provider-instances.feature`: which instances the MC
  lists from its settings, what it says of one that cannot run, and settings changes
  reaching the list while it runs. Codex and Claude run on
  `HalC2.Test.Mc.World.fake_providers/2`, with the provider plugins running.
  """
  use Cucumber.StepDefinition
  import HalC2.Test.Shell, only: [sh: 1]
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Steps.Settings.Updates
  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @built_in ["claudeAgent", "codex"]

  # The provider plugins running and Codex checked, as on an MC that has been up a while.
  defp running(context) do
    context = context |> World.fake_providers() |> Fixtures.ensure()
    HalC2.Codex.Provider.load()
    Map.put(context, :before, others(HalC2.Environment.providers()))
  end

  # The built-in instances as listed, without when that was.
  defp others(providers) do
    for %{"instanceId" => id} = entry <- providers,
        id in @built_in,
        into: %{},
        do: {id, Map.delete(entry, "checkedAt")}
  end

  defp entry(providers, id), do: Enum.find(providers, &(&1["instanceId"] == id))

  # The settings file changed by hand, which no client's save would be let do.
  defp edit_settings_file(fun) do
    path = Path.join(HalC2.Paths.config_dir(), "settings.json")
    File.write!(path, path |> File.read!() |> JSON.decode!() |> fun.() |> JSON.encode!())
    send(HalC2.Settings, :check)
    :sys.get_state(HalC2.Settings)
  end

  # A Codex of the scenario's own that reports `version` and logs its name when it runs.
  defp codex_cli(context, name, version) do
    path = Path.join(context.mc.home, "codex-#{name}/codex")
    File.mkdir_p!(Path.dirname(path))

    File.write!(path, """
    #!/bin/sh
    if [ "$1" = "--version" ]; then echo #{sh("codex-cli #{version}")}; exit 0; fi
    echo #{sh(name)} >> #{sh(ran_log(context))}
    exec #{sh(context.fakes.codex)} "$@"
    """)

    File.chmod!(path, 0o755)
    path
  end

  defp ran_log(context), do: Path.join(context.mc.home, "codex-ran.log")

  defp ran(context) do
    case File.read(ran_log(context)) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.uniq()
      {:error, :enoent} -> []
    end
  end

  # --- an instance that cannot run ----------------------------------------------------

  step "the settings contain a Codex instance {string} whose configuration is not valid",
       %{args: [id]} = context do
    context = running(context)

    edit_settings_file(fn settings ->
      Map.update(settings, "providerInstances", %{}, & &1)
      |> put_in(["providerInstances", id], %{
        "driver" => "codex",
        "displayName" => "Codex at work",
        "config" => %{"binaryPath" => 424_242}
      })
    end)

    assert %{"driver" => "codex"} = HalC2.Settings.settings()["providerInstances"][id]
    context
  end

  step "{string} is listed as unavailable with the reason that its configuration is invalid",
       %{args: [id]} = context do
    entry = entry(context.providers, id)

    assert %{
             "driver" => "codex",
             "displayName" => "Codex at work",
             "availability" => "unavailable",
             "status" => "error"
           } = entry

    assert entry["unavailableReason"] =~ "configuration is invalid"
    assert entry["unavailableReason"] =~ "Binary path"
    # The value is not repeated: it could be a secret put in the wrong field.
    refute inspect(entry) =~ "424242"
    context
  end

  step "the other instances work as before", context do
    assert map_size(context.before) == 2
    assert others(context.providers) == context.before

    for id <- @built_in, reduce: context do
      context ->
        context = World.run_turns(context, "On #{id}", id, ["hello"])
        assert [%{"status" => "completed"}] = World.runs(context, "On #{id}")
        context
    end
  end

  step "a provider instance whose driver fails while it starts", context do
    context = context |> running() |> Fixtures.install("acme", failing_provider())
    HalC2.Plugins.handle("enable", %{"id" => "acme", "acceptPermissions" => []})
    assert %{"status" => "failed"} = Fixtures.entry("acme")

    Acp.put_instance("acme_work", %{
      "driver" => "acme",
      "enabled" => true,
      "displayName" => "Acme at work"
    })

    Map.put(context, :instance, "acme_work")
  end

  step "the instance is listed as unavailable with the driver's failure", context do
    entry = entry(context.providers, context.instance)

    assert %{
             "driver" => "acme",
             "displayName" => "Acme at work",
             "enabled" => true,
             "availability" => "unavailable",
             "status" => "error"
           } = entry

    assert entry["unavailableReason"] =~ "could not start"
    assert entry["unavailableReason"] =~ "acme has no licence on this machine"
    context
  end

  defp failing_provider do
    """
    defmodule HalC2PluginFixture.FailingAcme do
      @behaviour HalC2.Plugins.ProviderAdapter
      use GenServer

      def manifest do
        %{
          id: "acme",
          name: "Acme",
          version: "1.0.0",
          api_version: 1,
          settings: [],
          provider: %{
            driver: "acme",
            name: "Acme",
            capabilities: [],
            models: [%{slug: "acme-1", name: "Acme One"}]
          }
        }
      end

      def start_link(settings), do: GenServer.start_link(__MODULE__, settings)
      def start_turn(_thread_id, _turn), do: :ok
      def init(_settings), do: {:stop, "acme has no licence on this machine"}
    end
    """
  end

  # --- settings from before instances ---------------------------------------------------

  step "the settings have a Codex entry in the older per-provider shape and no Codex instance",
       context do
    context = context |> World.fake_providers() |> Fixtures.ensure()

    Acp.put_provider("codex", %{
      "binaryPath" => codex_cli(context, "older", "7.7.7"),
      "customModels" => ["acme-older"]
    })

    refute HalC2.Settings.settings()["providerInstances"]["codex"]
    context
  end

  step "Codex is listed as an instance with those settings", context do
    {entry, context} = codex_after_start(context)
    assert %{"driver" => "codex", "enabled" => true, "version" => "7.7.7"} = entry
    assert "acme-older" in Enum.map(entry["models"], & &1["slug"])
    assert ran(context) == ["older"]
    context
  end

  step "the settings have both an older Codex entry and a Codex instance with other settings",
       context do
    context = context |> World.fake_providers() |> Fixtures.ensure()

    Acp.put_provider("codex", %{
      "enabled" => false,
      "binaryPath" => codex_cli(context, "older", "7.7.7"),
      "customModels" => ["acme-older"]
    })

    Acp.put_instance("codex", %{
      "driver" => "codex",
      "enabled" => true,
      "displayName" => "Codex at work",
      "config" => %{
        "binaryPath" => codex_cli(context, "instance", "8.8.8"),
        "customModels" => ["acme-instance"]
      }
    })

    context
  end

  step "Codex uses the instance's settings", context do
    {entry, context} = codex_after_start(context)

    assert %{
             "enabled" => true,
             "status" => "ready",
             "displayName" => "Codex at work",
             "version" => "8.8.8"
           } = entry

    models = Enum.map(entry["models"], & &1["slug"])
    assert "acme-instance" in models
    refute "acme-older" in models

    context = World.run_turns(context, "On Codex", "codex", ["hello"])
    assert [%{"status" => "completed"}] = World.runs(context, "On Codex")
    assert ran(context) == ["instance"]
    context
  end

  # The restarted MC's boot check, on the caches a new process has.
  defp codex_after_start(context) do
    World.reset_provider_caches()
    HalC2.Codex.Provider.load()
    {providers, context} = FakeAcp.open_config(context)
    assert [entry] = Enum.filter(providers, &(&1["driver"] == "codex"))
    assert entry["instanceId"] == "codex"
    {entry, context}
  end

  # --- changes while the list is open -----------------------------------------------------

  step "the user has the provider list open", context do
    context = running(context)

    ExUnit.Callbacks.start_supervised!(
      {HalC2.ModelRefresh, interval: :timer.minutes(15), retry: :timer.minutes(1)}
    )

    test = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:hal_c2, :model_refresh, :sign_ins],
      fn _event, _measurements, %{again: again}, _ -> send(test, {:settings_checked, again}) end,
      nil
    )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler) end)
    {_providers, context} = FakeAcp.open_config(context)
    context
  end

  # A client's save, and the check of what it changed.
  defp save_instance(context, id, instance) do
    context =
      Acp.write_settings(context, fn settings ->
        Map.update(settings, "providerInstances", %{id => instance}, &Map.put(&1, id, instance))
      end)

    checked()
    context
  end

  defp checked do
    assert_receive {:settings_checked, again}, 30_000
    if again, do: checked(), else: :ok
  end

  step "the user adds a provider instance in settings", context do
    context = World.launch_on(context, "Busy", "codex", "wait for it")
    World.await_running(context, "Busy")
    runtime = World.codex_runtime_pid(context, "Busy")

    context
    |> save_instance("codex_work", %{
      "driver" => "codex",
      "enabled" => true,
      "displayName" => "Codex at work",
      "config" => %{"binaryPath" => codex_cli(context, "work", "7.7.7")}
    })
    |> Map.merge(%{instance: "codex_work", runtime: runtime})
  end

  step "the new instance appears in the provider list", context do
    {providers, context} =
      FakeAcp.await_providers(context, &(entry(&1, "codex_work")["status"] == "ready"))

    assert %{
             "driver" => "codex",
             "displayName" => "Codex at work",
             "enabled" => true,
             "availability" => "available",
             "version" => "7.7.7",
             "models" => [_ | _]
           } = entry(providers, "codex_work")

    context
  end

  step "instances the change did not touch keep running", context do
    assert others(context.providers) == context.before
    assert World.codex_runtime_pid(context, "Busy") == context.runtime
    assert [%{"status" => "running"}] = World.runs(context, "Busy")
    context = World.complete_codex_turn(context, "Busy")
    World.await_idle(context, "Busy")
    assert [%{"status" => "completed"}] = World.runs(context, "Busy")
    context
  end

  step "settings are saved that one instance cannot start with", context do
    broken = Path.join(context.mc.home, "codex-broken/codex")
    File.mkdir_p!(Path.dirname(broken))
    File.write!(broken, "#!/bin/sh\necho 'codex: this build cannot run here' >&2\nexit 1\n")
    File.chmod!(broken, 0o755)

    save_instance(context, "codex_work", %{
      "driver" => "codex",
      "enabled" => true,
      "config" => %{"binaryPath" => broken}
    })
  end

  step "that instance is listed as unavailable", context do
    {providers, context} =
      FakeAcp.await_providers(
        context,
        &(entry(&1, "codex_work")["availability"] == "unavailable")
      )

    assert %{"status" => "error", "message" => message} = entry(providers, "codex_work")
    assert is_binary(message) and message != ""
    assert others(providers) == context.before
    context
  end

  step "later settings changes are still applied", context do
    # Another instance, added while the broken one is there.
    context =
      save_instance(context, "codex_home", %{
        "driver" => "codex",
        "enabled" => true,
        "config" => %{"binaryPath" => codex_cli(context, "home", "7.7.7")}
      })

    {providers, context} =
      FakeAcp.await_providers(context, &(entry(&1, "codex_home")["status"] == "ready"))

    assert entry(providers, "codex_work")["availability"] == "unavailable"

    # The broken one, repaired.
    context =
      save_instance(context, "codex_work", %{
        "driver" => "codex",
        "enabled" => true,
        "config" => %{"binaryPath" => codex_cli(context, "work", "8.8.8")}
      })

    {providers, context} =
      FakeAcp.await_providers(context, &(entry(&1, "codex_work")["status"] == "ready"))

    assert %{"availability" => "available", "version" => "8.8.8"} = entry(providers, "codex_work")
    assert others(providers) == context.before
    context
  end

  # --- an instance saved while the MC starts ----------------------------------------------

  # The MC restarted with a provider plugin that holds the first scan, so there is no
  # provider list of its own yet.
  step "the MC is still reading its provider instances at startup", context do
    context = context |> running() |> Fixtures.install("acme", held_provider())
    HalC2.Plugins.handle("enable", %{"id" => "acme", "acceptPermissions" => []})
    assert %{"status" => "running"} = Fixtures.entry("acme")

    Acp.put_instance("codex_before", %{
      "driver" => "codex",
      "enabled" => true,
      "displayName" => "Saved before"
    })

    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase(:hal_c2_instances_startup_hold) end)
    HalC2.PersistentTerm.put(:hal_c2_instances_startup_hold, self())

    for child <- [HalC2.Plugins, HalC2.Settings] do
      :ok = ExUnit.Callbacks.stop_supervised(child)
    end

    World.reset_provider_caches()
    Mc.ensure(HalC2.Settings)
    Mc.ensure(HalC2.Plugins)
    assert_receive {:acme_starting, worker}, 30_000
    assert HalC2.Plugins.providers() == nil
    Map.put(context, :held, worker)
  end

  step "the user saves a new provider instance", context do
    {%{"settings" => earlier, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings", %{})

    context =
      Acp.write_settings(context, fn settings ->
        put_in(settings, ["providerInstances", "codex_work"], %{
          "driver" => "codex",
          "enabled" => true,
          "displayName" => "Codex at work"
        })
      end)

    # Still starting: the save did not wait for it.
    assert HalC2.Plugins.providers() == nil
    Map.put(context, :earlier, %{"settings" => earlier, "version" => version})
  end

  step "the instance appears in the provider list once startup finishes", context do
    # First: a client that connects now is answered once the scan is done.
    send(context.held, :release)

    {providers, context} =
      FakeAcp.await_providers(context, fn providers ->
        entry(providers, "acme") != nil and entry(providers, "codex_work") != nil
      end)

    assert %{"driver" => "codex", "displayName" => "Codex at work", "enabled" => true} =
             entry(providers, "codex_work")

    assert %{"displayName" => "Saved before"} = entry(providers, "codex_before")
    context
  end

  step "settings saved earlier never replace it", context do
    # The document as it was before, saved late by a client that read it then.
    {reply, context} =
      World.call(context, "hal-c2.writeSettings", %{
        "settings" => context.earlier["settings"],
        "version" => context.earlier["version"]
      })

    assert {:error, _message, _error} = reply
    # And what the file holds is what the MC reads again, now and after a restart.
    send(HalC2.Settings, :check)
    :sys.get_state(HalC2.Settings)
    assert %{"codex_work" => _, "codex_before" => _} = instances()
    :ok = ExUnit.Callbacks.stop_supervised(HalC2.Settings)
    Mc.ensure(HalC2.Settings)
    assert %{"codex_work" => %{"displayName" => "Codex at work"}} = instances()
    context
  end

  defp instances, do: HalC2.Settings.settings()["providerInstances"]

  # Runs at once, but for a start `:hal_c2_instances_startup_hold` holds. A turn answers
  # at once, telling `:hal_c2_instances_turns` the account it ran on.
  defp held_provider do
    """
    defmodule HalC2PluginFixture.HeldAcme do
      @behaviour HalC2.Plugins.ProviderAdapter
      use GenServer

      def manifest do
        %{
          id: "acme",
          name: "Acme",
          version: "1.0.0",
          api_version: 1,
          settings: [%{key: "account", label: "Account", type: "text"}],
          provider: %{
            driver: "acme",
            name: "Acme",
            capabilities: [],
            models: [%{slug: "acme-1", name: "Acme One"}]
          }
        }
      end

      def start_link(settings), do: GenServer.start_link(__MODULE__, settings, name: __MODULE__)

      def start_turn(thread_id, turn) do
        settings = :sys.get_state(__MODULE__)

        {:ok, _} =
          DynamicSupervisor.start_child(HalC2.Plugins.sessions("acme"), %{
            id: :turn,
            start: {Task, :start_link, [fn -> run(thread_id, turn, settings["account"]) end]},
            restart: :temporary
          })

        :ok
      end

      defp run(thread_id, turn, account) do
        if test = :persistent_term.get(:hal_c2_instances_turns, nil), do: send(test, {:acme_turn, account})
        ids = Map.put(turn.ids, :provider_turn, "provider-turn:acme:\#{turn.ids.run}")
        state = %{thread_id: thread_id, turn: %{turn | ids: ids}, items: %{}, buffer: %{}, flush_timer: nil}
        HalC2.Orchestration.TurnWriter.started(state)
        HalC2.Orchestration.TurnWriter.finish(state, "completed", nil)
      end

      def init(settings) do
        if test = :persistent_term.get(:hal_c2_instances_startup_hold, nil) do
          :persistent_term.erase(:hal_c2_instances_startup_hold)
          send(test, {:acme_starting, self()})

          receive do
            :release -> :ok
          end
        end

        {:ok, settings}
      end
    end
    """
  end

  # --- an instance being replaced -----------------------------------------------------------

  step "the user saved new settings for a provider instance", context do
    context = context |> running() |> Fixtures.install("acme", held_provider())
    HalC2.Plugins.handle("enable", %{"id" => "acme", "acceptPermissions" => []})
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase(:hal_c2_instances_startup_hold) end)
    HalC2.PersistentTerm.put(:hal_c2_instances_turns, self())
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase(:hal_c2_instances_turns) end)

    save = &World.call!(&1, "plugins.saveSettings", %{"id" => "acme", "settings" => &2})
    {_, context} = save.(context, %{"account" => "old"})
    context = World.run_turns(context, "On Acme", "acme", ["hello"])
    assert_received {:acme_turn, "old"}

    HalC2.PersistentTerm.put(:hal_c2_instances_startup_hold, self())

    # Answered once the plugin runs again, so it is not waited on here.
    saving =
      Task.async(fn ->
        HalC2.Plugins.handle("saveSettings", %{
          "id" => "acme",
          "settings" => %{"account" => "new"}
        })
      end)

    Map.put(context, :saving, saving)
  end

  step "its replacement is still starting", context do
    assert_receive {:acme_starting, worker}, 30_000
    Map.put(context, :held, worker)
  end

  # Both ways a turn starts: a message sent now, and one that waited in the queue.
  step "a turn starts on that instance", context do
    thread = World.thread_id(context, "On Acme")

    {reply, context} =
      World.dispatch(context, %{
        "type" => "message.dispatch",
        "threadId" => thread,
        "messageId" => "msg-now",
        "text" => "sent now",
        "attachments" => [],
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    context =
      context
      |> World.add_message("On Acme", "user", "carry on", nil, %{"id" => "msg-queued"})
      |> World.add_run("On Acme", "queued", nil, %{
        "providerInstanceId" => "acme",
        "modelSelection" => %{"instanceId" => "acme", "model" => "acme-1"},
        "userMessageId" => "msg-queued",
        "queuePosition" => 0,
        "queueHeld" => true,
        "startedAt" => nil
      })

    {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => "queue.resume", "threadId" => thread})
    Map.put(context, :reply, reply)
  end

  step "the turn fails as if the instance did not exist", context do
    # What a message to an instance nobody configured gets.
    assert {:error, "No provider instance bound to id 'acme'", _} = context.reply
    World.await_runs(context, "On Acme", ["completed", "failed"])
    assert [_, %{"failure" => failure}] = World.runs(context, "On Acme")
    assert failure =~ ~s(The provider "acme" is not available on this MC)
    context
  end

  step "it does not run on the instance that was replaced", context do
    refute_received {:acme_turn, _}
    # Once the new one is up a turn runs, on the new settings.
    send(context.held, :release)
    assert {:ok, _} = Task.await(context.saving, 30_000)
    context = World.post_message(context, "On Acme", "and now")
    World.await_runs(context, "On Acme", ["completed", "failed", "completed"])
    assert_received {:acme_turn, "new"}
    refute_received {:acme_turn, _}
    context
  end

  # --- the last check, across a restart ------------------------------------------------------

  @last_checked "Codex was ready when it was last checked. It has not been checked in this session yet."

  # A Codex that answers nothing, its version included, while the hold file is there.
  defp holdable_codex(context, name, version) do
    path = codex_cli(context, name, version)
    script = File.read!(path)

    wait = """
    while [ -e #{sh(hold_file(context))} ]; do sleep 0.05; done
    """

    File.write!(path, String.replace(script, "#!/bin/sh\n", "#!/bin/sh\n" <> wait))
    World.put_app_env(:codex_version_timeout_ms, 1_000)
    World.put_app_env(:codex_version_retry_ms, 0)
    path
  end

  defp hold_file(context), do: Path.join(context.mc.home, "codex-hold")

  # A new MC on the same home, before any check of its own is done.
  defp restarted(context) do
    File.touch!(hold_file(context))
    World.reset_provider_caches()
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  step "Codex was checked, found installed and signed in, and the MC then restarted", context do
    context = World.fake_providers(context)
    Acp.put_provider("codex", %{"binaryPath" => holdable_codex(context, "kept", "0.142.0")})
    HalC2.Codex.Provider.load()
    assert %{"status" => "ready", "version" => "0.142.0"} = HalC2.Codex.Provider.entry()
    checked_by = HalC2.Orchestration.Entities.now()
    context = restarted(context)
    boot = Task.async(&HalC2.Codex.Provider.boot/0)
    ExUnit.Callbacks.on_exit(fn -> File.rm(hold_file(context)) end)
    Map.merge(context, %{checked_by: checked_by, boot: boot})
  end

  step "a client lists the providers before the first new check finishes", context do
    {_providers, context} = FakeAcp.open_config(context)
    assert Task.yield(context.boot, 0) == nil
    context
  end

  step "Codex is listed with its last known version, status and sign-in", context do
    assert %{
             "installed" => true,
             "version" => "0.142.0",
             "status" => "ready",
             "availability" => "available",
             "auth" => %{"status" => "authenticated"},
             "message" => @last_checked,
             "checkedAt" => at
           } = entry(context.providers, "codex")

    assert at <= context.checked_by
    context
  end

  step "it is checked again in the background", context do
    File.rm!(hold_file(context))

    {providers, context} =
      FakeAcp.await_providers(context, &(entry(&1, "codex")["message"] == nil))

    # Its version too is read anew, by itself: a list that waited too long for it says so.
    assert %{"status" => "ready", "checkedAt" => at} = entry(providers, "codex")

    assert at > context.checked_by
    assert HalC2.Codex.Provider.check_state("codex") == :ok
    Task.await(context.boot, 30_000)
    context
  end

  step "Codex was last checked while enabled", context do
    context = World.fake_providers(context)
    Acp.put_provider("codex", %{"binaryPath" => holdable_codex(context, "kept", "0.142.0")})
    HalC2.Codex.Provider.load()
    assert %{"status" => "ready", "enabled" => true} = HalC2.Codex.Provider.entry()
    context
  end

  step "Codex is now disabled", context do
    Acp.put_provider("codex", %{"enabled" => false})
    context
  end

  step "the last known status was recorded for {string}", %{args: [id]} = context do
    context = context |> World.fake_providers() |> Acp.ready()

    Acp.put_instance(id, %{
      "driver" => "codex",
      "config" => %{"binaryPath" => holdable_codex(context, "work", "0.142.0")}
    })

    # Only this one: the built-in Codex was never checked.
    HalC2.Codex.Provider.load(id)
    assert %{"status" => "ready", "version" => "0.142.0"} = HalC2.Codex.Provider.entry(id)
    context
  end

  step "{string} now belongs to a different provider", %{args: [id]} = context do
    Acp.put_instance(id, %{"driver" => "claudeAgent", "config" => %{}})
    context
  end

  # `boot_check: true` in the context has the new MC's own check waiting, as it does at boot.
  step "the MC restarts and a client lists the providers", context do
    context = restarted(context)
    ExUnit.Callbacks.on_exit(fn -> File.rm(hold_file(context)) end)

    context =
      if context[:boot_check],
        do: Map.put(context, :boot, Task.async(&HalC2.Codex.Provider.boot/0)),
        else: context

    {_providers, context} = FakeAcp.open_config(context)
    context
  end

  step "Codex is listed as disabled and not with its old status", context do
    assert %{"enabled" => false, "status" => "disabled", "message" => message} =
             listed = entry(context.providers, "codex")

    assert message == "Codex is disabled in HAL-C2 settings."
    refute listed["version"] == "0.142.0"
    context
  end

  step "{string} is not listed with that status", %{args: [id]} = context do
    listed = entry(context.providers, id)
    assert listed["driver"] == "claudeAgent"
    refute listed["version"] == "0.142.0"
    refute listed["message"] == @last_checked

    # Nor does the instance that was never checked pass for the one that was.
    assert %{"driver" => "codex", "status" => "warning", "message" => message} =
             entry(context.providers, "codex")

    assert message == "Codex provider status has not been checked in this session yet."
    context
  end

  # The files the last checks are kept in.
  defp last_checks, do: Path.wildcard(Path.join(HalC2.Paths.cache_dir(), "codex-checks/*.json"))

  step "the last known status of Codex cannot be read", context do
    context = World.fake_providers(context)
    Acp.put_provider("codex", %{"binaryPath" => holdable_codex(context, "kept", "0.142.0")})
    HalC2.Codex.Provider.load()
    assert %{"status" => "ready"} = HalC2.Codex.Provider.entry()
    assert [file] = last_checks()
    # Cut off halfway, as a full disk or a crash leaves a file.
    text = File.read!(file)
    File.write!(file, binary_part(text, 0, div(byte_size(text), 2)))

    Map.merge(context, %{checked_by: HalC2.Orchestration.Entities.now(), boot_check: true})
  end

  step "Codex is listed as not checked yet", context do
    assert %{"installed" => true, "status" => "warning", "message" => message} =
             entry(context.providers, "codex")

    assert message == "Codex provider status has not been checked in this session yet."
    assert Task.yield(context.boot, 0) == nil
    context
  end

  # --- the last model list, across a restart ---------------------------------------------

  step "Codex's last known models included a custom model the user has since removed", context do
    context = World.fake_providers(context)

    World.put_env(
      "FAKE_CODEX_MODELS",
      JSON.encode!([%{"model" => "gpt-own-build", "displayName" => "GPT Own Build"}])
    )

    Acp.put_provider("codex", %{
      "binaryPath" => holdable_codex(context, "kept", "0.142.0"),
      "customModels" => ["gpt-removed"]
    })

    HalC2.Codex.Provider.load()
    slugs = codex_slugs(HalC2.Environment.providers())
    assert "gpt-removed" in slugs
    Acp.put_provider("codex", %{"customModels" => []})
    Map.merge(context, %{removed_model: "gpt-removed", listed_before: slugs -- ["gpt-removed"]})
  end

  # Codex lists it when it is checked, and the new MC's check has yet to end.
  step "a built-in model it has not reported again", context do
    assert "gpt-own-build" in context.listed_before
    Map.merge(context, %{built_in_model: "gpt-own-build", boot_check: true})
  end

  step "the removed custom model is not listed", context do
    refute context.removed_model in codex_slugs(context.providers)
    context
  end

  step "the built-in model is still listed", context do
    assert Task.yield(context.boot, 0) == nil
    assert context.built_in_model in codex_slugs(context.providers)
    assert codex_slugs(context.providers) == context.listed_before
    File.rm!(hold_file(context))
    Task.await(context.boot, 30_000)
    context
  end

  defp codex_slugs(providers), do: for(m <- entry(providers, "codex")["models"], do: m["slug"])

  # --- the first check of all ------------------------------------------------------------

  step "a provider has no cached status yet on a fresh boot", context do
    context = World.fake_providers(context)
    Acp.put_provider("codex", %{"binaryPath" => holdable_codex(context, "kept", "0.142.0")})
    assert last_checks() == []
    assert %{"status" => "warning"} = HalC2.Codex.Provider.entry()
    context
  end

  step "its first boot status check completes", context do
    HalC2.Codex.Provider.boot()
    assert %{"status" => "ready", "version" => "0.142.0"} = HalC2.Codex.Provider.entry()
    context
  end

  step "that completed status is saved to the status cache", context do
    assert [file] = last_checks()
    assert %{"version" => "0.142.0", "checkedAt" => at} = file |> File.read!() |> JSON.decode!()
    Map.put(context, :checked_by, at)
  end

  step "on the next boot, the saved status is shown until the new first check finishes",
       context do
    context = restarted(context)
    ExUnit.Callbacks.on_exit(fn -> File.rm(hold_file(context)) end)
    context = Map.put(context, :boot, Task.async(&HalC2.Codex.Provider.boot/0))
    {providers, context} = FakeAcp.open_config(context)
    assert Task.yield(context.boot, 0) == nil

    assert %{"status" => "ready", "version" => "0.142.0", "message" => @last_checked} =
             listed = entry(providers, "codex")

    assert listed["checkedAt"] == context.checked_by

    File.rm!(hold_file(context))

    {providers, context} =
      FakeAcp.await_providers(context, &(entry(&1, "codex")["message"] == nil))

    assert %{"status" => "ready", "checkedAt" => at} = entry(providers, "codex")
    assert at > context.checked_by
    Task.await(context.boot, 30_000)
    context
  end

  # --- the order of the list -------------------------------------------------------------

  @order ["codex", "claudeAgent", "cursor", "grok", "opencode", "antigravity", "acme"]

  step ~r/^Codex, Claude, Cursor, Grok, OpenCode, Antigravity and a custom "acme" instance are configured$/,
       context do
    context = context |> World.fake_providers() |> Acp.ready() |> Acp.publish()
    agents = ["cursor", "grok", "opencode", "antigravity", "acme", "grok_home", "grok_work"]
    context = Enum.reduce(agents, context, &Acp.run_as(&2, &1, &1))
    Acp.add_registry_instance("acme", "acme")
    context
  end

  step "they are listed in that order", context do
    assert ids(context.providers) == @order
    context
  end

  step "a second instance of one provider follows the first by name", context do
    # Added last name first, and before the plugins that offer them run as well as after.
    for {id, driver} <- [
          {"grok_work", "grok"},
          {"grok_home", "grok"},
          {"codex_work", "codex"},
          {"codex_home", "codex"},
          {"claude_work", "claudeAgent"}
        ],
        do: Acp.put_instance(id, %{"driver" => driver})

    order =
      ~w(codex codex_home codex_work claudeAgent claude_work cursor grok grok_home grok_work) ++
        ~w(opencode antigravity acme)

    {providers, context} = World.provider_list(context)
    assert ids(providers) == order
    context = Fixtures.ensure(context)
    {providers, context} = World.provider_list(context)
    assert ids(providers) == order
    context
  end

  # Pi and Muse Code are listed where this machine has them.
  defp ids(providers),
    do: for(%{"instanceId" => id} <- providers, id not in ["pi", "muse"], do: id)

  # --- a disabled instance ---------------------------------------------------------------

  step "the Codex instance {string} is disabled", %{args: [id]} = context do
    context = World.fake_providers(context)
    runs = Path.join(context.mc.home, "codex-off-runs")
    path = Path.join(context.mc.home, "codex-off/codex")
    File.mkdir_p!(Path.dirname(path))

    File.write!(path, """
    #!/bin/sh
    echo "$@" >> #{sh(runs)}
    if [ "$1" = "--version" ]; then echo "codex-cli 0.142.0"; exit 0; fi
    exec #{sh(context.fakes.codex)} "$@"
    """)

    File.chmod!(path, 0o755)

    Acp.put_instance(id, %{
      "driver" => "codex",
      "enabled" => false,
      "config" => %{"binaryPath" => path}
    })

    Map.merge(context, %{disabled: id, disabled_runs: runs, disabled_binary: path})
  end

  step "the MC refreshes the providers' status", context do
    {_, context} = World.call!(context, "server.refreshProviders", %{"refreshModels" => true})
    {providers, context} = World.provider_list(context)
    # The others are refreshed.
    assert %{"status" => "ready"} = entry(providers, "codex")
    Map.put(context, :providers, providers)
  end

  step "the MC does not look for the binary of {string} or check it for updates",
       %{args: [id]} = context do
    assert id == context.disabled
    refute File.exists?(context.disabled_runs)

    assert %{"enabled" => false, "status" => "disabled", "version" => nil} =
             listed = entry(context.providers, id)

    refute Map.has_key?(listed, "versionAdvisory")

    # A binary that is gone is not missed.
    File.rm!(context.disabled_binary)
    {_, context} = World.call!(context, "server.refreshProviders", %{})
    {providers, context} = World.provider_list(context)
    assert %{"status" => "disabled", "message" => message} = entry(providers, id)
    assert message == "Codex is disabled in HAL-C2 settings."
    context
  end

  # --- stored secrets -----------------------------------------------------------------------

  step "the Codex instance keeps {string} as a stored secret", %{args: [name]} = context do
    context = context |> Acp.ready()

    Acp.write_settings(context, fn settings ->
      Map.update(settings, "providerInstances", %{}, & &1)
      |> put_in(["providerInstances", "codex"], %{
        "driver" => "codex",
        "enabled" => true,
        "environment" => [%{"name" => name, "value" => "secret-value", "sensitive" => true}]
      })
    end)
  end

  step "the user adds a second {string} row with no value and saves",
       %{args: [name]} = context do
    edit_rows(context, &(&1 ++ [%{"name" => name, "value" => "", "sensitive" => true}]))
  end

  step "the secret of {string} is still stored", %{args: [name]} = context do
    assert HalC2.ProviderSecrets.value("codex", name) == "secret-value"
    # What Codex runs with, and what is left after the client saves what it now shows.
    assert HalC2.Settings.instance_env("codex")[name] == "secret-value"
    context = edit_rows(context, & &1)
    assert HalC2.ProviderSecrets.value("codex", name) == "secret-value"
    context
  end

  step "removing every {string} row forgets it", %{args: [name]} = context do
    context = edit_rows(context, fn rows -> Enum.reject(rows, &(&1["name"] == name)) end)
    assert HalC2.ProviderSecrets.value("codex", name) == ""
    refute Map.has_key?(HalC2.Settings.instance_env("codex"), name)
    context
  end

  defp edit_rows(context, fun) do
    Acp.write_settings(
      context,
      &update_in(&1, ["providerInstances", "codex", "environment"], fun)
    )
  end

  # --- after an update ------------------------------------------------------------------------

  # Two accounts on one npm-installed Codex, whose models depend on its version.
  defp shared_codex(context) do
    context = Updates.install(World.fake_providers(context), "Codex", "a global npm install")
    bin = Path.join(context.mc.home, "npm/lib/node_modules/@openai/codex/bin")

    # A version HAL-C2 still supports.
    File.write!(Path.join(bin, "version"), "0.160.0\n")

    for {version, model} <- [{"0.160.0", "gpt-old"}, {"9.9.9", "gpt-new"}] do
      models = [%{"id" => model, "model" => model, "displayName" => model, "isDefault" => true}]
      File.write!(Path.join(bin, "models-#{version}"), JSON.encode!(models))
    end

    codex = Path.join(bin, "codex.js")

    lists = """
    export FAKE_CODEX_MODELS="$(cat "$dir/models-$(cat "$dir/version")")"
    case "$1" in
    """

    script = File.read!(codex)
    File.write!(codex, String.replace(script, ~s(case "$1" in\n), lists, global: false))

    Acp.put_instance("codex_work", %{
      "driver" => "codex",
      "config" => %{"homePath" => Path.join(context.mc.home, "codex-work")}
    })

    HalC2.Codex.Provider.load(["codex", "codex_work"])
    for id <- ["codex", "codex_work"], do: assert(listed_models(id) == ["gpt-old"])
    context
  end

  defp listed_models(id) do
    for %{"slug" => slug} <- entry(HalC2.Environment.providers(), id)["models"], do: slug
  end

  defp update_codex(instance),
    do: HalC2.ProviderUpdates.update(%{"provider" => "codex", "instanceId" => instance})

  step "two Codex accounts use the same Codex CLI", context do
    shared_codex(context)
  end

  step "the user updates the Codex CLI from one of them", context do
    {reply, context} =
      World.call(context, "server.updateProvider", %{
        "provider" => "codex",
        "instanceId" => "codex_work"
      })

    assert {:ok, %{"providers" => providers}} = reply
    Map.put(context, :providers, providers)
  end

  step "both accounts list the models the new CLI offers", context do
    for id <- ["codex", "codex_work"] do
      assert %{"version" => "9.9.9", "models" => models} = entry(context.providers, id)
      assert Enum.map(models, & &1["slug"]) == ["gpt-new"]
    end

    assert entry(context.providers, "codex_work")["updateState"]["status"] == "succeeded"
    context
  end

  step "only one update command runs", context do
    log = File.read!(Path.join(context.mc.home, "npm/npm.log"))
    assert [_] = String.split(log, "\n", trim: true)
    context
  end

  # npm waits, once it has started, until the scenario lets it install.
  step "the user updates the Codex CLI", context do
    context = shared_codex(context)
    npm = Path.join(context.mc.home, "npm/bin/npm")
    [started, hold] = for name <- ["started", "hold"], do: Path.join(context.mc.home, name)
    File.touch!(hold)
    ExUnit.Callbacks.on_exit(fn -> File.rm(hold) end)
    {_, 0} = System.cmd("mkfifo", [started])

    wait = "echo started > #{sh(started)}\nwhile [ -e #{sh(hold)} ]; do sleep 0.05; done\n"
    File.write!(npm, String.replace(File.read!(npm), "#!/bin/sh\n", "#!/bin/sh\n" <> wait))

    update = Task.async(fn -> update_codex("codex") end)
    # Read once npm has written it.
    assert {"started\n", 0} = System.cmd("cat", [started])
    Map.merge(context, %{update: update, npm_hold: hold})
  end

  step "reading the updated CLI's models fails", context do
    World.put_os_env("FAKE_CODEX_PROBE_ERROR", "the new CLI is broken")
    File.rm!(context.npm_hold)
    assert {:ok, %{"providers" => providers}} = Task.await(context.update, 60_000)
    Map.put(context, :providers, providers)
  end

  step "the user is told the update finished but could not be verified", context do
    assert %{"version" => "9.9.9", "updateState" => state} = entry(context.providers, "codex")

    assert %{
             "status" => "unchanged",
             "message" =>
               "Update command completed, but HAL-C2 could not verify the new version: it did not list its models."
           } = state

    context
  end

  # --- a check that hangs -----------------------------------------------------------------------

  # A Claude whose sign-in check notes each SIGTERM and runs on.
  step "a provider status probe command ignores SIGTERM and hangs", context do
    context = World.fake_providers(context)
    for name <- ~w(ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN), do: World.put_os_env(name, nil)
    [claude, log] = for name <- ["claude", "probe.log"], do: Path.join(context.mc.home, name)

    File.write!(claude, """
    #!/bin/sh
    if [ "$1" != auth ]; then exec #{sh(context.fakes.claude)} "$@"; fi
    trap 'echo TERM >> #{sh(log)}' TERM
    echo $$ >> #{sh(log)}
    while [ -e #{sh(log)} ]; do sleep 0.1; done
    """)

    File.chmod!(claude, 0o755)
    ExUnit.Callbacks.on_exit(fn -> File.rm(log) end)
    World.put_app_env(:claude_command, [claude])
    World.put_app_env(:claude_health_timeout_ms, 2_000)
    World.reset_provider_caches()
    Map.put(context, :probe_log, log)
  end

  step "the MC runs that provider's status probe and its timeout expires", context do
    {_providers, context} = FakeAcp.open_config(context)

    {_providers, context} =
      FakeAcp.await_providers(
        context,
        &(to_string(entry(&1, "claudeAgent")["message"]) =~ "Timed out")
      )

    context
  end

  step "the MC escalates to SIGKILL after a short grace period", context do
    # SIGTERM came first and did not end it; it is gone all the same.
    assert [pid, "TERM" | _] = context.probe_log |> File.read!() |> String.split("\n", trim: true)
    assert {_, code} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
    assert code != 0
    context
  end

  step "the status check completes with an unknown-login warning rather than hanging", context do
    assert %{
             "status" => "warning",
             "auth" => %{"status" => "unknown"},
             "message" =>
               "Could not verify Claude authentication status. Timed out while running command."
           } = entry(context.providers, "claudeAgent")

    context
  end

  # --- ids ------------------------------------------------------------------------------------

  step "the user adds a new provider instance with the ID {string}", %{args: [id]} = context do
    context |> Acp.ready() |> add(id, "First")
  end

  step "the instance is created as its own entry rather than rejected as already taken",
       context do
    id = context.added
    assert {:ok, %{"instanceId" => ^id}} = context.reply
    assert %{"driver" => "codex", "displayName" => "First"} = instances()[id]
    {providers, context} = FakeAcp.open_config(context)
    assert %{"driver" => "codex", "displayName" => "First"} = entry(providers, id)
    context
  end

  step "adding a second instance with the same ID {string} is still refused",
       %{args: [id]} = context do
    context = add(context, id, "Second")
    assert {:error, message, %{"_tag" => "ProviderInstanceIdError"}} = context.reply
    assert message =~ "already"
    assert %{"displayName" => "First"} = instances()[id]
    context
  end

  defp add(context, id, label) do
    {reply, context} =
      World.call(context, "hal-c2.addProviderInstance", %{
        "driver" => "codex",
        "instanceId" => id,
        "label" => label
      })

    Map.merge(context, %{reply: reply, added: id})
  end
end
