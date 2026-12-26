defmodule HalC2.Steps.Plugins.AcpProviderPackages do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  Steps for `features/plugins/acp-provider-packages.feature`.

  An instance is saved as a settings document written before its driver had a
  plugin package of its own: a `providerInstances` entry naming the driver,
  enabled, with its config. Its agent is the scripted fake for its protocol
  (`HalC2.Test.FakeAcp`'s scripts: ACP, Pi RPC or the Muse host), which the
  instance's command is pointed at, so no provider CLI runs for real.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.{Fixtures, Turns}
  alias HalC2.Test.{FakeAcp, Mc}
  alias HalC2.Test.Mc.World

  @support Path.expand("../../support", __DIR__)

  # The instance saved for each driver, and the config it was saved with.
  defp instance("acpRegistry"), do: "acme"
  defp instance(driver), do: "#{driver}_work"

  defp config("acpRegistry", _bin), do: %{"agentId" => "acme"}
  defp config("cursor", _bin), do: %{}

  defp config("antigravity", bin),
    do: %{"authMethod" => "gemini-api-key", "apiKey" => "gemini-key", "binaryPath" => bin}

  defp config(_driver, bin), do: %{"binaryPath" => bin}

  defp script("pi"), do: {Path.join(@support, "fake_pi_rpc.py"), FakeAcp.pi_turns()}
  defp script("muse"), do: {Path.join(@support, "fake_muse_msp.py"), []}
  defp script(_driver), do: {Path.join(@support, "fake_acp_scripted.py"), FakeAcp.turns()}

  # What the fake agent says beyond its turns: Antigravity signs in with the
  # method the instance was saved with (`fake_google_auth.py`).
  defp agent("antigravity"),
    do: %{
      "authMethods" => [%{"id" => "gemini-api-key", "name" => "Gemini API key"}],
      "googleAuth" => true
    }

  defp agent(_driver), do: %{}

  # Antigravity runs its executable by its own name, with Google's harness
  # beside it (`HalC2.Acp.Antigravity.resolve/1`).
  defp binary("antigravity"), do: "agy_acp_server.par"
  defp binary(driver), do: driver

  defp harness("antigravity", dir) do
    harness = Path.join(dir, "localharness_external")
    File.write!(harness, "#!/bin/sh\nexit 0\n")
    File.chmod!(harness, 0o755)
  end

  defp harness(_driver, _dir), do: :ok

  # The command the instance starts: its own, through the driver's launch
  # (Antigravity's sets up the instance's Google profile and credentials),
  # or the fake in place of the CLI the others would look up.
  defp override(%{"driver" => "antigravity"}, _id, _bin) do
    World.put_app_env(:antigravity_platform, {"linux", "x64"})
  end

  defp override(_saved, id, bin) do
    commands = Application.get_env(:hal_c2, :acp_commands, %{})
    Application.put_env(:hal_c2, :acp_commands, Map.put(commands, id, [bin]))
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :acp_commands) end)
  end

  # The fake agent for `driver`, as an executable wrapper; its path.
  defp fake(context, driver) do
    {script, turns} = script(driver)
    dir = Mc.tmp_dir(context.mc, "fake-#{instance(driver)}")
    config = Map.put(agent(driver), "turns", turns)
    File.write!(Path.join(dir, "config.json"), JSON.encode!(config))
    bin = Path.join([dir, "bin", binary(driver)])
    File.mkdir_p!(Path.dirname(bin))
    harness(driver, Path.dirname(bin))

    File.write!(bin, """
    #!/bin/sh
    export FAKE_DIR=#{sh(dir)} FAKE_BIN="$0"
    exec python3 -u #{sh(script)} "$@"
    """)

    File.chmod!(bin, 0o755)
    bin
  end

  step "a {string} provider instance saved before its driver became a plugin",
       %{args: [driver]} = context do
    context = context |> Turns.providers() |> World.create_project("shop")
    FakeAcp.services()
    id = instance(driver)
    bin = fake(context, driver)
    saved = %{"driver" => driver, "enabled" => true, "config" => config(driver, bin)}

    override(saved, id, bin)
    ExUnit.Callbacks.on_exit(fn -> HalC2.Acp.forget(id) end)

    FakeAcp.settings(fn settings ->
      put_in(settings, [Access.key("providerInstances", %{}), id], saved)
    end)

    Map.merge(context, %{driver: driver, instance: id, saved: saved})
  end

  step "the MC starts with the bundled plugin package {string}", %{args: [id]} = context do
    context = Fixtures.ensure(context)
    assert %{"source" => "bundled", "status" => "running"} = Fixtures.entry(id)
    context
  end

  step "the instance is offered with its settings as saved", context do
    saved = get_in(HalC2.Settings.settings(), ["providerInstances", context.instance])

    # A key is kept apart from the settings: they say only that there is one.
    if key = context.saved["config"]["apiKey"] do
      assert HalC2.Settings.instance_setting(context.instance, "apiKey") == key
      assert saved == put_in(context.saved, ["config", "apiKey"], "••••••")
    else
      assert saved == context.saved
    end

    assert %{"driver" => driver, "enabled" => true} =
             FakeAcp.find(HalC2.Environment.providers(), context.instance)

    assert driver == context.driver
    context
  end

  step "a new turn on the instance starts", context do
    instance = context.instance
    {thread_id, context} = Turns.send_first(context, instance, "hello")

    run =
      World.await_stream(thread_id, fn state ->
        Enum.find(Turns.runs(state), &(&1["status"] in ~w(running completed failed)))
      end)

    assert %{"providerInstanceId" => ^instance} = run
    assert run["status"] != "failed", "the turn failed: #{inspect(run)}"
    context
  end

  step "a new turn on the instance is refused naming the missing provider", context do
    instance = context.instance

    context =
      World.create_thread(context, "Waits", "shop", %{"modelSelection" => model(instance)})

    thread_id = World.thread_id(context, "Waits")
    {reply, context} = World.dispatch(context, Turns.message(thread_id, "m1", "carry on"))
    assert {:error, message, _} = reply
    assert message =~ ~s("#{instance}" is not available on this MC)
    assert Turns.runs(HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id))) == []
    context
  end

  step "the {string} driver is not offered as a provider", %{args: [driver]} = context do
    refute Enum.any?(HalC2.Environment.providers(), &(&1["driver"] == driver))
    context
  end

  defp model(instance), do: %{"instanceId" => instance, "model" => "fake/one"}
end
