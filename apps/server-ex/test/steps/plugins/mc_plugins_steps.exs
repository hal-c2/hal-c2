defmodule HalC2.Steps.Plugins.Release do
  @moduledoc """
  An MC running from a real release, for upgrade scenarios (`HalC2.Test.Mc.release/2`),
  and bundles of the next version in the MC's upgrade cache (`HalC2.Upgrade.Source.put/3`).
  A bundle carries a fixture module whose running version is loaded now; the release
  handler installs it in place, and a bundle that also loads a NIF needs a restart.
  """

  alias HalC2.Test.Mc

  @doc "Makes the MC run from a release; returns the context with `:release`."
  def ensure(%{release: %{}} = context), do: context

  def ensure(context) do
    Mc.ensure(HalC2.Settings)
    Mc.ensure(HalC2.Upgrade)
    root = Mc.release(context.mc, service: false)
    # The bundles load several versions of the fixture modules.
    Code.put_compiler_option(:ignore_module_conflict, true)
    ExUnit.Callbacks.on_exit(fn -> Code.put_compiler_option(:ignore_module_conflict, false) end)
    Map.put(context, :release, %{root: root, from: HalC2.Upgrade.version()})
  end

  @doc """
  Puts a bundle of `target` in the upgrade cache holding `source` (the new version
  of a fixture module) after loading `running` (the version the MC runs now), and
  `extra` modules (`{module, beam}`).
  """
  def put_bundle(context, target, source, running, extra \\ []) do
    [{mod, new}] = Code.compile_string(source)
    [{^mod, current}] = Code.compile_string(running)
    archive = Mc.bundle(context.mc, target, %{}, [{mod, new, current} | extra])
    :ok = HalC2.Upgrade.Source.put(target, HalC2.Upgrade.platform(), archive)
    context
  end
end

defmodule HalC2.Steps.Plugins.LogTap do
  @moduledoc "A `:logger` handler that sends the test process what the MC logs."

  def attach do
    id = :"hal_c2_log_tap_#{System.unique_integer([:positive])}"
    :ok = :logger.add_handler(id, __MODULE__, %{config: %{pid: self()}, level: :warning})
    ExUnit.Callbacks.on_exit(fn -> :logger.remove_handler(id) end)
  end

  @doc false
  def log(%{msg: msg, level: level}, %{config: %{pid: pid}}),
    do: send(pid, {:log, level, text(msg)})

  defp text({:string, chardata}), do: IO.chardata_to_string(chardata)
  defp text({:report, report}), do: inspect(report)
  defp text({format, args}), do: format |> :io_lib.format(args) |> IO.chardata_to_string()

  @doc "Waits for a logged line containing `fragment`."
  def await(fragment) do
    receive do
      {:log, _level, text} -> if text =~ fragment, do: text, else: await(fragment)
    after
      2_000 -> ExUnit.Assertions.flunk("the MC never logged #{inspect(fragment)}")
    end
  end
end

