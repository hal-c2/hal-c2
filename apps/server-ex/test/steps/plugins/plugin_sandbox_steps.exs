defmodule HalC2.Steps.Plugins.PluginSandbox do
  @moduledoc """
  Steps for features/plugins/plugin-sandbox.feature: the "pure-probe" package of
  features/flows/sandbox.feature on a machine whose bubblewrap is refused user
  namespaces (the fake `bwrap` of "this machine blocks unprivileged user namespaces").
  """
  use Cucumber.StepDefinition
  import HalC2.Test.Shell, only: [sh: 1]
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.Fixtures

  # As a flow runs a plugin's node (`HalC2.Flows.NodeTypes.run/4`), once the host has the
  # receipt of the sandbox's first boot.
  defp run(type) do
    [id | _] = String.split(type, ".")
    first_boot(id)
    HalC2.Plugins.run_node(type, %{"a" => 1}, %{"b" => 1}, %{})
  end

  # Once the host has the receipt of plugin `id`'s sandbox's first boot (`{:sandbox_down, ...}`
  # on a machine that refuses it): the sandbox sends it from the boot it runs before any
  # message, so its answer to `:sys` comes after, and the host's after it handled it.
  defp first_boot(id) do
    :sys.get_state(sandbox(id))
    :sys.get_state(HalC2.Plugins)
  end

  defp sandbox(id), do: {:via, Registry, {HalC2.Plugins.Sandbox.Registry, id}}

  step "{string} is marked as unable to start its sandbox, saying the machine's AppArmor blocks user namespaces",
       %{args: [id]} = context do
    assert %{"id" => ^id, "sandboxed" => true, "sandboxError" => why} = context.plugin_entry
    assert why =~ "bwrap: setting up uid map: Permission denied"
    assert why =~ "AppArmor"
    assert why =~ "kernel.apparmor_restrict_unprivileged_userns=0"
    context
  end

  step "the node {string} of {string} fails saying its sandbox needs unprivileged user namespaces",
       %{args: [type, id]} = context do
    assert {:error, why} = run("#{id}.#{type}")
    assert why =~ "#{id}'s sandbox cannot start: "
    assert why =~ "needs unprivileged user namespaces"
    context
  end

  step "a flow runs the node {string}", %{args: [type]} = context do
    Map.put(context, :result, run(type))
  end

  step "the node fails saying its sandbox needs unprivileged user namespaces", context do
    assert {:error, why} = context.result
    assert why =~ "#{context.plugin}'s sandbox cannot start: "
    assert why =~ "needs unprivileged user namespaces"
    context
  end

  # Listing the plugins asks a refused sandbox to boot again at most once a minute
  # (`HalC2.Plugins.Sandbox.wake/1`), and the listing as the package was enabled has
  # spent that minute whenever the first boot's refusal reached the host before it. The
  # sandbox's last wake moves a minute back, once it has handled every wake asked so far.
  step "a minute later the user follows the plugin list", context do
    :sys.replace_state(sandbox(context.plugin), fn
      %{woken_at: nil} = state -> state
      state -> %{state | woken_at: state.woken_at - 60_000}
    end)

    HalC2.Plugins.subscribe(self())
    context
  end

  # The push the sandbox's boot sends, its receipt; the listing the subscription answered
  # was made before the boot.
  step "the plugin list is pushed with {string} no longer marked as unable to start its sandbox",
       %{args: [id]} = context do
    assert %{"sandboxed" => true} = pushed(id, &(&1["sandboxError"] == nil))
    context
  end

  defp pushed(id, fun) do
    receive do
      {:hal_c2_plugins, _mc, plugins} ->
        entry = Enum.find(plugins, &(&1["id"] == id))
        if entry && fun.(entry), do: entry, else: pushed(id, fun)
    after
      10_000 -> flunk("no listing of #{id} as expected was pushed")
    end
  end

  step "a flow's node {string} runs", %{args: [type]} = context do
    assert run(type) == {:ok, %{"sum" => 2}}
    context
  end

  # The same bwrap now hands its arguments to the real one: the refusal the MC kept
  # must be asked again for the plugin to run. The machine is fixed after the plugin's
  # sandbox was refused, not while its first boot is still asking bwrap.
  step "the user lets bubblewrap create user namespaces on this machine", context do
    first_boot(context.plugin)
    real = System.find_executable("bwrap") || flunk("this machine has no bubblewrap")
    File.write!(context.fake_bwrap, "#!/bin/sh\nexec #{sh(real)} \"$@\"\n")
    context
  end

  step "once the user lists the plugins, {string} is not marked as unable to start its sandbox",
       %{args: [id]} = context do
    {plugins, context} = Fixtures.list(context, context.mc.environment)
    assert %{"sandboxed" => true, "sandboxError" => nil} = Enum.find(plugins, &(&1["id"] == id))
    context
  end
end
