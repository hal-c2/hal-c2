defmodule HalC2.Steps.Settings.ManagedPolicy do
  @moduledoc """
  The policy an administrator put on the scenario's machine (`HalC2.Test.Policy`), as the
  MC reads it when it starts and lays it over the settings it gives clients.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

  alias HalC2.Test.{Mc, Policy}
  alias HalC2.Test.Mc.World

  @browser_access "enableAgentBrowserAccess"
  @update_checks "enableProviderUpdateChecks"

  # --- a policy that stops the start --------------------------------------------------------

  step "the machine's managed policy is not valid JSON", context do
    path = Policy.deploy(context.mc.home, ~s({"schemaVersion": 1,))
    bad(context, [path, "it is not valid JSON"])
  end

  step "the machine's managed policy has a key this version does not know", context do
    path = Policy.deploy(context.mc.home, Policy.document(%{}, %{"newestLimit" => true}))
    bad(context, [path, "newestLimit is not a key this version of HAL-C2 knows"])
  end

  step "the machine's managed policy has a value of the wrong type", context do
    policy = Policy.document(%{@browser_access => {"yes", true}})
    path = Policy.deploy(context.mc.home, policy)
    bad(context, [path, "settings.#{@browser_access}.value must be true or false"])
  end

  step "the machine's managed policy is deployed both natively and as a file", context do
    policy = Policy.document(%{@browser_access => {false, true}})
    path = Policy.deploy(context.mc.home, policy)
    Policy.deploy_natively(policy)
    bad(context, ["the test's own store", "there is also a policy file at #{path}"])
  end

  defp bad(context, said), do: Map.put(context, :bad_policy, said)

  @doc "Starts an MC under the scenario's policy in a VM of its own, which it halts."
  def boot(context) do
    home = Path.join(context.mc.home, "under-policy")
    booted = HalC2.Test.OwnVm.boot(home, Policy.app_env())
    Map.merge(context, %{policy_home: home, policy_boot: booted})
  end

  step "it refuses to start and says what is wrong with the policy", context do
    {output, status} = context.policy_boot
    assert status == 77, output
    log = File.read!(Path.join([context.policy_home, "state", "logs", "server.log"]))

    for said <- ["cannot use the managed policy" | context.bad_policy] do
      assert output =~ said
      assert log =~ said
    end

    # Its one message, before anything started: no crash, and no state database made.
    refute output =~ ~r/failed_to_start_child|Kernel pid terminated|\*\* \(|started: /
    refute File.exists?(Path.join([context.policy_home, "data", "hal-c2.sqlite"]))
    context
  end

  # --- defaults -----------------------------------------------------------------------------

  step "the policy makes {string} off by default", %{args: ["Agent browser access"]} = context do
    under_policy(context, %{@browser_access => {false, false}})
  end

  step "the user has not chosen", context do
    refute Map.has_key?(saved(), @browser_access)
    context
  end

  step "\"Agent browser access\" is off", context do
    {settings, context} = read(context)
    assert settings[@browser_access] == false
    assert HalC2.Settings.settings()[@browser_access] == false
    context
  end

  step "the user turns it on", context do
    {{:ok, _}, context} = write(context, &Map.put(&1, @browser_access, true))
    context
  end

  step "it is on", context do
    {settings, context} = read(context)
    assert settings[@browser_access] == true
    assert HalC2.Settings.settings()[@browser_access] == true
    context
  end

  # --- locks --------------------------------------------------------------------------------

  # And the check for provider updates, which an agent's settings tool can change.
  step "the policy locks the approval mode to {string}", %{args: ["Ask"]} = context do
    context
    |> World.create_project("Shop")
    |> under_policy(%{
      "defaultRuntimeMode" => {"approval-required", true},
      @update_checks => {false, true}
    })
  end

  step "the user, for all projects sets it to something else", context do
    {reply, context} = write(context, &Map.put(&1, "defaultRuntimeMode", "full-access"))
    Map.put(context, :refused, managed(reply))
  end

  step "the user, in a project's overrides sets it to something else", context do
    project = World.project(context).id
    entry = %{"defaultRuntimeMode" => "full-access"}

    {reply, context} =
      write(context, &World.deep_merge(&1, %{"projectSettingsOverrides" => %{project => entry}}))

    Map.put(context, :refused, managed(reply))
  end

  # The settings tool takes no approval mode, locked or not. What it does take, the policy
  # refuses by who manages it, as it would the approval mode.
  step "an agent through MCP sets it to something else", context do
    tool = "hal_c2_environment_preferences_update"

    context =
      context
      |> World.create_thread("agent", nil, %{"runtimeMode" => "full-access"})
      |> World.running_turn("agent")

    unlocked = %{"newWorktreesStartFromOrigin" => false}
    assert {:ok, _} = World.mcp_tool(context, "agent", tool, unlocked)

    assert {:error, _, _} =
             World.mcp_tool(context, "agent", tool, %{"defaultRuntimeMode" => "full-access"})

    assert {:error, _, refusal} =
             World.mcp_tool(context, "agent", tool, %{@update_checks => true})

    assert HalC2.Settings.settings()[@update_checks] == false
    refute Map.has_key?(saved(), @update_checks)
    Map.put(context, :refused, refusal =~ "#{@update_checks} is managed by Acme")
  end

  step "the change is refused", context do
    assert context.refused
    context
  end

  step "the setting stays {string}", %{args: ["Ask"]} = context do
    {settings, context} = read(context)
    project = World.project(context).id
    assert settings["defaultRuntimeMode"] == "approval-required"
    assert HalC2.Settings.settings()["defaultRuntimeMode"] == "approval-required"
    assert HalC2.Settings.for_project(project)["defaultRuntimeMode"] == "approval-required"
    refute Map.has_key?(saved(), "defaultRuntimeMode")
    refute Map.has_key?(saved()["projectSettingsOverrides"][project] || %{}, "defaultRuntimeMode")
    context
  end

  # Whether `reply` is the refusal that names the setting and who manages it.
  defp managed(reply) do
    assert {:error, _, detail} = reply

    assert %{
             "_tag" => "ServerSettingsError",
             "operation" => "write-managed-setting",
             "managedSetting" => "defaultRuntimeMode",
             "managedBy" => "Acme"
           } = detail

    true
  end

  # --- removal ------------------------------------------------------------------------------

  step "the user chose a setting before the policy locked it", context do
    context = World.create_project(context, "Shop")
    project = World.project(context).id

    World.update_settings(context, %{
      "defaultRuntimeMode" => "auto-accept-edits",
      "projectSettingsOverrides" => %{project => %{"defaultRuntimeMode" => "full-access"}}
    })

    context = under_policy(context, %{"defaultRuntimeMode" => {"approval-required", true}})
    assert HalC2.Settings.for_project(project)["defaultRuntimeMode"] == "approval-required"

    # The user goes on changing other settings under the policy, which writes the document.
    {{:ok, _}, context} = write(context, &Map.put(&1, "timestampFormat", "24-hour"))
    context
  end

  step "the policy is removed and the MC starts again", context do
    :ok = Policy.remove()
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  step "the setting is what the user had chosen", context do
    {settings, context} = read(context)
    project = World.project(context).id
    assert settings["timestampFormat"] == "24-hour"
    assert settings["defaultRuntimeMode"] == "auto-accept-edits"
    assert HalC2.Settings.settings()["defaultRuntimeMode"] == "auto-accept-edits"
    assert HalC2.Settings.for_project(project)["defaultRuntimeMode"] == "full-access"
    context
  end

  # --- helpers ------------------------------------------------------------------------------

  # The administrator deploys the policy, and the MC starts under it.
  defp under_policy(context, settings) do
    Mc.ensure(HalC2.Settings)
    Policy.deploy(context.mc.home, Policy.document(settings))
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  # The user's own settings.json, which the policy never writes to.
  defp saved do
    {:ok, settings} = HalC2.Settings.saved()
    settings
  end

  defp read(context) do
    {%{"settings" => settings}, context} = World.call!(context, "hal-c2.readSettings")
    {settings, context}
  end

  # As a client saves: the whole document it read, with `change` made to it.
  defp write(context, change) do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    World.call(context, "hal-c2.writeSettings", %{
      "settings" => change.(settings),
      "version" => version
    })
  end
end
