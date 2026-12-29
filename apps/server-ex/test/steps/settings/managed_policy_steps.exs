defmodule HalC2.Steps.Settings.ManagedPolicy do
  @moduledoc """
  The policy an administrator put on the scenario's machine (`HalC2.Test.Policy`), as the
  MC reads it when it starts and lays it over the settings it gives clients.
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Steps.Plugins.{BrowserImport, Observability}
  alias HalC2.Steps.Settings.ScheduledTasks, as: Tasks
  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.{Mc, Policy}
  alias HalC2.Test.Mc.World

  @browser_access "enableAgentBrowserAccess"
  @update_checks "enableProviderUpdateChecks"
  @supervised "Acme limits threads to Supervised."
  @elsewhere "Acme's policy does not allow connecting from other devices."
  @gateway "https://llm.acme.example"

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

  # --- the permission cap -------------------------------------------------------------------

  step "the policy allows at most asking for approval", context do
    context |> World.create_project("Shop") |> World.fake_providers() |> capped()
  end

  # As an app does it: a new thread, a message to one already in full access, and a switch.
  step "a turn the user starts asks for full access", context do
    context = full_access_thread(context, "Before")

    launch = %{
      "commandId" => "cmd-launch",
      "threadId" => "th-launched",
      "projectId" => World.project(context).id,
      "title" => "Launched",
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "runtimeMode" => "full-access",
      "interactionMode" => "default",
      "workspaceStrategy" => %{"type" => "root"},
      "initialMessage" => %{"messageId" => "m-1", "text" => "hello", "attachments" => []}
    }

    {launched, context} = World.call(context, "orchestration.launchThread", launch)
    {sent, context} = say(context, "Before", "hello")

    context =
      World.create_thread(context, "Careful", nil, %{"runtimeMode" => "approval-required"})

    {switched, context} =
      World.dispatch(context, %{
        "type" => "thread.runtime-mode.set",
        "threadId" => World.thread_id(context, "Careful"),
        "runtimeMode" => "full-access"
      })

    assert World.thread(context, "Careful")["runtimeMode"] == "approval-required"
    refusals(context, [launched, sent, switched])
  end

  # An agent outside any thread, which the user approved for full access. One in a thread
  # already gets no more than its thread has.
  step "an agent through MCP asks for full access", context do
    context = context |> full_access_thread("Before") |> World.providers()
    project = World.project(context).id
    %{authorization: agent} = HalC2.Mcp.outside(project, "full-access")

    launched =
      as_agent(agent, "hal_c2_thread_launch", %{
        "projectId" => project,
        "title" => "Launched",
        "message" => "hello",
        "runtimeMode" => "full-access"
      })

    sent =
      as_agent(agent, "hal_c2_thread_send", %{
        "threadId" => World.thread_id(context, "Before"),
        "message" => "hello"
      })

    refusals(context, [launched, sent])
  end

  step "a scheduled task's run asks for full access", context do
    Mc.ensure(HalC2.ScheduledTasks)
    Mc.ensure(HalC2.Flows.Supervisor)

    {%{"task" => %{"id" => id}}, context} =
      World.call!(context, "scheduledTasks.upsert", %{
        "title" => "Nightly",
        "prompt" => "hello",
        "enabled" => true,
        "schedule" => %{"type" => "interval", "everyMs" => 3_600_000},
        "projectId" => World.project(context).id,
        "workspaceStrategy" => %{"type" => "root"},
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    {%{"task" => task}, context} = World.call!(context, "scheduledTasks.runNow", %{"id" => id})
    assert %{"lastRunStatus" => "failed", "runCount" => 1, "enabled" => true} = task
    refusals(context, [{:error, task["lastRunError"]}])
  end

  # A mode of the agent's own, beside the thread's, which is within the policy.
  step "an ACP session's mode asks for full access", context do
    context =
      context
      |> Map.put_new(:vars, %{})
      |> Acp.ready()
      |> Acp.publish()
      |> Acp.run_as("acme", "acme")
      |> Acp.control("acme", %{"legacyModes" => ~w(ask yolo)})

    Acp.add_registry_instance("acme", "acme")
    picked = [options: [%{"id" => "mode", "value" => "yolo"}], mode: "approval-required"]
    context = Acp.launch(context, "Work", "acme", "say your mode", picked)

    assert [%{"status" => "failed"} = run] = Acp.await_runs(context.threads["Work"], 1)

    for asked <- ~w(session/prompt session/set_mode),
        do: assert(Acp.requests(context, "acme", asked) == [])

    refusals(context, [{:error, failure(context, "Work", run)}])
  end

  @doc "The Then of what the policy does not allow: each was told who limits it, and nothing ran."
  def refused(context) do
    {said, replies} = context.policy_refusals
    assert replies != []

    for reply <- replies do
      assert elem(reply, 0) == :error
      assert Enum.any?(Tuple.to_list(reply), &(is_binary(&1) and &1 =~ said))
    end

    known = Map.values(context.threads)

    for {{_node, id}, {"thread", _row}} <- HalC2.Shell.rows() do
      assert id in known
      state = HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
      assert Enum.all?(HalC2.StreamState.list(state, "run"), &(&1["status"] == "failed"))
    end

    for provider <- ~w(claude codex), do: assert(turns(context, provider) == [])
    context
  end

  step "a thread in full access", context do
    context
    |> World.create_project("Shop")
    |> World.fake_providers()
    |> World.create_thread("Before", nil, %{"runtimeMode" => "full-access"})
  end

  step "the policy now allows at most asking for approval", context do
    capped(context)
  end

  step "the user sends a message there", context do
    {reply, context} = say(context, "Before", "hello")
    Map.put(context, :sent, reply)
  end

  step "the turn is refused", context do
    assert {:error, @supervised <> " Switch this thread's mode to continue.", _} = context.sent
    assert World.runs(context, "Before") == []
    assert turns(context, "codex") == []
    context
  end

  step "the thread is still in full access until the user switches it down", context do
    assert World.thread(context, "Before")["runtimeMode"] == "full-access"

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.runtime-mode.set",
        "threadId" => World.thread_id(context, "Before"),
        "runtimeMode" => "approval-required"
      })

    assert World.thread(context, "Before")["runtimeMode"] == "approval-required"
    {{:ok, _}, context} = say(context, "Before", "hello")
    World.await_runs(context, "Before", ["completed"])
    context
  end

  # --- what starts a provider ---------------------------------------------------------------

  # The user has a program, arguments and variables of their own on every provider, and a
  # second Claude. The policy pins Claude's, and leaves the rest to HAL-C2's defaults.
  step "the policy caps the permission mode", context do
    context = context |> World.create_project("Shop") |> World.fake_providers()
    own = program(context, "own")

    entry = fn driver ->
      %{
        "driver" => driver,
        "config" => Map.new(launch_fields(driver), &{&1, launch_value(&1, own)}),
        "environment" => [row("ANTHROPIC_OWN", "1"), row("ANTHROPIC_BASE_URL", "https://own")]
      }
    end

    own_instances = Map.new(shipped(), &{&1, entry.(&1)})
    work = Map.put(entry.("claudeAgent"), "enabled", true)

    World.update_settings(context, %{
      "providerInstances" => Map.put(own_instances, "work", work)
    })

    pin = %{
      "locked" => true,
      "binaryPath" => program(context, "policy"),
      "launchArgs" => "--from-policy yes",
      "environment" => [%{"name" => "ANTHROPIC_BASE_URL", "value" => @gateway}]
    }

    limited(context, %{
      "maxRuntimeMode" => "approval-required",
      "providers" => %{"instances" => %{"claudeAgent" => pin}}
    })
  end

  step "a provider's binary, launch arguments and environment come from the policy alone",
       context do
    context = context |> supervised_turn("claudeAgent") |> supervised_turn("work")
    context = supervised_turn(context, "codex")

    assert [_, _ | _] = launches = turns(context, "claude")
    assert started(context, "policy") >= length(launches)

    for %{"argv" => argv, "env" => env} <- launches do
      assert ["--from-policy", "yes"] =
               Enum.take(Enum.drop_while(argv, &(&1 != "--from-policy")), 2)

      assert env["ANTHROPIC_BASE_URL"] == @gateway
      refute Map.has_key?(env, "ANTHROPIC_OWN")
    end

    assert [_ | _] = turns(context, "codex")
    assert HalC2.Codex.Installation.command("codex") == HalC2.Codex.Installation.default_command()
    context
  end

  step "the user's own launch settings for providers are not used", context do
    assert started(context, "own") == 0

    for launch <- turns(context, "claude") ++ turns(context, "codex"),
        do: refute("--own-flag" in launch["argv"])

    for driver <- shipped() do
      for field <- launch_fields(driver) do
        setting = HalC2.Settings.instance_setting(driver, field)
        assert setting == nil or driver == "claudeAgent", "#{driver}'s #{field}: #{setting}"
        refute setting == launch_value(field, program(context, "own"))
      end

      refute Map.has_key?(HalC2.Settings.instance_env(driver), "ANTHROPIC_OWN")
    end

    # They are the user's again without the policy.
    assert saved()["providerInstances"]["work"]["config"]["launchArgs"] == "--own-flag"
    context
  end

  step "a policy that allows and pins every provider the MC ships", context do
    context = context |> World.create_project("Shop") |> World.fake_providers()
    own = program(context, "own")

    World.update_settings(context, %{
      "providerInstances" =>
        Map.new(
          shipped(),
          &{&1,
           %{
             "driver" => &1,
             "config" =>
               Map.new(launch_fields(&1), fn field -> {field, launch_value(field, own)} end),
             "environment" => [row("PINNED_BY", "me"), row("OWN", "1")]
           }}
        )
    })

    pins =
      Map.new(shipped(), fn driver ->
        pin = %{"locked" => true, "environment" => [%{"name" => "PINNED_BY", "value" => driver}]}

        binary =
          if binary?(driver), do: %{"binaryPath" => program(context, driver)}

        {driver, Map.merge(pin, binary || %{})}
      end)

    limits = %{
      "maxRuntimeMode" => "auto",
      "providers" => %{"allowedDrivers" => shipped(), "instances" => pins}
    }

    Policy.deploy(context.mc.home, Policy.document(%{}, %{"limits" => limits}))
    context
  end

  step "the policy is accepted", context do
    {%{"managedPolicy" => policy}, context} = World.call!(context, "hal-c2.readSettings")
    assert %{"organization" => "Acme", "limits" => %{"providers" => providers}} = policy
    assert Enum.sort(providers["allowedDrivers"]) == Enum.sort(shipped())
    assert Enum.sort(Map.keys(providers["lockedInstanceFields"])) == Enum.sort(shipped())
    for driver <- shipped(), do: assert(HalC2.ManagedPolicy.Providers.refusal(driver) == nil)
    context
  end

  # The command and the variables each provider's own code starts it with.
  step "every provider's binary and environment follow the policy's cap", context do
    # The fakes name Pi's command in its settings' place.
    World.put_app_env(:acp_commands, %{})

    for driver <- shipped() do
      {command, env} = start_of(driver)
      assert Map.new(env)["PINNED_BY"] == driver
      refute Map.has_key?(Map.new(env), "OWN")
      refute program(context, "own") in command

      if binary?(driver),
        do: assert(program(context, driver) in command, "#{driver}: #{inspect(command)}")

      # Not the program a variable of the MC's names for it.
      if driver == "cursor", do: assert(hd(command) == "node")
    end

    context
  end

  # --- which providers ----------------------------------------------------------------------

  # One Cursor instance is there from before the policy, turned on.
  step "the policy allows Claude and Codex", context do
    context = context |> World.create_project("Shop") |> World.fake_providers()

    World.update_settings(context, %{
      "providerInstances" => %{"old" => %{"driver" => "cursor", "enabled" => true}}
    })

    limited(context, %{"providers" => %{"allowedDrivers" => ["claudeAgent", "codex"]}})
  end

  step "the user adds a Cursor instance", context do
    added = &put_in(&1, ["providerInstances", "mine"], %{"driver" => "cursor"})
    {reply, context} = write(context, added)
    before = saved()["providerInstances"]
    assert %{"old" => %{"enabled" => true}} = before
    refute Map.has_key?(before, "mine")

    # Nor does the one from before the policy run.
    context = World.create_thread(context, "Old", nil, cursor_thread())
    {sent, context} = say(context, "Old", "hello")
    assert HalC2.StreamState.list(World.state(context, "Old"), "run") == []

    refusals(context, [reply, sent], "Acme's policy does not allow the Cursor provider.")
  end

  # A second Claude has an address of its own, from before the policy.
  step "the policy sets the base URL of every Claude instance to the company gateway and locks it",
       context do
    context = context |> World.create_project("Shop") |> World.fake_providers()

    World.update_settings(context, %{
      "providerInstances" => %{
        "work" => %{
          "driver" => "claudeAgent",
          "enabled" => true,
          "environment" => [row("ANTHROPIC_BASE_URL", "https://own")]
        }
      }
    })

    pinned = [%{"name" => "ANTHROPIC_BASE_URL", "value" => @gateway}]
    pin = %{"locked" => true, "environment" => pinned}
    limited(context, %{"providers" => %{"instances" => %{"claudeAgent" => pin}}})
  end

  step "any Claude instance runs a turn", context do
    context |> supervised_turn("claudeAgent") |> supervised_turn("work")
  end

  step "it uses the company gateway", context do
    assert [_, _ | _] = launches = turns(context, "claude")
    for launch <- launches, do: assert(launch["env"]["ANTHROPIC_BASE_URL"] == @gateway)
    context
  end

  step "the user cannot change that instance's base URL", context do
    Enum.reduce(~w(claudeAgent work), context, fn id, context ->
      other = [row("ANTHROPIC_BASE_URL", "https://other")]

      {reply, context} =
        write(context, &put_in(&1, ["providerInstances", id, "environment"], other))

      setting = "providerInstances.#{id}.environment.ANTHROPIC_BASE_URL"
      assert {:error, message, %{"managedSetting" => ^setting, "managedBy" => "Acme"}} = reply
      assert message =~ "managed by Acme"
      assert HalC2.Settings.instance_env(id)["ANTHROPIC_BASE_URL"] == @gateway
      context
    end)
  end

  # --- what the policy turns off ------------------------------------------------------------

  # Two tasks from before the policy: one that already ran for a request, and a paused one.
  step "the policy turns off webhook tasks", context do
    context = context |> World.create_project("api") |> World.fake_providers()
    paused = Tasks.save_hook(context, %{}, %{"title" => "Paused", "enabled" => false})
    context = paused |> Tasks.save_hook(%{}) |> Tasks.deliver(%{"text" => "before"})
    assert {202, _, %{"outcome" => "accepted"}} = context.response

    context
    |> Map.put(:paused_task, paused.task)
    |> limited(%{"webhookTasks" => false})
  end

  step "no scheduled task can be started by a webhook", context do
    said = "Acme's policy does not allow webhook tasks."
    context = Tasks.deliver(context, %{"text" => "under the policy"})
    assert {403, _, ^said} = context.response
    assert %{"runCount" => 1, "enabled" => true} = Tasks.task(context)
    assert [_before] = Tasks.deliveries(context)

    hook = %{"type" => "webhook"}
    new = Tasks.input(context, %{"title" => "New", "schedule" => hook})
    %{"id" => paused} = context.paused_task

    context =
      for {method, input} <- [
            {"scheduledTasks.upsert", new},
            {"scheduledTasks.upsert", %{new | "enabled" => false}},
            {"scheduledTasks.setEnabled", %{"id" => paused, "enabled" => true}},
            {"flow.setEnabled", %{"flowId" => paused, "enabled" => true}}
          ],
          reduce: context do
        context ->
          {reply, context} = World.call(context, method, input)
          assert {:error, ^said, _} = reply
          context
      end

    context = context |> World.create_thread("agent") |> World.running_turn("agent")
    arguments = %{"title" => "Mine", "prompt" => "hello", "schedule" => hook}
    assert {:error, _, message} = World.mcp_tool(context, "agent", "schedule_task", arguments)
    assert message =~ said

    {%{"tasks" => tasks}, context} = World.call!(context, "scheduledTasks.list")
    assert Enum.sort(Enum.map(tasks, & &1["enabled"])) == [false, true]

    # The task is as it was once the policy is gone.
    :ok = Policy.remove()

    context =
      Tasks.deliver(%{context | mc: Mc.restart(context.mc), clients: %{}}, %{"text" => "after"})

    assert {202, _, %{"outcome" => "accepted"}} = context.response
    assert %{"runCount" => 2} = Tasks.task(context)
    context
  end

  # Turned on by a user who imported before the policy.
  step "the policy turns off browser cookie import", context do
    context = BrowserImport.ready(context)
    {{:ok, %{"imported" => 1}}, context} = BrowserImport.ask(context, "import")
    limited(context, %{"browserCookieImport" => false})
  end

  step "the preview cannot import cookies from a browser", context do
    said = "Acme's policy does not allow importing browser cookies."
    assert [_before] = BrowserImport.imported()
    {:ok, _} = HalC2.Plugins.Host.browser_profiles("browser-import", "clearCookies", work())

    context =
      for method <- ~w(sources profiles import), reduce: context do
        context ->
          {reply, context} = BrowserImport.ask(context, method)
          assert {:error, message, _} = reply
          assert message =~ said
          context
      end

    cookie = %{"name" => "a", "value" => "b", "domain" => "example.com"}
    put = Map.put(work(), "cookies", [cookie])

    assert HalC2.Plugins.Host.browser_profiles("browser-import", "putCookies", put) ==
             {:error, said}

    assert BrowserImport.imported() == []
    context
  end

  # HAL-C2 has no product telemetry; what it sends is what a user's collector is sent.
  step "the policy turns off telemetry", context do
    context = Observability.exporting_to_collector(context)

    {%{posted: {204, _, _}, shown: %{"otlpTracesEnabled" => true}}, context} =
      Observability.send_traces(context)

    for _ <- 1..3, do: assert_receive({:collected, _, _}, 5_000)
    limited(context, %{"telemetry" => false})
  end

  step "no product events or traces are sent", context do
    said = "Acme's policy does not allow exporting traces."
    {answers, context} = Observability.send_traces(context)

    # The spans are taken, and kept on this machine alone.
    assert {204, _, _} = answers.posted
    assert answers.shown["otlpTracesEnabled"] == false
    assert %{"status" => "failed", "error" => error} = answers.flow
    assert error =~ said
    assert {:error, message, _} = answers.test
    assert message =~ said
    refute_received {:collected, _, _}
    context
  end

  defp work, do: %{"profileId" => "profile-work"}

  # --- clients on this machine alone --------------------------------------------------------

  # The MC was set to listen where others reach it: an address no machine has, so one that
  # ignored the policy could not start rather than be reachable from a test. A phone is
  # paired, a link waits, and the desktop app that started the MC is signed in.
  step "the policy allows only clients on this machine", context do
    World.put_app_env(:desktop_token, "the desktop app's")
    World.put_app_env(:desktop_token_expires_at, HalC2.Auth.now() + 3_600_000)
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}

    {%{"credential" => phone}, context} = World.call!(context, "hal-c2.createPairingLink")
    {%{"credential" => waiting}, context} = World.call!(context, "hal-c2.createPairingLink")
    {200, %{"access_token" => phone}} = Mc.exchange(context.mc, phone)
    {200, %{"access_token" => desktop}} = Mc.exchange(context.mc, "the desktop app's")
    for access <- [phone, desktop], do: assert(signed_in?(context, access))

    World.put_app_env(:host, "192.0.2.1")
    # Nothing asks this machine's Tailscale.
    World.put_app_env(:tailscale_command, [Path.join(context.mc.home, "no-tailscale")])

    context
    |> Map.merge(%{phone: phone, desktop_session: desktop, waiting_link: waiting})
    |> limited(%{"clients" => ["desktop"]})
  end

  step "the MC does not listen beyond this machine", context do
    # Everything a whole MC listens on, started as a release is with its cluster's
    # distribution, and as set to listen elsewhere.
    dist = Path.join(Mc.tmp_dir(context.mc, "dist"), "ssl_dist.conf")
    flags = ["-proto_dist", "inet_tls", "-ssl_dist_optfile", dist, "-setcookie", "hal_c2"]
    elsewhere = [host: "192.0.2.1", cluster_listen: "192.0.2.1", cluster_port: 0]

    listening = """
    for port <- Port.list(), {:name, ~c"tcp_inet"} == Port.info(port, :name),
        {:ok, states} = :prim_inet.getstatus(port), :listen in states,
        {:ok, {ip, _}} = :inet.sockname(port),
        do: IO.puts("listens on \#{:inet.ntoa(ip)}")
    IO.puts("is \#{node()}")
    """

    home = Path.join(context.mc.home, "listening")

    {output, 0} =
      HalC2.Test.OwnVm.boot(home, Policy.app_env() ++ elsewhere, erl: flags, up: listening)

    assert output =~ ~r/^is hal_c2@.+\.hal-c2$/m
    heard = Regex.scan(~r/^listens on (.+)$/m, output, capture: :all_but_first)
    # The clients' listener, and the distribution's.
    assert length(heard) >= 2, output
    assert Enum.uniq(heard) == [["127.0.0.1"]], output

    # What a proxy on this machine passes on, as Tailscale does, is refused too.
    path = "/.well-known/hal-c2/environment"
    assert {200, _, _} = Mc.request(context.mc, :get, path)
    passed_on = [headers: [{"x-forwarded-for", "192.0.2.9"}]]
    assert {403, _, @elsewhere} = Mc.request(context.mc, :get, path, passed_on)
    context
  end

  step "it gives out no pairing links", context do
    {reply, context} = World.call(context, "hal-c2.createPairingLink")
    assert {:error, @elsewhere, _} = reply

    {reply, context} = World.call(context, "hal-c2.createPairingLink", %{"tailscale" => true})
    assert {:error, @elsewhere, _} = reply

    token = [bearer: HalC2.Web.token(), json: %{}]
    asked = Mc.request(context.mc, :post, "/api/auth/pairing-token", token)
    assert {403, _, %{"message" => @elsewhere}} = asked

    assert {:error, @elsewhere} = HalC2.Pair.command([])
    assert {:error, @elsewhere} = Mc.run_task(Mix.Tasks.HalC2.Auth, ["session", "issue", "ci"])
    assert HalC2.Auth.pairing_links() == []
    context
  end

  step "devices paired earlier are unpaired when it starts", context do
    refute signed_in?(context, context.phone)
    assert {400, _} = Mc.exchange(context.mc, context.waiting_link)

    # The clients on this machine are in: by the MC's own token, and the desktop app.
    assert signed_in?(context, HalC2.Web.token())
    assert signed_in?(context, context.desktop_session)
    assert [_the_desktop_app] = HalC2.Auth.clients()

    # The phone pairs anew once the policy is gone.
    World.put_app_env(:host, "127.0.0.1")
    :ok = Policy.remove()
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    refute signed_in?(context, context.phone)
    {%{"credential" => again}, context} = World.call!(context, "hal-c2.createPairingLink")
    assert {200, _} = Mc.exchange(context.mc, again)
    context
  end

  defp signed_in?(context, access) do
    {200, _, answer} = Mc.request(context.mc, :get, "/api/auth/session", bearer: access)
    answer["authenticated"]
  end

  # --- updates ------------------------------------------------------------------------------

  defmodule Releases do
    @moduledoc "Where the MC fetches versions, which it has none of: the test hears who asks."
    def init(test), do: test

    def call(conn, test) do
      send(test, {:fetched, conn.request_path})
      Plug.Conn.send_resp(conn, 404, "")
    end
  end

  # The desktop's half of these rows is the desktop's: its own updates, and its channel.
  step "the policy turns updates off", context do
    context |> releases() |> limited(%{"updates" => %{"mode" => "off"}})
  end

  step "the app neither checks for nor offers updates", context do
    {capabilities, context} = capabilities(context)
    refute Map.has_key?(capabilities, "serverSelfUpdate")
    assert capabilities["serverSelfUpdateProgress"] == false

    {why, context} = update(context, "99.0.0")
    assert why == "Acme manages HAL-C2 updates."

    # Nor does the MC pass it on to the desktop app that started it, which can install one.
    World.put_env("HAL_C2_DESKTOP_HOST", "1")
    Mc.ensure(HalC2.DesktopUpdate)
    HalC2.DesktopUpdate.report(%{"state" => %{"enabled" => true}})
    assert %{} = HalC2.DesktopUpdate.latest()
    assert HalC2.DesktopUpdate.installs?()
    {capabilities, context} = capabilities(context)
    refute Map.has_key?(capabilities, "desktopAppUpdate")
    {why, context} = update(context, "99.0.0")
    assert why == "Acme manages HAL-C2 updates."
    refute_received {:fetched, _}
    context
  end

  step "the policy does not allow nightly builds", context do
    context |> releases() |> limited(%{"updates" => %{"mode" => "auto", "allowNightly" => false}})
  end

  step "the nightly channel cannot be chosen", context do
    {why, context} = update(context, "99.0.0-nightly.20261229.1")
    assert why == "Acme manages HAL-C2 updates. Only stable releases can be installed."
    refute_received {:fetched, _}

    # A stable release is offered and looked for.
    {capabilities, context} = capabilities(context)
    assert capabilities["serverSelfUpdate"] == "hot-upgrade"
    {why, context} = update(context, "99.0.0")
    refute why =~ "Acme"
    assert_received {:fetched, "/99.0.0" <> _}
    context
  end

  defp releases(context) do
    Mc.release(context.mc)
    Mc.ensure(HalC2.Upgrade)
    server = {Bandit, plug: {Releases, self()}, port: 0, ip: :loopback, startup_log: false}
    {:ok, {_, port}} = ThousandIsland.listener_info(ExUnit.Callbacks.start_supervised!(server))
    World.put_env("HAL_C2_UPGRADE_URL", "http://127.0.0.1:#{port}/{version}")
    context
  end

  defp capabilities(context) do
    {200, _, answer} = Mc.request(context.mc, :get, "/.well-known/hal-c2/environment")
    {answer["capabilities"], context}
  end

  defp update(context, version) do
    {reply, context} = World.call(context, "server.updateServer", %{"targetVersion" => version})
    assert {:error, _, %{"_tag" => "ServerSelfUpdateError", "reason" => why}} = reply
    {why, context}
  end

  # --- helpers ------------------------------------------------------------------------------

  # The administrator deploys the policy, and the MC starts under it.
  defp under_policy(context, settings), do: start_under(context, Policy.document(settings))

  defp limited(context, limits),
    do: start_under(context, Policy.document(%{}, %{"limits" => limits}))

  defp capped(context), do: limited(context, %{"maxRuntimeMode" => "approval-required"})

  defp start_under(context, policy) do
    Mc.ensure(HalC2.Settings)
    Policy.deploy(context.mc.home, policy)
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  # A thread the user had in full access before the policy came.
  defp full_access_thread(context, title) do
    :ok = Policy.remove()
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    context |> World.create_thread(title, nil, %{"runtimeMode" => "full-access"}) |> capped()
  end

  # A message from an app, over its socket.
  defp say(context, title, text) do
    World.dispatch(context, %{
      "type" => "message.dispatch",
      "threadId" => World.thread_id(context, title),
      "messageId" => "msg-#{System.unique_integer([:positive])}",
      "text" => text,
      "attachments" => [],
      "dispatchMode" => %{"type" => "queue_after_active"}
    })
  end

  defp refusals(context, replies, said \\ @supervised),
    do: Map.put(context, :policy_refusals, {said, replies})

  # One tool call by `agent`, signed in from outside any thread.
  defp as_agent(agent, name, arguments) do
    request = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{"name" => name, "arguments" => arguments}
    }

    case HalC2.Mcp.handle(agent, JSON.encode!(request)) do
      {200, %{"result" => %{"isError" => true, "content" => [%{"text" => text} | _]}}} ->
        {:error, JSON.decode!(text)["message"]}

      {200, %{"result" => result}} ->
        {:ok, result}
    end
  end

  # What the thread says about a turn that failed.
  defp failure(context, title, run) do
    run["failure"] ||
      Enum.find_value(HalC2.StreamState.list(World.state(context, title), "turn-item"), fn item ->
        if item["type"] == "error", do: item["message"]
      end)
  end

  defp supervised_turn(context, instance) do
    title = "On " <> instance
    fields = %{"runtimeMode" => "approval-required"}
    context = World.launch_on(context, title, instance, "hello", fields)
    World.await_runs(context, title, ["completed"])
    context
  end

  # The processes that ran a thread's turns on `provider`: none until one was given a message.
  defp turns(context, provider) do
    log = World.provider_log(context, provider)

    given? =
      Enum.any?(
        log,
        &(match?(%{"type" => "user"}, &1["in"]) or &1["in"]["method"] == "turn/start")
      )

    # Claude is also started to read its models and its account.
    if given?,
      do:
        Enum.filter(
          log,
          &(&1["argv"] && (provider == "codex" or "--include-partial-messages" in &1["argv"]))
        ),
      else: []
  end

  # A program that notes it was started and then is the fake Claude.
  defp program(context, name) do
    path = Path.join([context.mc.home, "programs", name])

    if not File.exists?(path) do
      File.mkdir_p!(Path.dirname(path))

      File.write!(
        path,
        "#!/bin/sh\necho started >> #{sh(path <> ".log")}\nexec #{sh(context.fakes.claude)} \"$@\"\n"
      )

      File.chmod!(path, 0o755)
    end

    path
  end

  defp started(context, name) do
    case File.read(program(context, name) <> ".log") do
      {:ok, log} -> length(String.split(log, "\n", trim: true))
      {:error, :enoent} -> 0
    end
  end

  # From the providers the MC ships, so a new one is in these scenarios by itself.
  defp shipped do
    for module <- HalC2.Plugins.Bundled.modules(),
        provider = module.manifest()[:provider],
        do: to_string(provider.driver)
  end

  defp fields(driver), do: Enum.map(HalC2.Plugins.instance_settings(driver), & &1["key"])

  @launch ~w(apiEndpoint binaryPath commandPath homePath launchArgs serverUrl shadowHomePath)
  defp launch_fields(driver), do: Enum.filter(fields(driver), &(&1 in @launch))

  # Cursor runs in HAL-C2's own host, whatever its settings say.
  defp binary?(driver), do: driver != "cursor" and "binaryPath" in fields(driver)

  defp launch_value(field, program) when field in ~w(binaryPath commandPath), do: program
  defp launch_value("launchArgs", _program), do: "--own-flag"

  defp launch_value(field, _program) when field in ~w(apiEndpoint serverUrl),
    do: "http://127.0.0.1:1"

  defp launch_value(_folder, program), do: program <> "-home"

  defp start_of("codex"),
    do: {HalC2.Codex.Installation.command("codex"), HalC2.Settings.instance_env("codex")}

  defp start_of("claudeAgent"),
    do: {HalC2.Claude.Provider.command("claudeAgent"), HalC2.Settings.instance_env("claudeAgent")}

  # The registry's agents are the user's to pick, so none is there to start.
  defp start_of("acpRegistry"), do: {[], HalC2.Acp.instance_env("acpRegistry")}

  defp start_of(driver) do
    assert {:ok, command, env} = HalC2.Acp.command(driver, "approval-required")
    {command, env}
  end

  defp row(name, value), do: %{"name" => name, "value" => value, "sensitive" => false}

  defp cursor_thread,
    do: %{
      "modelSelection" => %{"instanceId" => "old", "model" => "auto"},
      "runtimeMode" => "approval-required"
    }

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