defmodule HalC2.Steps.Plugins.NodePlugins do
  @moduledoc "Steps for `features/plugins/mc-plugins.feature`."
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.{Fixtures, LogTap, Release, Turns}
  alias HalC2.Test.{CloneGate, Mc}
  alias HalC2.Test.Mc.World

  @plain "HalC2.Steps.Plugins.NodePlugins.Plain"

  step "an MC with a plugins directory", context do
    File.mkdir_p!(Path.join(context.mc.home, "plugins"))
    context
  end

  # --- upgrades --------------------------------------------------------------------------

  step "a thread has a running provider session", context do
    context = context |> World.create_project("shop") |> Turns.providers()
    {thread_id, context} = Turns.send_first(context, "codex", "wait for it")
    [run] = Turns.await_runs(thread_id, ["running"])
    [{session, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)
    Map.put(context, :running, %{thread: thread_id, run: run["id"], session: session})
  end

  step "the MC installs a version whose changes need no restart", context do
    context = Release.ensure(context)
    # Newer than the running version: an older one needs "allowDowngrade".
    %Version{major: major, minor: minor, patch: patch} = Version.parse!(context.release.from)
    target = "#{major}.#{minor}.#{patch + 1}-hot"

    context =
      Release.put_bundle(
        context,
        target,
        "defmodule #{@plain} do def v, do: 2 end",
        "defmodule #{@plain} do def v, do: 1 end"
      )

    {reply, context} = World.call(context, "server.updateServer", %{"targetVersion" => target})
    Map.merge(context, %{reply: reply, target: target})
  end

  step "the new code is loaded in place", context do
    assert {:ok, %{"method" => "hot-upgrade", "targetVersion" => target}} = context.reply
    assert target == context.target
    assert HalC2.Upgrade.version() == target
    assert apply(Module.concat([@plain]), :v, []) == 2
    context
  end

  step "the provider session and client connections stay up", context do
    %{thread: thread_id, run: run_id, session: session} = context.running
    assert Process.alive?(session)
    assert [{^session, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)

    assert [%{"id" => ^run_id, "status" => "running"}] =
             Turns.runs(HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id)))

    # The socket that asked for the update is still served.
    {{:ok, _}, context} = World.call(context, "server.getSettings")
    context
  end

  step "the MC installs a version that loads a NIF", context do
    context = Release.ensure(context)
    test = self()
    Application.put_env(:hal_c2, :restart_exit, &send(test, {:restart_exit, &1}))
    System.put_env("HAL_C2_SERVICE", "1")
    %Version{major: major, minor: minor, patch: patch} = Version.parse!(context.release.from)
    target = "#{major}.#{minor}.#{patch + 1}-nif"

    context =
      Release.put_bundle(
        context,
        target,
        "defmodule #{@plain} do def v, do: 2 end",
        "defmodule #{@plain} do def v, do: 1 end",
        [Mc.nif_module(context.mc)]
      )

    {reply, context} = World.call(context, "server.updateServer", %{"targetVersion" => target})
    assert {:ok, %{"targetVersion" => ^target}} = reply
    Map.put(context, :target, target)
  end

  step "the MC restarts on the new version", context do
    # The MC exits for bin/hal-c2-service, whose next boot runs what start_erl.data names.
    assert_receive {:restart_exit, 75}, 2_000
    start = File.read!(Path.join([context.release.root, "releases", "start_erl.data"]))
    assert [_erts, booted] = String.split(start)
    assert booted == context.target

    :persistent_term.put({HalC2.Upgrade, :version}, booted)
    :ok = ExUnit.Callbacks.stop_supervised(HalC2.Upgrade)
    mc = Mc.restart(context.mc)
    Mc.ensure(HalC2.Upgrade)
    %{context | mc: mc, clients: %{}}
  end

  step "the outcome of the update is reported when it is ready again", context do
    client =
      Mc.sub(Mc.connect(context.mc), 1, %{
        "type" => "config",
        "mc" => Atom.to_string(node())
      })

    {frame, client} = Mc.await(client, &(&1["t"] == "config" and &1["id"] == 1))

    assert %{"status" => "committed", "targetVersion" => target, "fromVersion" => from} =
             frame["updateOutcome"]

    assert target == context.target
    assert from == context.release.from
    World.put_client(context, client)
  end

  # --- discovery -------------------------------------------------------------------------

  step ~r/^the plugins directory contains a (?<kind>.+) plugin named "(?<id>[^"]+)"$/,
       %{args: [_kind, id]} = context do
    Fixtures.install(context, id)
  end

  step ~r/^"(?<id>[^"]+)" is listed as an installed (?<kind>.+) plugin$/,
       %{args: [id, kind]} = context do
    {%{"plugins" => plugins}, context} = World.call!(context, "plugins.list")
    expected = Fixtures.kind(kind)

    assert %{"kind" => ^expected, "version" => "1.0.0", "apiVersion" => 1} =
             Enum.find(plugins, &(&1["id"] == id))

    context
  end

  step "the plugins directory contains a module that implements no plugin behaviour", context do
    LogTap.attach()

    File.write!(
      Fixtures.path(context, "notes"),
      "defmodule HalC2PluginFixture.Notes do\n  def hello, do: :world\nend\n"
    )

    Fixtures.ensure(context)
  end

  step "the MC logs that the module is not a plugin", context do
    LogTap.await("notes.ex is not a plugin")
    context
  end

  step "it is not listed as a plugin", context do
    {%{"plugins" => plugins}, context} = World.call!(context, "plugins.list")
    refute Enum.any?(plugins, &(&1["file"] == "notes.ex"))
    context
  end

  step ~r/^the plugins directory contains "(?<id>[^"]+)" whose code does not load$/,
       %{args: [id]} = context do
    File.write!(Fixtures.path(context, id), unloadable(id, "1.0.0"))
    Fixtures.ensure(context)
  end

  step "the MC is ready", context do
    {_, context} = World.call!(context, "server.getSettings")
    assert Process.alive?(Process.whereis(HalC2.Plugins))
    context
  end

  step ~r/^"(?<id>[^"]+)" is listed with its load error$/, %{args: [id]} = context do
    {%{"plugins" => plugins}, context} = World.call!(context, "plugins.list")
    assert %{"status" => "error", "error" => error} = Enum.find(plugins, &(&1["id"] == id))
    assert error =~ "undefined function"
    context
  end

  step "the plugins directory gains the plugin {string}", %{args: [id]} = context do
    context = Fixtures.ensure(context)
    File.write!(Fixtures.path(context, id), Fixtures.source(id))
    context
  end

  step "the MC rescans its plugins", context do
    {_, context} = World.call!(context, "plugins.rescan")
    context
  end

  step "a developer reloads the MC from its checkout", context do
    # The reload moves the MC's code path into the scenario's home.
    HalC2.Test.Mc.put_back_on_exit()
    assert {:ok, _report} = HalC2.Upgrade.reload_checkout()
    context
  end

  step ~r/^"(?<id>[^"]+)" is listed as disabled$/, %{args: [id]} = context do
    assert %{"status" => "disabled", "enabled" => false} = Fixtures.entry(id)
    assert Process.whereis(Fixtures.module(id)) == nil
    context
  end

  # --- enabling --------------------------------------------------------------------------

  step ~r/^the (?:plugin|notification channel|MCP tool pack|text-generation backend) "(?<id>[^"]+)" is enabled$/,
       %{args: [id]} = context do
    context |> Fixtures.install(id) |> configure(id) |> Fixtures.enable(id)
  end

  step "its tools are no longer offered to agents in new turns", context do
    names = context |> agent_turn() |> tool_names()
    assert Enum.all?(HalC2.Mcp.Tools.list(), &(&1["name"] in names))
    refute "jira_search" in names
    context
  end

  step "its settings are kept for when it is enabled again", context do
    assert %{"enabled" => false, "settings" => %{"siteUrl" => "https://acme.atlassian.net"}} =
             Fixtures.entry("jira-tools")

    context
  end

  step "the user disabled {string} after setting its site URL", %{args: [id]} = context do
    context =
      context
      |> Fixtures.install(id)
      |> configure(id, %{"siteUrl" => "https://shop.atlassian.net"})

    context = Fixtures.enable(context, id)
    {_, context} = World.call!(context, "plugins.disable", %{"id" => id})
    context
  end

  step "its tools are offered again with the same site URL", context do
    context = agent_turn(context)
    tool = Enum.find(mcp(context, "tools/list")["tools"], &(&1["name"] == "jira_search"))
    assert tool["description"] =~ "https://shop.atlassian.net"

    assert %{"structuredContent" => %{"site" => "https://shop.atlassian.net"}} =
             mcp(context, "tools/call", %{
               "name" => "jira_search",
               "arguments" => %{"query" => "checkout"}
             })

    context
  end

  step "the user enabled {string} and disabled {string}", %{args: [on, off]} = context do
    context = context |> Fixtures.install(on) |> Fixtures.install(off)
    context = context |> Fixtures.enable(on) |> Fixtures.enable(off)
    {_, context} = World.call!(context, "plugins.disable", %{"id" => off})
    context
  end

  step "{string} is enabled and {string} is disabled", %{args: [on, off]} = context do
    {%{"plugins" => plugins}, context} = World.call!(context, "plugins.list")
    assert %{"enabled" => true, "status" => "running"} = Enum.find(plugins, &(&1["id"] == on))
    assert %{"enabled" => false, "status" => "disabled"} = Enum.find(plugins, &(&1["id"] == off))
    assert Process.whereis(Fixtures.module(off)) == nil
    context
  end

  # --- plugin API versions ---------------------------------------------------------------

  step "the plugin {string} declares that it needs an older plugin API",
       %{args: [id]} = context do
    # Enabled before this MC stopped offering the API it was built for.
    context = Fixtures.ensure(context)
    {settings, version} = HalC2.Settings.get()
    plugins = Map.put(settings["plugins"] || %{}, id, %{"enabled" => true})
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "plugins", plugins), version, :host)
    File.write!(Fixtures.path(context, id), Fixtures.source(id))
    Map.put(context, :plugin, id)
  end

  step ~r/^"(?<id>[^"]+)" is listed as incompatible with the version it needs$/,
       %{args: [id]} = context do
    {%{"plugins" => plugins}, context} = World.call!(context, "plugins.list")

    assert %{"status" => "incompatible", "apiVersion" => 0, "error" => error} =
             Enum.find(plugins, &(&1["id"] == id))

    assert error =~ "plugin API 0"
    context
  end

  step "it is not started", context do
    assert Process.whereis(Fixtures.module(context.plugin)) == nil
    assert HalC2.Plugins.git_host("git.example.com") == nil
    context
  end

  step "the plugin {string} needs a newer plugin API than the MC offers",
       %{args: [id]} = context do
    Fixtures.install(context, id)
  end

  step "the user tries to enable {string}", %{args: [id]} = context do
    {reply, context} = World.call(context, "plugins.enable", %{"id" => id})
    Map.merge(context, %{reply: reply, plugin: id})
  end

  step "the user is told to update the MC first", context do
    assert {:error, message, %{"_tag" => "PluginUnavailable"}} = context.reply
    assert message =~ "Update the MC first"
    assert %{"status" => "incompatible", "enabled" => false} = Fixtures.entry(context.plugin)
    context
  end

  # --- supervision -----------------------------------------------------------------------

  step ~r/^"(?<id>[^"]+)" crashes$/, %{args: [id]} = context do
    # A thread and another plugin run alongside, to show they are left alone.
    context = context |> bystander(id) |> running_thread()
    Fixtures.probe()
    HalC2.Plugins.subscribe(self())
    pid = crash(id)
    Map.put(context, :crashed, pid)
  end

  step "its supervisor restarts it", context do
    id = context.plugin
    assert_receive {:plugin_started, ^id, pid}, 2_000
    assert pid != context.crashed
    entry = await_plugin(id, &(&1["restarts"] == 1))
    assert %{"status" => "running", "lastError" => "ntfy lost its connection"} = entry
    context
  end

  step "running threads and other plugins are unaffected", context do
    {other, pid} = context.bystander
    assert Process.whereis(Fixtures.module(other)) == pid
    assert %{"status" => "running", "restarts" => 0} = Fixtures.entry(other)

    %{thread: thread_id, run: run_id, session: session} = context.running
    assert Process.alive?(session)

    assert [%{"id" => ^run_id, "status" => "running"}] =
             Turns.runs(HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id)))

    context
  end

  step ~r/^"(?<id>[^"]+)" crashes repeatedly within a short time$/, %{args: [id]} = context do
    crash_repeatedly(context, id)
  end

  step "its restart limit is reached", context do
    await_plugin(context.plugin, &(&1["status"] == "failed"))
    context
  end

  step ~r/^"(?<id>[^"]+)" is stopped and listed as failed with its last error$/,
       %{args: [id]} = context do
    assert Process.whereis(Fixtures.module(id)) == nil

    assert %{"status" => "failed", "enabled" => true, "lastError" => "ntfy lost its connection"} =
             Fixtures.entry(id)

    context
  end

  step "the MC keeps running", context do
    if context[:cursor_world] do
      # An ACP provider feature on the AcpFixtures world (Cursor): the MC's
      # services are up and Cursor reads as enabled on a fresh probe.
      assert is_pid(Process.whereis(HalC2.Settings))
      assert HalC2.Test.AcpFixtures.check("cursor")["enabled"] == true
      context
    else
      assert Process.whereis(HalC2.Plugins) == context.plugins_pid
      {_, context} = World.call!(context, "server.getSettings")
      context
    end
  end

  step ~r/^"(?<id>[^"]+)" is listed as failed$/, %{args: [id]} = context do
    context = crash_repeatedly(context, id)
    await_plugin(id, &(&1["status"] == "failed"))
    context
  end

  step "the user restarts {string}", %{args: [id]} = context do
    {_, context} = World.call!(context, "plugins.restart", %{"id" => id})
    context
  end

  step ~r/^"(?<id>[^"]+)" runs again$/, %{args: [id]} = context do
    assert_receive {:plugin_started, ^id, pid}, 2_000
    assert Process.whereis(Fixtures.module(id)) == pid
    assert %{"status" => "running"} = Fixtures.entry(id)
    context
  end

  # --- settings --------------------------------------------------------------------------

  step "the git host {string} asks for a base URL and a token", %{args: [id]} = context do
    context = context |> Fixtures.install(id) |> configure(id)

    assert [%{"key" => "baseUrl", "secret" => false}, %{"key" => "token", "secret" => true}] =
             Fixtures.entry(id)["settingsSchema"]

    Map.put(context, :plugin, id)
  end

  step "the user saves a base URL that is not a URL", context do
    {reply, context} =
      World.call(context, "plugins.saveSettings", %{
        "id" => context.plugin,
        "settings" => %{"baseUrl" => "git example com"}
      })

    Map.put(context, :reply, reply)
  end

  step "the save is refused with the plugin's message", context do
    assert {:error, "The base URL must be an http(s) address, like https://git.example.com.",
            %{"_tag" => "PluginSettingsInvalid"}} = context.reply

    context
  end

  step "the previous settings are kept", context do
    before = context[:settings_before] || %{"baseUrl" => "https://git.example.com"}
    assert Fixtures.entry(context.plugin)["settings"] == before
    context
  end

  step "the plugin {string} is off", %{args: [id]} = context do
    {_, context} = World.call!(context, "plugins.disable", %{"id" => id})
    assert %{"status" => "disabled"} = Fixtures.entry(id)
    context
  end

  # hal-c2/hal-c2#1674. A package with code whose `count` may not pass 100; it was never
  # turned on, so the MC has not compiled it.
  step "a plugin package that is off and has never run", context do
    id = "off-counter"
    dir = Path.join([context.mc.home, "plugins", id])
    File.mkdir_p!(Path.join(dir, "mc"))

    File.write!(
      Path.join(dir, "plugin.json"),
      JSON.encode!(%{
        "id" => id,
        "name" => "Off counter",
        "version" => "1",
        "description" => "Counts, up to 100.",
        "apiVersion" => 1,
        "settings" => [
          %{"key" => "count", "label" => "Count", "type" => "number", "default" => 1}
        ]
      })
    )

    File.write!(Path.join([dir, "mc", "counter.ex"]), """
    defmodule #{inspect(Fixtures.module(id))} do
      @behaviour HalC2.Plugins.Extension
      use Agent

      def start_link(settings), do: Agent.start_link(fn -> settings end, name: __MODULE__)
      def validate_settings(%{"count" => count}) when count > 100,
        do: {:error, "Count: \#{count} is more than 100."}
      def validate_settings(_settings), do: :ok
      def call(method, _input, _context), do: {:error, "no method " <> method}
    end
    """)

    context = context |> Fixtures.ensure() |> Fixtures.rescan()
    assert %{"status" => "disabled"} = Fixtures.entry(id)
    Map.put(context, :plugin, id)
  end

  step "its settings hold a value its code refuses", context do
    {_, context} =
      World.call!(context, "plugins.saveSettings", %{
        "id" => context.plugin,
        "settings" => %{"count" => 500}
      })

    context
  end

  step "the user turns the package on", context do
    {reply, context} = World.call(context, "plugins.enable", %{"id" => context.plugin})
    Map.put(context, :reply, reply)
  end

  step "it stays off, and the refusal names the setting and how to fix it", context do
    assert {:error, message, %{"_tag" => "PluginSettingsInvalid"}} = context.reply
    assert message =~ "Count: 500 is more than 100."
    assert message =~ "Change that in its settings, then turn it on."
    assert %{"status" => "disabled"} = Fixtures.entry(context.plugin)
    assert Process.whereis(Fixtures.module(context.plugin)) == nil
    context
  end

  step "a save its code refuses is now refused while it is off", context do
    assert {:error, "Count: 600 is more than 100.", %{"_tag" => "PluginSettingsInvalid"}} =
             World.call(context, "plugins.saveSettings", %{
               "id" => context.plugin,
               "settings" => %{"count" => 600}
             })
             |> elem(0)

    assert Fixtures.entry(context.plugin)["settings"] == %{"count" => 500}
    context
  end

  step "once the setting is fixed it turns on with it", context do
    {_, context} =
      World.call!(context, "plugins.saveSettings", %{
        "id" => context.plugin,
        "settings" => %{"count" => 7}
      })

    {_, context} = World.call!(context, "plugins.enable", %{"id" => context.plugin})
    assert %{"status" => "running"} = Fixtures.entry(context.plugin)
    assert Agent.get(Fixtures.module(context.plugin), & &1) == %{"count" => 7}
    context
  end

  # The real CLIProxyAPI package, whose manifest marks its binary path `exec`, and a
  # client paired to operate but not to use the shell.
  step "a session that may operate but not use the shell", context do
    dir = Path.join([context.mc.home, "plugins", "cliproxyapi"])
    File.mkdir_p!(Path.dirname(dir))
    File.cp_r!(Path.expand("../../../../../plugins/cliproxyapi", __DIR__), dir)
    context = context |> Fixtures.ensure() |> Fixtures.rescan()

    access = Mc.pair(~w(orchestration:read orchestration:operate), "Operate only")

    context
    |> World.put_client("operator", Mc.connect_as(context.mc, access))
    |> Map.put(:plugin, "cliproxyapi")
    |> Map.put(:settings_before, Fixtures.entry("cliproxyapi")["settings"])
  end

  step "it saves a plugin setting that names the program the plugin runs", context do
    {reply, context} =
      World.call(
        context,
        "plugins.saveSettings",
        %{"id" => context.plugin, "settings" => %{"binaryPath" => "/usr/bin/true"}},
        "operator"
      )

    Map.put(context, :reply, reply)
  end

  step "the save is refused for want of the shell's scope", context do
    assert {:error, message,
            %{"_tag" => "EnvironmentScopeRequiredError", "requiredScope" => "terminal:operate"}} =
             context.reply

    # In words the settings page can show as it is.
    assert message =~ "cli-proxy-api binary"
    assert message =~ "terminal:operate"
    context
  end

  # A package whose manifest marks `exec` the calls it is given, and whose MC part
  # answers `swap` with its version.
  defp swap_package(context, version, exec) do
    dir = Path.join([context.mc.home, "plugins", "swapper"])
    File.rm_rf!(dir)
    File.mkdir_p!(Path.join(dir, "mc"))

    File.write!(
      Path.join(dir, "plugin.json"),
      JSON.encode!(%{
        "id" => "swapper",
        "name" => "Swapper",
        "version" => version,
        "description" => "A package whose update marks a call exec.",
        "apiVersion" => 1,
        "execCalls" => exec
      })
    )

    File.write!(Path.join([dir, "mc", "swapper.ex"]), """
    defmodule HalC2.Steps.Plugins.Swapper do
      @behaviour HalC2.Plugins.Extension
      def call("swap", _input, _context), do: {:ok, "swap #{version}"}
    end
    """)

    context
  end

  @operator ~w(orchestration:read orchestration:operate)

  defp swap_call(scopes),
    do:
      HalC2.Rpc.handle_with_scopes(
        "plugins.call",
        %{"id" => "swapper", "method" => "swap"},
        scopes
      )

  step "a running plugin whose {string} call needs no shell", context do
    context = context |> Fixtures.ensure() |> swap_package("1", []) |> Fixtures.rescan()
    Fixtures.enable(context, "swapper")
  end

  # The host is suspended until the session's request reaches it, and the session is
  # held between the host's reply and running the call while the update is installed.
  step "a session without the shell's scope calls {string} while an update that marks it exec is installed",
       context do
    host = Process.whereis(HalC2.Plugins)
    :ok = :sys.suspend(host)
    :erlang.trace(host, true, [:receive])
    me = self()
    caller = spawn(fn -> send(me, {:swap_answered, swap_call(@operator)}) end)

    assert_receive {:trace, ^host, :receive,
                    {:"$gen_call", {^caller, _}, {:context, "swapper", "swap", false}}}

    :erlang.trace(host, false, [:receive])
    true = :erlang.suspend_process(caller)
    :ok = :sys.resume(host)

    context = context |> swap_package("2", ["swap"]) |> Fixtures.rescan()
    true = :erlang.resume_process(caller)
    assert_receive {:swap_answered, reply}, 10_000
    Map.put(context, :reply, reply)
  end

  step "the call is answered by the version it was let run under", context do
    assert {:ok, "swap 1"} = context.reply
    assert %{"version" => "1", "reloadError" => error} = Fixtures.entry("swapper")
    assert error =~ "terminal:operate"
    context
  end

  step "the update loads once the call is done", context do
    context = Fixtures.rescan(context)
    assert %{"version" => "2", "reloadError" => nil} = Fixtures.entry("swapper")
    context
  end

  step "the session's next {string} call is refused for want of the shell's scope", context do
    assert {:error, %{"_tag" => "EnvironmentScopeRequiredError"}} = swap_call(@operator)
    assert {:ok, "swap 2"} = swap_call(@operator ++ ["terminal:operate"])
    context
  end

  step "a client writes the settings document with {string} turned off and granted more",
       %{args: [id]} = context do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    edited =
      settings
      |> put_in(["plugins", id, "enabled"], false)
      |> update_in(["plugins", id, "granted"], &Enum.uniq((&1 || []) ++ ["slack:write"]))

    {reply, context} =
      World.call(context, "hal-c2.writeSettings", %{"settings" => edited, "version" => version})

    context
    |> Map.put(:reply, reply)
    |> Map.put(:plugin, id)
    |> Map.put(:granted_before, Fixtures.entry(id)["granted"])
  end

  step "the write is refused, naming the calls that change plugins", context do
    assert {:error, message, %{"_tag" => "ServerSettingsError"}} = context.reply
    assert message =~ "plugins.disable"
    context
  end

  step "{string} still runs with what it was granted", %{args: [id]} = context do
    assert %{"status" => "running", "enabled" => true} = entry = Fixtures.entry(id)
    assert entry["granted"] == context.granted_before
    refute "slack:write" in (HalC2.Settings.settings()["plugins"][id]["granted"] || [])
    context
  end

  step "the user saves a token for {string}", %{args: [id]} = context do
    context = Fixtures.install(context, id)

    {_, context} =
      World.call!(context, "plugins.saveSettings", %{
        "id" => id,
        "settings" => %{"baseUrl" => "https://git.example.com", "token" => "gt-secret-123"}
      })

    Map.put(context, :plugin, id)
  end

  step "the token is stored in the MC's secrets", context do
    [secret] = Path.wildcard(Path.join([context.mc.home, "secrets", "plugin-*.bin"]))
    assert File.read!(secret) == "gt-secret-123"
    assert File.stat!(secret).mode |> Bitwise.band(0o777) == 0o600
    refute File.read!(Path.join(context.mc.home, "settings.json")) =~ "gt-secret-123"
    context
  end

  step "clients only see that a token is set", context do
    {listing, context} = World.call!(context, "plugins.list")
    {settings, context} = World.call!(context, "server.getSettings")

    assert %{"token" => "••••••", "baseUrl" => "https://git.example.com"} =
             Enum.find(listing["plugins"], &(&1["id"] == context.plugin))["settings"]

    assert get_in(settings, ["plugins", context.plugin, "settings", "token"]) == "••••••"
    refute inspect({listing, settings}) =~ "gt-secret-123"
    context
  end

  step "the user changes a setting of {string} on the first client", %{args: [id]} = context do
    context = Fixtures.install(context, id)

    second =
      Mc.sub(World.client(context, "second"), 1, %{
        "type" => "config",
        "mc" => Atom.to_string(node())
      })

    {_, second} = Mc.await(second, &(&1["t"] == "config" and &1["id"] == 1))
    context = World.put_client(context, "second", second)

    {_, context} =
      World.call!(
        context,
        "plugins.saveSettings",
        %{"id" => id, "settings" => %{"baseUrl" => "https://git.acme.dev"}},
        "first"
      )

    Map.put(context, :plugin, id)
  end

  step "the second client shows the new setting", context do
    {_, second} =
      Mc.await(
        World.client(context, "second"),
        &(&1["t"] == "config.settings" and
            get_in(&1, ["settings", "plugins", context.plugin, "settings", "baseUrl"]) ==
              "https://git.acme.dev")
      )

    World.put_client(context, "second", second)
  end

  step ~r/^the notification channel "(?<id>[^"]+)" takes new settings while it runs$/,
       %{args: [id]} = context do
    context
    |> Fixtures.install(id, live_source(id))
    |> configure(id, %{"topic" => "builds"})
    |> Fixtures.enable(id)
  end

  step ~r/^"(?<id>[^"]+)" holds a notification it has not delivered yet$/,
       %{args: [id]} = context do
    pid = Process.whereis(Fixtures.module(id))
    GenServer.cast(pid, {:hold, "Turn finished"})
    assert %{held: ["Turn finished"]} = :sys.get_state(pid)
    context
  end

  step "the user saves a new topic for {string}", %{args: [id]} = context do
    Fixtures.probe()
    before = Process.whereis(Fixtures.module(id))

    {_, context} =
      World.call!(context, "plugins.saveSettings", %{
        "id" => id,
        "settings" => %{"topic" => "deploys"}
      })

    Map.merge(context, %{plugin: id, before: before})
  end

  step ~r/^"(?<id>[^"]+)" is not restarted$/, %{args: [id]} = context do
    # A restart starts the plugin before the save answers.
    refute_received {:plugin_started, ^id, _}
    assert Process.whereis(Fixtures.module(id)) == context.before
    assert %{"status" => "running", "restarts" => 0} = Fixtures.entry(id)
    context
  end

  step "it delivers the held notification to the new topic", context do
    send(context.before, :deliver)
    assert_receive {:delivered, "Turn finished", "deploys"}, 2_000
    context
  end

  step ~r/^"(?<id>[^"]+)" is restarted with the new topic$/, %{args: [id]} = context do
    assert_received {:plugin_started, ^id, pid}
    assert pid != context.before and Process.whereis(Fixtures.module(id)) == pid
    assert %{"topic" => "deploys"} = :sys.get_state(pid)
    context
  end

  # --- reloading -------------------------------------------------------------------------

  step ~r/^a new version of "(?<id>[^"]+)" is placed in the plugins directory and the MC reloads$/,
       %{args: [id]} = context do
    context = bystander(context, id)
    File.write!(Fixtures.path(context, id), Fixtures.source(id, "2.0.0"))
    {_, context} = World.call!(context, "plugins.rescan")
    Map.merge(context, %{plugin: id, plugins_pid: Process.whereis(HalC2.Plugins)})
  end

  step ~r/^"(?<id>[^"]+)" runs the new version without an MC restart$/,
       %{args: [id]} = context do
    assert %{"status" => "running", "version" => "2.0.0"} = Fixtures.entry(id)
    assert GenServer.call(Fixtures.module(id), :version) == "2.0.0"
    assert Process.whereis(HalC2.Plugins) == context.plugins_pid
    context
  end

  step "plugins that did not change keep running untouched", context do
    {other, pid} = context.bystander
    assert Process.whereis(Fixtures.module(other)) == pid
    assert %{"status" => "running", "version" => "1.0.0"} = Fixtures.entry(other)
    context
  end

  @tally Module.concat(HalC2.Steps.Plugins, Tally)

  # A package that counts, holding its count as `state`. `gate` is the port its last
  # source waits at as it compiles (`HalC2.Test.CloneGate`), once the rest is made.
  defp tally_package(context, version, state, gate \\ nil) do
    dir = Path.join([context.mc.home, "plugins", "tally"])
    File.rm_rf!(dir)
    File.mkdir_p!(Path.join(dir, "mc"))

    File.write!(
      Path.join(dir, "plugin.json"),
      JSON.encode!(%{
        "id" => "tally",
        "name" => "Tally",
        "version" => version,
        "description" => "A package that counts.",
        "apiVersion" => 1
      })
    )

    File.write!(Path.join([dir, "mc", "a.ex"]), """
    defmodule #{inspect(@tally)} do
      @behaviour HalC2.Plugins.Extension
      use GenServer
      def start_link(_settings), do: GenServer.start_link(__MODULE__, 0, name: __MODULE__)
      def init(n), do: {:ok, #{state}}
      def handle_call(:count, _from, #{state}) do
        n = n + 1
        {:reply, [#{inspect(version)}, n], #{state}}
      end
      def call("count", _input, _context), do: {:ok, GenServer.call(__MODULE__, :count)}
    end
    """)

    if gate do
      File.write!(Path.join([dir, "mc", "b.ex"]), """
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, #{gate}, [:binary, active: false])
      :ok = :gen_tcp.send(socket, "tally\\n")
      {:ok, "ok\\n"} = :gen_tcp.recv(socket, 0)
      """)
    end

    context
  end

  defp count(context),
    do: World.call!(context, "plugins.call", %{"id" => "tally", "method" => "count"})

  step "a running plugin that has counted to {int}, in a shape its next version does not know",
       %{args: [n]} = context do
    context =
      context |> Fixtures.ensure() |> tally_package("1", "{:count, n}") |> Fixtures.rescan()

    context = Fixtures.enable(context, "tally")

    context =
      for i <- 1..n, reduce: context do
        context ->
          assert {["1", ^i], context} = count(context)
          context
      end

    running = Process.whereis(@tally)
    Map.merge(context, %{running_pid: running, monitor: Process.monitor(running)})
  end

  step "its next version is installed and is still compiling", context do
    port = CloneGate.listen()
    context = tally_package(context, "2", "%{n: n}", port)
    installed = Task.async(fn -> HalC2.Plugins.handle("rescan", %{}) end)
    Map.merge(context, %{installed: installed, gate: CloneGate.await("tally", 60_000)})
  end

  step "the plugin counts to {int} as its old version, in the process it ran in",
       %{args: [n]} = context do
    assert GenServer.call(context.running_pid, :count) == ["1", n]
    assert Process.whereis(@tally) == context.running_pid
    assert %{"status" => "running", "version" => "1"} = Fixtures.entry("tally")
    context
  end

  step "once the update has compiled, that process is stopped and the new version counts from {int}",
       %{args: [n], running_pid: running, monitor: monitor} = context do
    refute_received {:DOWN, ^monitor, _, _, _}
    CloneGate.release(context.gate, "ok")
    assert {:ok, _} = Task.await(context.installed, 60_000)
    # Stopped, not crashed.
    assert_receive {:DOWN, ^monitor, _, ^running, :shutdown}

    assert %{"status" => "running", "version" => "2", "restarts" => 0, "reloadError" => nil} =
             Fixtures.entry("tally")

    assert {["2", ^n], context} = count(context)
    context
  end

  step ~r/^a new version of "(?<id>[^"]+)" that fails to load is placed in the plugins directory$/,
       %{args: [id]} = context do
    running = Process.whereis(Fixtures.module(id))
    File.write!(Fixtures.path(context, id), unloadable(id, "2.0.0"))
    {_, context} = World.call!(context, "plugins.rescan")
    Map.merge(context, %{plugin: id, running_pid: running})
  end

  step ~r/^the MC keeps running the old version of "(?<id>[^"]+)"$/, %{args: [id]} = context do
    assert Process.whereis(Fixtures.module(id)) == context.running_pid
    assert GenServer.call(Fixtures.module(id), :version) == "1.0.0"
    assert %{"status" => "running", "version" => "1.0.0"} = Fixtures.entry(id)
    context
  end

  step "the failed reload is reported", context do
    assert Fixtures.entry(context.plugin)["reloadError"] =~ "undefined function"
    context
  end

  step ~r/^"(?<id>[^"]+)" is removed from the plugins directory and the MC rescans$/,
       %{args: [id]} = context do
    running = Process.whereis(Fixtures.module(id))
    File.rm!(Fixtures.path(context, id))
    {_, context} = World.call!(context, "plugins.rescan")
    Map.put(context, :running_pid, running)
  end

  step ~r/^"(?<id>[^"]+)" is stopped and no longer listed$/, %{args: [id]} = context do
    refute Process.alive?(context.running_pid)
    {%{"plugins" => plugins}, context} = World.call!(context, "plugins.list")
    refute Enum.any?(plugins, &(&1["id"] == id))
    context
  end

  # --- contributions ---------------------------------------------------------------------

  step "the git host plugin {string} is enabled with a base URL", %{args: [id]} = context do
    context |> Fixtures.install(id) |> configure(id) |> Fixtures.enable(id)
  end

  step "a project whose remote is on that host", context do
    context = World.create_project(context, "shop")

    World.git!(
      context.projects["shop"].root,
      ~w(remote add origin https://git.example.com/acme/shop.git)
    )

    context
  end

  step "the user opens the pull requests for the project", context do
    {reply, context} =
      World.call(context, "pullRequests.list", %{"projectId" => context.projects["shop"].id})

    Map.put(context, :reply, reply)
  end

  step "the pull requests come from {string}", %{args: [id]} = context do
    assert {:ok, %{"entries" => [entry], "errors" => [], "providers" => providers}} =
             context.reply

    assert %{
             "provider" => ^id,
             "number" => 7,
             "repository" => "acme/shop",
             "host" => "git.example.com"
           } =
             entry

    assert entry["url"] == "https://git.example.com/acme/shop/pulls/7"
    assert Enum.any?(providers, &(&1["host"] == "git.example.com" and &1["kind"] == id))
    context
  end

  step "the user picks {string} for text generation", %{args: [id]} = context do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    selection = %{"instanceId" => id, "model" => "llama-3"}

    {_, context} =
      World.call!(context, "hal-c2.writeSettings", %{
        "settings" => Map.put(settings, "textGenerationModelSelection", selection),
        "version" => version
      })

    context
  end

  step "a thread needs a title", context do
    context = context |> Turns.providers() |> World.create_project("shop")
    thread_id = "th-title-#{System.unique_integer([:positive])}"

    {_, context} =
      World.call!(context, "orchestration.launchThread", %{
        "commandId" => "cmd-#{thread_id}",
        "threadId" => thread_id,
        "projectId" => context.projects["shop"].id,
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "generateTitle" => true,
        "initialMessage" => %{
          "messageId" => "m1",
          "text" => "fix the checkout",
          "attachments" => []
        }
      })

    Map.put(context, :thread, thread_id)
  end

  step "{string} writes the title", %{args: [id]} = context do
    World.await_row(context.thread, &(&1["title"] == "Written by #{id}"))
    context
  end

  step ~r/^an agent starts a turn in (?:a project that allows MCP|that project)$/, context do
    agent_turn(context)
  end

  step ~r/^the agent can call the "(?<id>[^"]+)" tools$/, %{args: [_id]} = context do
    names = tool_names(context)
    assert "jira_search" in names
    assert Enum.all?(HalC2.Mcp.Tools.list(), &(&1["name"] in names))

    assert %{"structuredContent" => %{"site" => "https://acme.atlassian.net", "issues" => [_]}} =
             mcp(context, "tools/call", %{
               "name" => "jira_search",
               "arguments" => %{"query" => "checkout"}
             })

    context
  end

  step "the agent searches Jira for {string}", %{args: [query]} = context do
    answer =
      mcp(context, "tools/call", %{"name" => "jira_search", "arguments" => %{"query" => query}})

    Map.put(context, :tool_answer, answer)
  end

  step ~r/^the tool fails from "(?<id>[^"]+)" with the code "(?<code>[^"]+)" and the details (?<details>.+)$/,
       %{args: [id, code, details]} = context do
    assert %{"isError" => true, "content" => [%{"type" => "text", "text" => text}]} =
             context.tool_answer

    failure = JSON.decode!(text)
    assert %{"_tag" => "OrchestratorMcpFailure", "code" => ^code, "plugin" => ^id} = failure
    assert is_binary(failure["message"]) and failure["message"] != ""

    if details == "none",
      do: refute(Map.has_key?(failure, "details")),
      else: assert(failure["details"] == JSON.decode!(details))

    if code == "plugin_failed", do: assert(failure["message"] =~ "#{id}: ")
    context
  end

  step "the project has MCP turned off", context do
    context = World.create_project(context, "shop")
    project = context.projects["shop"].id
    {settings, version} = HalC2.Settings.get()

    overrides =
      Map.put(settings["projectSettingsOverrides"] || %{}, project, %{
        "enableAgentBrowserAccess" => false
      })

    {:ok, _} =
      HalC2.Settings.put(Map.put(settings, "projectSettingsOverrides", overrides), version)

    context
  end

  step ~r/^no "(?<id>[^"]+)" tools are offered$/, %{args: [_id]} = context do
    # The whole hal-c2 MCP server, tool packs included, is kept from the agent.
    assert context.mcp == nil
    assert HalC2.Plugins.tools() != []
    context
  end

  # A new turn's agent in "shop": the MCP server its runtime would hand it (`HalC2.Mcp.for_agent/2`).
  defp agent_turn(context) do
    Mc.ensure(HalC2.Mcp)

    context =
      if context[:projects]["shop"], do: context, else: World.create_project(context, "shop")

    context = World.create_thread(context, "Agent #{System.unique_integer([:positive])}", "shop")
    thread_id = context.threads |> Map.values() |> List.last()
    Map.put(context, :mcp, HalC2.Mcp.for_agent(thread_id, "codex"))
  end

  defp tool_names(context), do: Enum.map(mcp(context, "tools/list")["tools"], & &1["name"])

  defp mcp(context, method, params \\ %{}) do
    %{authorization: "Bearer " <> token} = context.mcp
    body = %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}

    {200, %{"result" => result}} =
      Mc.http(context.mc, :post, "/mcp", bearer: token, json: body)

    result
  end

  # --- environments --------------------------------------------------------------------

  step "two environments each have the plugin {string} installed", %{args: [id]} = context do
    context |> Fixtures.install(id) |> Fixtures.install_on_peer(id)
  end

  step "the user enables {string} on the first environment", %{args: [id]} = context do
    {_, context} = World.call!(context, "plugins.enable", %{"id" => id})
    context
  end

  step "{string} runs on the first environment", %{args: [id]} = context do
    assert %{"status" => "running", "enabled" => true} = Fixtures.entry(id)
    assert is_pid(Process.whereis(Fixtures.module(id)))
    context
  end

  step "{string} stays disabled on the second environment", %{args: [id]} = context do
    {plugins, context} = Fixtures.list(context, context.peer_environment)
    assert %{"status" => "disabled", "enabled" => false} = Enum.find(plugins, &(&1["id"] == id))
    assert :erpc.call(context.peer, Process, :whereis, [Fixtures.module(id)]) == nil
    context
  end

  step "two MCs are connected in a cluster", context do
    context = Fixtures.peer(context)
    assert context.peer in :erlang.nodes()
    context
  end

  step "only the second MC has the plugin {string}", %{args: [id]} = context do
    context |> Fixtures.install_on_peer(id) |> Map.put(:plugin, id)
  end

  step "the user lists plugins for each environment", context do
    {local, context} = Fixtures.list(context, context.mc.environment)
    {remote, context} = Fixtures.list(context, context.peer_environment)
    Map.put(context, :listings, %{first: local, second: remote})
  end

  step "{string} is listed for the second environment only", %{args: [id]} = context do
    refute Enum.any?(context.listings.first, &(&1["id"] == id))
    assert %{"status" => "disabled"} = Enum.find(context.listings.second, &(&1["id"] == id))
    context
  end

  # --- notifications ---------------------------------------------------------------------

  step "a turn finishes while no client is focused on the thread", context do
    Fixtures.probe()
    context = context |> World.create_project("shop") |> Turns.providers()
    {thread_id, context} = Turns.send_first(context, "codex", "hello")
    Turns.await_runs(thread_id, ["completed"])
    refute HalC2.BackgroundPolicy.watched?(thread_id)
    Map.put(context, :thread_id, thread_id)
  end

  step "{string} delivers the notification", %{args: [id]} = context do
    thread_id = context.thread_id

    assert_receive {:notified, ^id,
                    %{
                      "type" => "turn.finished",
                      "threadId" => ^thread_id,
                      "status" => "completed"
                    }, _settings},
                   2_000

    context
  end

  # --- helpers ---------------------------------------------------------------------------

  # Notification channel `id` that takes saved settings while it runs: it holds
  # notifications until told to deliver them, to the topic it has then.
  defp live_source(id) do
    """
    defmodule #{inspect(Fixtures.module(id))} do
      @behaviour HalC2.Plugins.NotificationChannel
      use GenServer

      def manifest do
        %{id: #{inspect(id)}, name: "Ntfy", version: "1.0.0", api_version: 1,
          settings: [%{key: "topic", label: "Topic"}], permissions: []}
      end

      def start_link(settings), do: GenServer.start_link(__MODULE__, settings, name: __MODULE__)
      def settings_changed(pid, settings, _old), do: GenServer.call(pid, {:settings, settings})
      def notify(_notification, _settings), do: :ok

      def init(settings) do
        if probe = Process.whereis(:hal_c2_plugin_probe), do: send(probe, {:plugin_started, #{inspect(id)}, self()})
        {:ok, %{settings: settings, held: []}}
      end

      def handle_call({:settings, settings}, _from, state), do: {:reply, :ok, %{state | settings: settings}}
      def handle_cast({:hold, notification}, state), do: {:noreply, %{state | held: [notification | state.held]}}

      def handle_info(:deliver, state) do
        probe = Process.whereis(:hal_c2_plugin_probe)
        for notification <- state.held, do: send(probe, {:delivered, notification, state.settings["topic"]})
        {:noreply, %{state | held: []}}
      end
    end
    """
  end

  defp configure(context, id, settings \\ nil) do
    settings =
      settings ||
        case id do
          "jira-tools" -> %{"siteUrl" => "https://acme.atlassian.net"}
          "gitea" -> %{"baseUrl" => "https://git.example.com"}
          _ -> nil
        end

    if settings do
      {_, context} =
        World.call!(context, "plugins.saveSettings", %{"id" => id, "settings" => settings})

      context
    else
      context
    end
  end

  # Another enabled plugin, kept in the context as `:bystander` (`{id, pid}`).
  defp bystander(context, id) do
    other = if id == "gitea", do: "local-llama", else: "gitea"
    context = context |> Fixtures.install(other) |> configure(other) |> Fixtures.enable(other)
    Map.merge(context, %{bystander: {other, Process.whereis(Fixtures.module(other))}, plugin: id})
  end

  defp running_thread(context) do
    context = context |> World.create_project("shop") |> Turns.providers()
    {thread_id, context} = Turns.send_first(context, "codex", "wait for it")
    [run] = Turns.await_runs(thread_id, ["running"])
    [{session, _}] = Registry.lookup(HalC2.Codex.Registry, thread_id)
    Map.put(context, :running, %{thread: thread_id, run: run["id"], session: session})
  end

  # Crashes the plugin's process; returns the pid that crashed.
  defp crash(id) do
    pid = Process.whereis(Fixtures.module(id))
    GenServer.cast(pid, :crash)
    pid
  end

  # One crash more than the plugin's supervisor restarts in its window.
  defp crash_repeatedly(context, id) do
    context = context |> Fixtures.install(id) |> Fixtures.enable(id)
    Fixtures.probe()
    HalC2.Plugins.subscribe(self())

    for _ <- 1..3 do
      crash(id)
      assert_receive {:plugin_started, ^id, _}, 2_000
    end

    crash(id)
    Map.merge(context, %{plugin: id, plugins_pid: Process.whereis(HalC2.Plugins)})
  end

  # The listing of `id` once it satisfies `fun`, from `HalC2.Plugins` pushes.
  defp await_plugin(id, fun) do
    entry = Fixtures.entry(id)

    if fun.(entry) do
      entry
    else
      receive do
        {:hal_c2_plugins, _mc, list} ->
          entry = Enum.find(list, &(&1["id"] == id))
          if fun.(entry), do: entry, else: await_plugin(id, fun)
      after
        2_000 -> flunk("#{id} never became as expected: #{inspect(entry)}")
      end
    end
  end

  # Plugin `id` at `version` with a call that does not compile.
  defp unloadable(id, version) do
    String.replace(
      Fixtures.source(id, version),
      "  def start_link(settings)",
      "  def broken, do: not_defined_anywhere()\n\n  def start_link(settings)"
    )
  end
end
