defmodule HalC2.Steps.Plugins.PluginSandbox do
  @moduledoc """
  Steps for features/plugins/plugin-sandbox.feature: the "pure-probe" package of
  features/flows/sandbox.feature on a machine whose bubblewrap is refused user
  namespaces (the fake `bwrap` of "this machine blocks unprivileged user namespaces").
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Plugins.Sandbox
  alias HalC2.Steps.Plugins.Fixtures

  defp sum(id), do: Sandbox.run_node(id, "PureProbe.Sum", %{"a" => 1}, %{"b" => 1}, %{})

  step "{string} is marked as unable to start its sandbox, saying the machine's AppArmor blocks user namespaces",
       %{args: [id]} = context do
    assert %{"id" => ^id, "sandboxed" => true, "sandboxError" => why} = context.plugin_entry
    assert why =~ "bwrap: setting up uid map: Permission denied"
    assert why =~ "AppArmor"
    assert why =~ "kernel.apparmor_restrict_unprivileged_userns=0"
    context
  end

  step "the node {string} of {string} fails saying its sandbox needs unprivileged user namespaces",
       %{args: [_type, id]} = context do
    assert {:error, why} = sum(id)
    assert why =~ "#{id}'s sandbox cannot start: "
    assert why =~ "needs unprivileged user namespaces"
    context
  end

  step "the node fails saying its sandbox needs unprivileged user namespaces", context do
    assert {:error, why} = context.result
    assert why =~ "#{context.plugin}'s sandbox cannot start: "
    assert why =~ "needs unprivileged user namespaces"
    context
  end

  step "the user follows the plugin list", context do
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
    assert HalC2.Plugins.run_node(type, %{"a" => 1}, %{"b" => 1}, %{}) == {:ok, %{"sum" => 2}}
    context
  end

  # The same bwrap now hands its arguments to the real one: the refusal the MC kept
  # must be asked again for the plugin to run.
  step "the user lets bubblewrap create user namespaces on this machine", context do
    real = System.find_executable("bwrap") || flunk("this machine has no bubblewrap")
    File.write!(context.fake_bwrap, "#!/bin/sh\nexec '#{real}' \"$@\"\n")
    context
  end

  step "once the user lists the plugins, {string} is not marked as unable to start its sandbox",
       %{args: [id]} = context do
    {plugins, context} = Fixtures.list(context, context.mc.environment)
    assert %{"sandboxed" => true, "sandboxError" => nil} = Enum.find(plugins, &(&1["id"] == id))
    context
  end
end
