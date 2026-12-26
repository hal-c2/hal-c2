defmodule HalC2.Steps.Settings.BackgroundService do
  @moduledoc """
  Steps for features/settings/background-service.feature: the background activity
  profile (`HalC2.BackgroundPolicy`), clients' activity leases, and the service that
  starts the MC again after an update restart (the release from
  `HalC2.Steps.Settings.HotCodeUpgrade`).

  Leases arrive over `server.reportClientActivity`, which the socket casts to the
  policy without waiting; steps trace the policy's mailbox to know it has one.

  The program that keeps the computer awake (`HalC2.KeepAwake`) is a stand-in, and its
  minute passes when a step says so (`HalC2.Test.FakeKeepAwake`).
  """
  use Cucumber.StepDefinition
  # Step files compile one by one; the release helpers are in a later one.
  @compile {:no_warn_undefined, HalC2.Steps.Settings.HotCodeUpgrade}
  import ExUnit.Assertions
  import HalC2.Test.Shell

  alias HalC2.{BackgroundPolicy, KeepAwake}
  alias HalC2.Steps.Settings.HotCodeUpgrade
  alias HalC2.Test.{FakeKeepAwake, Launch}
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.{Host, World}
  alias HalC2.Test.ServiceWrapper
  alias HalC2.Test.SingleFile
  alias HalC2.Test.Storage
  alias HalC2.Test.SystemdUnit

  # The release's launcher on Windows, relative to the MC's checkout.
  @windows_launcher "rel/overlays/bin/hal-c2-service.cmd"

  @provider_status %{"type" => "provider-status", "instanceId" => "codex"}

  # --- profiles --------------------------------------------------------------------------

  step ~r/^the background profile is (?<profile>performance|balanced|battery saver)$/,
       %{args: [profile]} = context do
    profile = String.replace(profile, " ", "-")
    context = World.update_settings(context, %{"backgroundActivity" => %{"profile" => profile}})
    assert BackgroundPolicy.settings()["profile"] == profile
    context
  end

  step ~r/^git is fetched (?<fetch>never|every .+) and providers are checked every (?<health>.+)$/,
       %{args: [fetch, health]} = context do
    settings = BackgroundPolicy.settings()
    fetch = if fetch == "never", do: 0, else: ms(String.replace_prefix(fetch, "every ", ""))
    assert settings["automaticGitFetchInterval"] == fetch
    assert settings["providerHealthRefreshInterval"] == ms(health)
    context
  end

  step ~r/^periodic background work (?<result>pauses|continues)$/,
       %{args: [result]} = context do
    context = report_activity(context, [@provider_status])
    runs? = result == "continues"
    assert BackgroundPolicy.run_scope_work?(@provider_status) == runs?

    {policy, context} = World.call!(context, "server.getBackgroundPolicy")
    assert policy["shouldRunOpportunisticWork"] == runs?
    context
  end

  # --- leases ------------------------------------------------------------------------------

  step "a client reported it is watching git status for thread {string}",
       %{args: [title]} = context do
    context = context |> World.create_project("shop") |> World.create_thread(title, "shop")
    vcs = vcs_status(context)

    context =
      report_activity(context, [
        vcs,
        %{"type" => "thread", "threadId" => World.thread_id(context, title)}
      ])

    assert BackgroundPolicy.run_scope_work?(vcs)
    context
  end

  step "the client closes its connection", context do
    Mint.HTTP.close(World.client(context).conn)
    policy = context.policy
    assert_receive {:trace, ^policy, :receive, {:DOWN, _, :process, _, _}}, 2_000
    %{context | clients: %{}}
  end

  step "the MC stops fetching git for {string}", %{args: [_title]} = context do
    refute BackgroundPolicy.run_scope_work?(vcs_status(context))
    assert BackgroundPolicy.snapshot()["leases"] == []
    context
  end

  step "a client reported it is watching provider status", context do
    context = report_activity(context, [@provider_status], %{"ttlMs" => 1_000})
    assert BackgroundPolicy.run_scope_work?(@provider_status)
    context
  end

  step "the client does not renew the report for its lifetime", context do
    policy = context.policy
    assert_receive {:trace, ^policy, :receive, {:expire, _, _}}, 3_000
    context
  end

  # The lease went on its own; the client's socket is still open.
  step "the MC stops checking provider health for it", context do
    refute BackgroundPolicy.run_scope_work?(@provider_status)
    {policy, context} = World.call!(context, "server.getBackgroundPolicy")
    assert policy["leases"] == []
    assert policy["activeScopeKeys"] == []
    context
  end

  # --- keeping the computer awake (upstream #34128) ----------------------------------------

  step "an agent begins preparing a turn with the default settings", context do
    context = keep_awake(context)
    refute is_map_key(HalC2.Settings.settings(), "keepAwakeWhileAgentsWork")
    refute KeepAwake.holding?()
    World.add_run(context, "Work", "preparing", nil, %{"id" => "run-work"})
  end

  step "the MC keeps the computer awake through startup and execution", context do
    assert KeepAwake.holding?()
    program = FakeKeepAwake.await(context.fake, :start)

    for status <- ~w(starting running) do
      World.add_run(context, "Work", status, nil, %{"id" => "run-work"})
      assert KeepAwake.holding?(), "the computer may sleep during a #{status} run"
      assert FakeKeepAwake.running() == program
    end

    refute_received {:timer, _, _}
    context
  end

  step "the last active agent finishes or starts waiting for an answer or approval", context do
    context =
      context
      |> keep_awake()
      |> World.create_thread("Other")
      |> World.add_run("Work", "running", nil, %{"id" => "run-work"})
      |> World.add_run("Other", "running", nil, %{"id" => "run-other"})

    assert KeepAwake.holding?()
    World.end_run(context, "Other", "run-other")
    assert KeepAwake.holding?()
    refute_received {:timer, _, _}
    World.end_run(context, "Work", "run-work")
  end

  step "60 seconds pass without another active run", context do
    a_minute_passes()
    context
  end

  # An agent that finished let go; so does each that waits for the user.
  step "the MC releases its hold on idle sleep", context do
    released(context)

    for kind <- ~w(user_input approval), reduce: context do
      context ->
        context =
          context
          |> World.create_thread(kind)
          |> World.add_run(kind, "running")

        assert KeepAwake.holding?()
        context = ask(context, kind)
        a_minute_passes()
        released(context)
        context
    end
  end

  step "the user disables keeping the computer awake during agent work", context do
    context = context |> keep_awake() |> World.add_run("Work", "running")
    assert KeepAwake.holding?()
    World.update_settings(context, %{"keepAwakeWhileAgentsWork" => false})
  end

  step "the MC lets the computer sleep even during a turn", context do
    released(context)
    refute_received {:timer, _, _}

    context =
      context |> World.create_thread("Other") |> World.add_run("Other", "running")

    refute KeepAwake.holding?()
    context
  end

  step "enabling it again keeps the machine awake during active work", context do
    context = World.update_settings(context, %{"keepAwakeWhileAgentsWork" => true})
    assert KeepAwake.holding?()
    assert FakeKeepAwake.await(context.fake, :start) == FakeKeepAwake.running()
    context
  end

  step "the user is logged in at the computer's screen", context do
    context = keep_awake(context)
    log_in_at_the_screen(context)
    context
  end

  # As for a user with SSH logins only; the login screen itself is open.
  step "nobody is logged in at the computer's screen and the system refuses to hold off sleep",
       context do
    context = keep_awake(context)
    FakeKeepAwake.refuse(context.fake, ~w(sleep))
    context
  end

  step "an agent starts working there", context do
    {context, log} =
      ExUnit.CaptureLog.with_log(fn ->
        context = World.add_run(context, "Work", "running", nil, %{"id" => "run-work"})
        assert KeepAwake.holding?()
        Map.put(context, :program, FakeKeepAwake.await(context.fake, :start))
      end)

    Map.put(context, :log, log)
  end

  step "the MC holds off sleep without telling the desktop that someone is active", context do
    assert KeepAwake.holding?()
    assert FakeKeepAwake.running() == context.program
    assert FakeKeepAwake.kind(context.fake, context.program) == "sleep"
    refute FakeKeepAwake.event?(context.fake)
    context
  end

  # As it does for an MC started over SSH, whoever sits at the screen.
  step "if the system refuses that, the MC holds nothing that would keep the screen unlocked",
       context do
    context = World.update_settings(context, %{"keepAwakeWhileAgentsWork" => false})
    assert FakeKeepAwake.await(context.fake, :end) == context.program
    FakeKeepAwake.refuse(context.fake, ~w(sleep))

    ExUnit.CaptureLog.capture_log(fn ->
      World.update_settings(context, %{"keepAwakeWhileAgentsWork" => true})
      assert_receive {:timer, {:retry, _}, 5_000}, 10_000
    end)

    refute KeepAwake.holding?()
    refute FakeKeepAwake.event?(context.fake)
    context
  end

  step "the MC keeps the system from counting as idle instead and reports no failure", context do
    assert KeepAwake.holding?()
    assert FakeKeepAwake.running() == context.program
    assert FakeKeepAwake.kind(context.fake, context.program) == "idle"
    refute context.log =~ "could not keep the computer awake"
    context
  end

  step "it holds off sleep again soon after the user logs in at the screen", context do
    log_in_at_the_screen(context)
    FakeKeepAwake.refuse(context.fake, [])
    assert_received {:timer, {:retry, _} = again, 600_000}
    send(KeepAwake, again)
    assert KeepAwake.holding?()
    assert FakeKeepAwake.await(context.fake, :end) == context.program
    program = FakeKeepAwake.await(context.fake, :start)
    assert FakeKeepAwake.running() == program
    assert FakeKeepAwake.kind(context.fake, program) == "sleep"
    context
  end

  # An MC in a VM of its own, which the next step kills. Programs it starts for agents
  # may outlive it, and must not keep the computer awake for it.
  step "an agent is keeping the computer awake", context do
    fake = FakeKeepAwake.new(Mc.tmp_dir(context.mc, "awake"))
    peer = Mc.start_peer(context.mc, stoppable: true, env: [keep_awake: fake.commands])
    row = {"thread", %{"id" => "work", "activeRunId" => "run-work"}}
    :erpc.call(peer, HalC2.Shell, :put_row, ["work", row])
    assert :erpc.call(peer, KeepAwake, :holding?, [])

    start = ["-c", "setsid sleep 60 >/dev/null 2>&1 & echo $!"]
    {agent, 0} = :erpc.call(peer, System, :cmd, ["sh", start])
    agent = String.trim(agent)

    ExUnit.Callbacks.on_exit(fn ->
      System.cmd("kill", ["-KILL", agent], stderr_to_stdout: true)
    end)

    program = FakeKeepAwake.await(fake, :start)
    Map.merge(context, %{fake: fake, awake: %{mc: peer, program: program, agent: agent}})
  end

  step "the MC exits unexpectedly", context do
    %{mc: peer} = context.awake
    os_pid = :erpc.call(peer, System, :pid, [])
    true = Node.monitor(peer, true)
    {_, 0} = System.cmd("kill", ["-KILL", os_pid])
    assert_receive {:nodedown, ^peer}, 10_000
    context
  end

  step "the computer can sleep again", context do
    %{program: program, agent: agent} = context.awake
    assert FakeKeepAwake.await(context.fake, :end) == program
    assert {_, 0} = System.cmd("kill", ["-0", agent])
    context
  end

  # --- the service -------------------------------------------------------------------------

  step "the MC stops to finish an update", context do
    context =
      context
      |> HotCodeUpgrade.cached_bundle("1.4.0", :native)
      |> HotCodeUpgrade.update_to("1.4.0")

    assert {:ok, %{"targetVersion" => "1.4.0"}} = context.reply
    context
  end

  step "the service starts it again on the new version", context do
    assert HotCodeUpgrade.await_service(context) == 0
    assert HotCodeUpgrade.boots(context) == ["1.3.0", "1.4.0"]
    assert HotCodeUpgrade.start_version(context) == "1.4.0"
    context
  end

  # --- installing, status and repair (`mix hal_c2.service`, a Linux user's systemd) -------

  @problems %{
    "cannot linger after logout on Linux" => {"linger-disabled", "linger", false},
    "is disabled" => {"service-disabled", "enabled", false},
    "is stopped" => {"service-stopped", "active", false},
    "is waiting for a restart" => {"restart-pending", nil, nil}
  }

  step ~r/^the user installs the background service(?: again)?$/, context do
    context = if context[:host] == :windows, do: Storage.user(context, "Windows"), else: context
    context = Storage.service(context, "install")

    # With an update pending the refusal is the scenario's next step.
    if !context[:update_pending],
      do: assert(context.service_output =~ ~r/^Background service (installed|updated)\. Logs: /)

    context
  end

  # --- on Windows (Task Scheduler) ---------------------------------------------------------

  # An installed release, with the launcher it has on Windows; `schtasks` is a stand-in
  # on the PATH (`Storage.fake_service_manager/1`).
  step "HAL-C2 runs on Windows", context do
    release = Mc.tmp_dir(context.mc, "release")
    File.mkdir_p!(Path.join(release, "bin"))
    File.cp!(Path.expand(@windows_launcher), Path.join(release, "bin/hal-c2-service.cmd"))
    World.put_os_env("RELEASE_ROOT", release)
    World.put_os_env("USERNAME", "sam")
    Map.merge(context, %{host: :windows, release_root: release})
  end

  step "a per-account logon scheduled task runs the headless MC launcher without duplicate instances",
       context do
    ["Background service installed. Logs: " <> log] = [context.service_output]
    path = Host.path(context, "~/AppData/Local/hal-c2/service/HAL-C2.xml")

    assert Storage.service_calls(context.service_tools) == [
             "schtasks /Create /F /TN HAL-C2 /XML #{path}",
             "schtasks /End /TN HAL-C2",
             "schtasks /Run /TN HAL-C2"
           ]

    # Task Scheduler reads a definition as UTF-16.
    assert <<0xFF, 0xFE, utf16::binary>> = File.read!(path)
    task = :unicode.characters_to_binary(utf16, {:utf16, :little}, :utf8)

    # At this user's own logon, as this user, with no time limit and never two at once.
    assert [_, "sam"] = Regex.run(~r{<LogonTrigger>.*?<UserId>(.*?)</UserId>}s, task)

    assert [_, "sam"] =
             Regex.run(
               ~r{<Principal id="Author">\s*<UserId>(.*?)</UserId>\s*<LogonType>InteractiveToken</LogonType>}s,
               task
             )

    assert task =~ "<MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>"
    assert task =~ "<ExecutionTimeLimit>PT0S</ExecutionTimeLimit>"
    assert task =~ "<Command>conhost.exe</Command>"

    # A console no one sees runs the release's launcher, its output going to the log.
    windows = &String.replace(&1, "/", "\\")
    launcher = windows.(Path.join(context.release_root, "bin/hal-c2-service.cmd"))
    [_, args] = Regex.run(~r{<Arguments>(.*?)</Arguments>}s, task)

    assert args ==
             ~s(--headless cmd.exe /d /s /c "set "HAL_C2_WAIT_FOR_HOME=1" &amp;&amp; ) <>
               ~s("#{launcher}" &gt;&gt; "#{windows.(log)}" 2&gt;&amp;1")

    # And `status` knows the task as the one it would write.
    status = Storage.service(context, "status").service_output
    assert status =~ "Background service: installed\n"
    assert status =~ "Unit: #{path}"
    context
  end

  step "the running MC reports that it is managed as a background service so remote Update and Update all can update and restart it",
       context do
    launcher = File.read!(Path.join(context.release_root, "bin/hal-c2-service.cmd"))
    # It marks the MC it starts as the service's and starts it again when it exits to
    # finish an update (`HalC2.Upgrade`'s exit status 75).
    assert launcher =~ ~s(set "HAL_C2_SERVICE=1")
    assert launcher =~ ~s(if "%status%"=="75" goto start)

    World.put_os_env("HAL_C2_SERVICE", "1")
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase({HalC2.Service, :launch}) end)
    HalC2.Service.claim_launch()
    # What a remote update that restarts the MC asks first (`HalC2.Upgrade`).
    assert HalC2.Service.wrapped?()
    assert HalC2.RuntimeRecord.record()["serviceManaged"] == true
    context
  end

  step "the server starts at login and runs without a client", context do
    unit = File.read!(unit_path(context))
    assert unit =~ "WantedBy=default.target"
    assert unit =~ "ExecStart="
    # Enabled for the user's login, running now, and kept running after logout.
    for state <- ~w(enabled active linger), do: assert(service_state?(context, state))
    assert %{"current" => true, "problems" => []} = status()
    context
  end

  step "the user uninstalls the service", context do
    context = Storage.service(context, "uninstall")
    assert context.service_output == "Background service removed."
    context
  end

  # The MC keeps its files where an installed one does, under the scenario's own user home.
  step "the background service runs an MC with a thread and changed settings", context do
    context =
      context
      |> Storage.first_start()
      |> World.create_project("shop")
      |> World.create_thread("Fix checkout", "shop")
      |> World.update_settings(%{"backgroundActivity" => %{"profile" => "performance"}})
      |> Storage.service("install")

    assert context.service_output =~ ~r/^Background service installed\. Logs: /
    assert service_state?(context, "active")
    context
  end

  step "the background service is stopped and removed", context do
    assert context.service_output == "Background service removed."
    refute File.exists?(unit_path(context))
    refute service_state?(context, "enabled")
    refute service_state?(context, "active")
    context
  end

  step "the user's threads and settings are kept", context do
    context = Storage.restart(context)
    assert %{"title" => "Fix checkout"} = World.thread(context, "Fix checkout")
    assert BackgroundPolicy.settings()["profile"] == "performance"
    context
  end

  step "the server no longer starts at login", context do
    refute File.exists?(unit_path(context))
    refute service_state?(context, "enabled")
    refute service_state?(context, "active")

    assert Storage.service(context, "status").service_output =~
             ~r/\ABackground service: not installed\n/

    context
  end

  step ~r/^the service (?<problem>cannot linger .+|is disabled|is stopped|is waiting for a restart)$/,
       %{args: [problem]} = context do
    context = Storage.service(context, "install")
    {code, state, on?} = Map.fetch!(@problems, problem)

    if state,
      do: Storage.service_state(context.service_tools, state, on?),
      else: Storage.as_release(fn -> HalC2.Service.mark_restart_pending("1.4.0") end)

    Map.put(context, :service_problem, code)
  end

  step "the user checks the service status", context do
    Storage.service(context, "status")
  end

  step "the status names the problem and how to fix it", context do
    code = context.service_problem
    lines = String.split(context.service_output, "\n")
    assert hd(lines) == "Background service: installed, needs an update or repair"
    # Only what is wrong is named, with its fix.
    assert [problem] = Enum.filter(lines, &String.starts_with?(&1, "  ["))
    assert problem == "  [#{code}] #{HalC2.Service.problem_message(code)}"

    fix =
      case code do
        "linger-disabled" -> ~S|sudo loginctl enable-linger "$(id -un)"|
        "restart-pending" -> "hal-c2-mc restart"
        _ -> "hal-c2-mc install"
      end

    assert problem =~ fix
    assert List.last(lines) == "  Next: Run `hal-c2-mc install` to repair it."
    context
  end

  step "the service definition was damaged", context do
    context = Storage.service(context, "install")
    File.write!(unit_path(context), "[Service]\nExecStart=/nowhere\n")
    # A unit systemd could not start is also not running.
    Storage.service_state(context.service_tools, "active", false)
    refute status()["current"]
    context
  end

  step "the service runs normally", context do
    assert %{"current" => true, "problems" => []} = status()

    assert Storage.service(context, "status").service_output =~
             ~r/\ABackground service: installed\n/

    context
  end

  # --- who reaches the service (upstream #27996) -----------------------------------------

  step("T3 Code installed the background service", context, do: t3_code_service(context))

  # hal-c2#3733
  step ~r/^T3 Code installed the background service on (?<system>Linux|macOS)$/,
       %{args: [system]} = context do
    context = Storage.user(context, system)
    context = if system == "macOS", do: t3_code_agent(context), else: t3_code_service(context)
    Storage.service_state(context.service_tools, "active", true)
    Storage.service_state(context.service_tools, "loaded", true)
    context
  end

  step "the user restarts the background service", context do
    Storage.service(context, "restart")
  end

  step "the restart fails naming T3 Code's service and the install that replaces it", context do
    assert {:error, message} =
             Storage.as_release(fn -> HalC2.Service.command(["restart"]) end)

    assert message == context.service_output
    refute message =~ "not installed"
    assert message =~ context.t3_code_unit
    assert message =~ "T3 Code"
    assert message =~ "Run `hal-c2-mc install` to replace it."
    context
  end

  step "T3 Code's service is left as it was", context do
    assert File.read!(context.t3_code_unit) == context.t3_code_text
    assert calls(context) == []
    assert service_state?(context, "active") and service_state?(context, "loaded")
    context
  end

  step "the service status names the same service", context do
    context = Storage.service(context, "status")
    assert context.service_output =~ "\n  Unit: #{context.t3_code_unit}\n"
    assert context.service_output =~ "Run `hal-c2-mc install` to repair it."
    context
  end

  step "the status says it does not know whether other devices reach the service", context do
    assert [network] = Regex.run(~r/^  Network: .*$/m, context.service_output)
    assert network =~ ~r/^  Network: unknown/
    Map.put(context, :network_line, network)
  end

  step "it names the installs that keep the service to this machine and open it to the network",
       context do
    commands =
      for [_, command] <- Regex.scan(~r/`hal-c2-mc (.*?)`/, context.network_line), do: command

    assert commands == ["install", "install --lan"]

    for {command, lan} <- Enum.zip(commands, [false, true]) do
      Storage.service(context, OptionParser.split(command))
      assert %{"current" => true, "localNetwork" => ^lan} = status()
    end

    context
  end

  step "the background service is not installed", context do
    context = Storage.service(context, "status")
    assert context.service_output =~ ~r/\ABackground service: not installed\n/
    context
  end

  step "the user installs the background service without choosing the local network",
       context do
    context = Storage.service(context, "install")
    assert context.service_output =~ ~r/^Background service installed\. Logs: /
    context
  end

  step "the user chooses to let other devices reach it over the local network", context do
    context = Storage.service(context, ["install", "--lan"])
    assert context.service_output =~ ~r/^Background service updated\. Logs: /
    context
  end

  step "the MC answers only on this machine", context do
    assert listens_on(context) == "127.0.0.1"
    status = Storage.service(context, "status").service_output
    assert status =~ "\n  Network: this machine only. Run `hal-c2-mc install --lan`"
    context
  end

  step "the MC also answers on the local network with a pairing code as its lock", context do
    assert listens_on(context) == "0.0.0.0"
    assert %{"current" => true, "localNetwork" => true} = status()

    # Another device gets in only with a paired session: the MC's own token, which
    # this machine's tools read from its home, is refused from the network.
    token = HalC2.Web.token()

    conn =
      Plug.Test.conn(:get, "/api/environment")
      |> Map.put(:remote_ip, {192, 168, 1, 20})
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)

    assert {:error, "invalid_credential", nil} = HalC2.Auth.authenticate(conn)
    assert {:ok, _} = HalC2.Auth.authenticate(%{conn | remote_ip: {127, 0, 0, 1}})
    context
  end

  step "the background service runs with the local network on", context do
    context = Storage.service(context, ["install", "--lan"])
    assert service_state?(context, "active")
    context
  end

  step "the status shows the service's version and that the local network is on with a pairing code as its lock",
       context do
    lines = String.split(context.service_output, "\n")
    assert hd(lines) == "Background service: installed"
    assert "  Version: #{HalC2.Upgrade.version()}" in lines

    assert Enum.any?(
             lines,
             &(&1 =~ ~r/^  Network: local network on, with a pairing code as its lock\./)
           )

    context
  end

  step "it says anyone on the local network or tailnet can reach the port", context do
    port = Application.get_env(:hal_c2, :port, 3790)

    assert context.service_output =~
             "Anyone on the local network or tailnet can reach port #{port}."

    context
  end

  # --- starting again, lingering, and installing without starting -------------------------

  step "the MC hit systemd's start limit and the user repaired the cause", context do
    context = Storage.service(context, "install")
    Storage.service_state(context.service_tools, "active", false)
    Storage.service_state(context.service_tools, "start-limit-hit", true)
    File.rm(context.service_tools)
    context
  end

  step "the user reinstalls the service before the limit expires", context do
    context = Storage.service(context, "install")
    assert context.service_output =~ ~r/^Background service updated\. Logs: /
    context
  end

  step "the service starts without a manual reset", context do
    assert service_state?(context, "active")

    assert Storage.service_calls(context.service_tools) == [
             "systemctl --user daemon-reload",
             "systemctl --user enable hal-c2.service",
             "systemctl --user reset-failed hal-c2.service",
             "systemctl --user restart --no-block hal-c2.service"
           ]

    assert %{"current" => true, "problems" => []} = status()
    context
  end

  step "the user's account cannot keep services running after logout", context do
    context = Storage.user(context)
    log = Storage.service_manager(context)
    refute service_state?(%{service_tools: log}, "linger")
    Map.put(context, :service_tools, log)
  end

  step "the installer turns lingering on if it may", context do
    assert service_state?(context, "linger")

    assert ["loginctl enable-linger --no-ask-password " <> _ | _] =
             Storage.service_calls(context.service_tools)

    context
  end

  step "otherwise the status says to run the loginctl enable-linger command as an administrator",
       context do
    fix = ~S|sudo loginctl enable-linger "$(id -un)"|
    Storage.service_state(context.service_tools, "linger", false)
    Storage.service_state(context.service_tools, "linger-fails", true)
    unit = File.read!(unit_path(context))

    # The installer refuses before it changes the service, and status says the same.
    install = Storage.service(context, "install").service_output
    assert install == "[linger-disabled] " <> HalC2.Service.problem_message("linger-disabled")
    assert install =~ fix
    assert File.read!(unit_path(context)) == unit

    status = Storage.service(context, "status").service_output
    assert status =~ "\n  [linger-disabled] "
    assert status =~ fix
    context
  end

  step "the user installs the background service without starting it", context do
    context = Storage.service(context, "install")
    File.write!(unit_path(context), "[Service]\nExecStart=/nowhere\n")
    File.rm!(context.service_tools)
    context = Storage.service(context, ["install", "--no-start"])
    assert context.service_output =~ ~r/^Background service updated\. Logs: /
    context
  end

  step "the service definition is rewritten", context do
    assert File.read!(unit_path(context)) =~ ~r/^ExecStart=.*hal_c2\.server|^ExecStart=/m
    refute File.read!(unit_path(context)) =~ "/nowhere"

    assert Storage.service_calls(context.service_tools) == [
             "systemctl --user daemon-reload",
             "systemctl --user enable hal-c2.service"
           ]

    context
  end

  step "a running service is marked as waiting for a restart", context do
    assert service_state?(context, "active")
    assert %{"problems" => ["restart-pending"]} = status()
    context
  end

  # --- installs that would move the service under its MC --------------------------------------

  step "the background service runs version 1.4.0", context do
    running_version("1.4.0")
    context = Storage.service(context, "install")
    assert service_state?(context, "active")
    watched(context)
  end

  step "the user installs the background service from version 1.3.0", context do
    running_version("1.3.0")
    Storage.service(context, "install")
  end

  step "the install is refused as a downgrade", context do
    assert context.service_output ==
             "The background service runs 1.4.0, and this is the older 1.3.0, so it was left alone. " <>
               "Run `hal-c2-mc install --allow-downgrade` to move it back to 1.3.0."

    assert_service_unchanged(context)
    context
  end

  step "it goes ahead only when the user explicitly allows a downgrade", context do
    # Asking again is no consent.
    context = Storage.service(context, "install")
    assert context.service_output =~ "--allow-downgrade"
    assert_service_unchanged(context)

    context = Storage.service(context, ["install", "--allow-downgrade"])
    assert context.service_output =~ ~r/^Background service updated\. Logs: /
    assert "systemctl --user restart --no-block hal-c2.service" in calls(context)

    # The service is on 1.3.0 now, so installing it again needs no consent.
    context = Storage.service(context, "install")
    assert context.service_output =~ ~r/^Background service updated\. Logs: /
    context
  end

  # --- installs from a single file (hal-c2#3734) ---------------------------------------------

  step "the single-file MC of 1.4.0 installed the background service", context do
    context |> single_files() |> run_file("1.4.0", ["install"]) |> watched()
  end

  step "the single-file MC of 1.3.0 installed the background service before 1.4.0 did",
       context do
    context = context |> single_files() |> run_file("1.3.0", ["install"])
    assert SingleFile.next_start(context.single_home) == "1.3.0"
    context = run_file(context, "1.4.0", ["install"])
    assert context.service_output =~ ~r/^Background service updated\. /
    assert SingleFile.next_start(context.single_home) == "1.4.0"
    watched(context)
  end

  step "the user runs the single file of 1.3.0 with {string}", %{args: [words]} = context do
    run_file(context, "1.3.0", OptionParser.split(words))
  end

  step "the install says the service was updated, and restarts it", context do
    assert context.service_output =~ ~r/^Background service updated\. Logs: /
    assert "systemctl --user restart --no-block hal-c2.service" in calls(context)
    context
  end

  step ~r/^the service starts (?<version>[\d.]+) next, with the launchers of (?<launchers>[\d.]+)$/,
       %{args: [version, version]} = context do
    assert_release(context.single_home, version)
    # The unit runs that release.
    assert File.read!(unit_path(context)) =~
             Path.join(SingleFile.root(context.single_home), "bin/hal-c2-service")

    context
  end

  step "asking the single file of 1.3.0 for the status changes neither", context do
    context = run_file(context, "1.3.0", ["status"])
    assert List.last(SingleFile.runs(context.single_log)) == "1.4.0 status"
    assert_release(context.single_home, "1.4.0")
    context
  end

  step "the single file of 1.3.0 is stopped at each step of {string}",
       %{args: [words]} = context do
    Map.put(context, :stopped, stopped_at_each_step(context, OptionParser.split(words)))
  end

  step "every time the service starts 1.4.0 next, with the launchers of 1.4.0", context do
    for home <- context.stopped, do: assert_release(home, "1.4.0")
    context
  end

  step "the single file of 1.3.0 is stopped at each step of a start", context do
    Map.put(context, :stopped, stopped_at_each_step(context, []))
  end

  step "every time the next run of either file leaves one version with its own launchers",
       context do
    for home <- context.stopped, version <- ["1.3.0", "1.4.0"], args <- [[], ["status"]] do
      again = copy_home(context, home)
      assert {_, 0} = SingleFile.run(context.single_files[version], again, args)
      assert_release(again, SingleFile.next_start(again))
      # Asking for a start of 1.3.0, which was cut off, moves to it.
      if version == "1.3.0" and args == [], do: assert_release(again, "1.3.0")
    end

    context
  end

  step "a remote update is waiting to be applied", context do
    running_version("1.4.0")
    context = Storage.service(context, "install")

    # What `HalC2.Upgrade` keeps from asking for the restart until the MC is back.
    outcome =
      Storage.as_release(fn ->
        Path.join([HalC2.Paths.data_dir(), "upgrades", "outcome.json"])
      end)

    File.mkdir_p!(Path.dirname(outcome))

    File.write!(
      outcome,
      ~s({"status":"restarting","fromVersion":"1.4.0","targetVersion":"1.5.0"})
    )

    context |> watched() |> Map.put(:update_pending, true)
  end

  step "the install is refused saying an update is pending", context do
    assert context.service_output ==
             "A remote update to 1.5.0 is still pending, so the service was left alone. " <>
               "Wait for it to finish, then retry."

    # Consent to a downgrade is none to interrupting an update.
    context = Storage.service(context, ["install", "--allow-downgrade"])
    assert context.service_output =~ "is still pending"
    context
  end

  step "the service is left as it was", context do
    assert_service_unchanged(context)
    context
  end

  # Upstream #29901.
  step "the background service was pointed at 0.1.6 and is waiting for a restart", context do
    running_version("0.1.5")
    context = Storage.service(context, "install")
    running_version("0.1.6")
    context = Storage.service(context, ["install", "--no-start"])
    assert %{"problems" => ["restart-pending"]} = status()
    context
  end

  step "the user updates to 0.1.6 again without restarting the service", context do
    Storage.service(context, ["install", "--no-start"])
  end

  step "the update ends saying the service is still running the version before 0.1.6",
       context do
    assert context.service_output =~
             ~r/\nThe service is still running 0\.1\.5\. Run `hal-c2-mc restart` to switch\.\z/

    context
  end

  # --- a service for another home (upstream #29872) -----------------------------------------

  step ~r/^a background service that (?<serves>serves a different HAL-C2 home|names no HAL-C2 home|has a status that cannot be read)$/,
       %{args: [serves]} = context do
    other = Mc.tmp_dir(context.mc, "other-home")

    context =
      case serves do
        "names no HAL-C2 home" ->
          t3_code_service(context)

        _ ->
          Storage.service(context, ["install", "--home-dir", other])
      end

    if serves =~ "cannot be read", do: File.chmod!(unit_path(context), 0o000)
    File.rm(context.service_tools)
    Map.merge(context, %{other_home: other, this_home: Mc.tmp_dir(context.mc, "this-home")})
  end

  step "the user restarts the service from this home", context do
    Storage.service(context, ["restart", "--home-dir", context.this_home])
  end

  step "the user uninstalls the service from this home", context do
    Storage.service(context, ["uninstall", "--home-dir", context.this_home])
  end

  step "the other home's service is not restarted", context do
    assert_left_alone(context, "restart")
  end

  step "the service is kept and the user is told to name its home to remove it", context do
    assert_left_alone(context, "uninstall")
  end

  step "the service is removed", context do
    assert context.service_output == "Background service removed."
    assert Storage.service_calls(context.service_tools) != []

    for name <- ~w(hal-c2.service t3code.service),
        do: refute(File.exists?(Storage.unit_path(context, :systemd, name)))

    context
  end

  # --- the home the service serves (upstream #35968, #23878) --------------------------------

  step "the HAL-C2 home's path holds a quote, a backslash, a percent sign and a dollar sign",
       context do
    home = Path.join(Mc.tmp_dir(context.mc, "odd"), ~S(it's "q" \b 100%i $HOME))
    Map.put(context, :service_home, home)
  end

  step "the user installs the background service for that home", context do
    context = Storage.service(context, ["install", "--home-dir", context.service_home])
    assert context.service_output =~ ~r/^Background service installed\. Logs: /
    context
  end

  # As systemd reads the unit (`HalC2.Test.SystemdUnit`), which raises on a value it
  # would expand or split.
  step "systemd reads the unit as starting the MC with that exact home and logging into it",
       context do
    home = context.service_home
    unit = File.read!(unit_path(context))
    assert [exec] = SystemdUnit.values(unit, "ExecStart")
    assert Enum.take(SystemdUnit.exec(exec), -2) == ["--home-dir", home]
    assert [dir] = SystemdUnit.values(unit, "WorkingDirectory")
    assert File.dir?(SystemdUnit.path(dir))

    for key <- ~w(StandardOutput StandardError) do
      assert ["append:" <> log] = SystemdUnit.values(unit, key)
      assert SystemdUnit.path(log) == Path.join([home, "state", "logs", "boot-service.log"])
    end

    context
  end

  step "service status reads the same home back from the unit", context do
    home = context.service_home
    assert Storage.as_release(&HalC2.Service.installed_home/0) == {:mc, home}
    status = Storage.service(context, "status").service_output
    # Current only when the unit is the one this MC writes for that home.
    assert status =~ ~r/\ABackground service: installed\n/
    assert status =~ "\n  Logs: #{Path.join([home, "state", "logs", "boot-service.log"])}\n"
    context
  end

  # The home the MC gets is the one the release's wrapper reads from the unit's own words.
  step "the background service starts with a home whose name ends in a space", context do
    home = Path.join(Mc.tmp_dir(context.mc, "spaced"), "hal c2 ")
    context = Storage.service(context, ["install", "--home-dir", home])
    assert [exec] = SystemdUnit.values(File.read!(unit_path(context)), "ExecStart")

    {started_with, 0} =
      System.cmd(
        "sh",
        [
          "-c",
          ~S|. "$0"; printf %s "$HAL_C2_MC_HOME"|,
          Path.expand("rel/overlays/bin/hal-c2-data-dir")
          | Enum.take(SystemdUnit.exec(exec), -2)
        ],
        env: [{"HAL_C2_MC_HOME", nil}, {"HAL_C2_HOME", nil}]
      )

    # Both the home and its name without the space wait for a restart onto this version.
    for dir <- [home, String.trim(home)] do
      File.mkdir_p!(Path.join(dir, "state"))
      File.write!(Path.join([dir, "state", ".restart-pending"]), HalC2.Upgrade.version())
    end

    World.put_app_env(:home, {:mc, started_with})
    HalC2.Service.started(HalC2.Upgrade.version())
    Map.put(context, :service_home, home)
  end

  step "it reads service state from that exact home", context do
    home = context.service_home
    refute File.exists?(Path.join([home, "state", ".restart-pending"]))
    assert File.exists?(Path.join([String.trim(home), "state", ".restart-pending"]))

    # A command with no flag finds the same home in the unit.
    status = Storage.service(context, "status").service_output
    assert status =~ ~r/\ABackground service: installed\n/
    assert status =~ "\n  Logs: #{Path.join([home, "state", "logs", "boot-service.log"])}\n"
    context
  end

  step "the user requests service status for a custom HAL-C2 home", context do
    home = Path.join(Mc.tmp_dir(context.mc, "custom"), "hal c2")
    context = Storage.service(context, ["status", "--home-dir", home])
    Map.put(context, :service_home, home)
  end

  step "the command suggests installing the service", context do
    assert [_, command] =
             Regex.run(
               ~r/\n  Next: Run `hal-c2-mc (install.*)` to install it\.\z/,
               context.service_output
             )

    Map.put(context, :suggested, command)
  end

  step "the suggested command selects that same home", context do
    context = Storage.service(context, OptionParser.split(context.suggested))
    assert context.service_output =~ ~r/^Background service installed\. Logs: /
    assert Storage.as_release(&HalC2.Service.installed_home/0) == {:mc, context.service_home}
    context
  end

  step "the background service serves the HAL-C2 home {string}", %{args: [name]} = context do
    home = Mc.tmp_dir(context.mc, "srv-home")
    context = Storage.service(context, ["install", "--home-dir", home])
    assert context.service_output =~ ~r/^Background service installed\. Logs: /
    # The projects and threads the service's MC keeps there.
    File.mkdir_p!(Path.join(home, "data"))
    File.write!(Path.join([home, "data", "hal-c2.sqlite"]), "projects and threads")
    Map.merge(context, %{homes: %{name => home}, home_files: files(home)})
  end

  step "the user installs the background service again for {string}", %{args: [name]} = context do
    context = Storage.service(context, ["install", "--home-dir", context.homes[name]])
    assert context.service_output =~ ~r/^Background service updated\. Logs: /
    context
  end

  step "the service serves {string}", %{args: [name]} = context do
    home = context.homes[name]
    assert Storage.as_release(&HalC2.Service.installed_home/0) == {:mc, home}
    assert service_log(context) == Path.join([home, "state", "logs", "boot-service.log"])
    # The unit is the one an install for that home writes, with nothing to repair.
    status = Storage.service(context, ["status", "--home-dir", home]).service_output
    assert status =~ ~r/\ABackground service: installed\n/
    refute status =~ "Next:"
    context
  end

  step "service status without a flag reads {string} from the service",
       %{args: [name]} = context do
    home = context.homes[name]
    status = Storage.service(context, "status").service_output
    assert status =~ ~r/\ABackground service: installed\n/
    assert status =~ "\n  Logs: #{Path.join([home, "state", "logs", "boot-service.log"])}\n"
    context
  end

  step "the user installs the background service without naming a home", context do
    context = Storage.service(context, "install")
    assert context.service_output =~ ~r/^Background service updated\. Logs: /
    context
  end

  step "the service serves the usual HAL-C2 directories", context do
    assert Storage.as_release(&HalC2.Service.installed_home/0) == nil
    [exec] = SystemdUnit.values(File.read!(unit_path(context)), "ExecStart")
    refute "--home-dir" in SystemdUnit.exec(exec)

    assert service_log(context) ==
             Storage.as_release(fn ->
               Path.join([HalC2.Paths.state_dir(), "logs", "boot-service.log"])
             end)

    assert %{"current" => true, "problems" => []} = status()
    context
  end

  step "the files in {string} are left as they were", %{args: [name]} = context do
    assert files(context.homes[name]) == context.home_files
    context
  end

  # --- where no service can run (upstream #27996) -------------------------------------------

  step "the machine has no service manager HAL-C2 supports", context do
    context = Storage.user(context)
    World.put_app_env(:service_platform, {:unix, :freebsd})
    context
  end

  step "the machine runs systemd without a user manager", context do
    context = Storage.user(context)
    log = Storage.service_manager(context)
    Storage.service_state(log, "no-user-manager", true)
    Map.put(context, :service_tools, log)
  end

  step "the user installs the background service on the local network for the HAL-C2 home {string}",
       %{args: [_name]} = context do
    home = Path.join(Mc.tmp_dir(context.mc, "srv"), "hal c2")
    context = Storage.service(context, ["install", "--lan", "--home-dir", home])
    Map.put(context, :service_home, home)
  end

  step "the install changes nothing and names the command that runs the MC in a terminal with that home on the local network",
       context do
    command = "HAL_C2_MC_HOST=0.0.0.0 hal-c2-mc --home-dir '#{context.service_home}'"
    [refusal, hint] = String.split(context.service_output, "\n")
    refute refusal =~ "Background service installed"
    assert hint == "To run the MC without a service, keep a terminal open running `#{command}`."
    assert Storage.service_calls(context.service_tools) == []
    refute File.exists?(unit_path(context))
    refute File.exists?(context.service_home)
    context
  end

  # --- the service's own variables (upstream #19486) ----------------------------------------

  step "the user set {string} in the service environment file in the HAL-C2 home",
       %{args: [name]} = context do
    home = Mc.tmp_dir(context.mc, "srv-home")
    file = Path.join([home, "config", "service.env"])
    File.mkdir_p!(Path.dirname(file))

    text = """
    # through the office proxy
    #{name}="http://proxy.example:3128"
    HAL_C2_MC_HOST=0.0.0.0
    HAL_C2_MC_HOME=/nowhere
    PATH=/nowhere
    """

    File.write!(file, text)
    context = Storage.service(context, ["install", "--home-dir", home])
    Map.merge(context, %{service_home: home, env_file: file, env_text: text, env_name: name})
  end

  step "the background service is installed again or updated", context do
    home = context.service_home
    context = Storage.service(context, ["install", "--home-dir", home])
    assert context.service_output =~ ~r/^Background service updated\. Logs: /
    # What an update leaves the service to do.
    context = Storage.service(context, ["install", "--no-start", "--home-dir", home])
    Storage.service(context, "restart")
  end

  step "the file is left as it was", context do
    assert File.read!(context.env_file) == context.env_text
    context
  end

  step "the MC the service starts next has {string} set", %{args: [name]} = context do
    World.put_os_env(name, "http://inherited.example")
    # A release run in a terminal has its shell's environment.
    World.put_os_env("HAL_C2_WAIT_FOR_HOME", nil)
    World.put_os_env("HAL_C2_MC_HOME", context.service_home)
    Storage.boot_config(:prod)
    assert System.get_env(name) == "http://inherited.example"

    boot = boot_service(context)
    assert System.get_env(name) == "http://proxy.example:3128"
    Map.put(context, :service_boot, boot)
  end

  step "a variable the service sets for itself cannot be overridden from that file", context do
    assert context.service_boot[:home] == {:mc, context.service_home}
    assert context.service_boot[:host] == nil
    refute System.get_env("PATH") =~ "/nowhere"
    assert System.get_env("HAL_C2_MC_HOST") == nil

    # Nor can the file move the folders of a service whose home is the default one.
    for name <- ~w(HAL_C2_WAIT_FOR_HOME HAL_C2_MC_HOME), do: World.put_os_env(name, nil)
    context = Storage.service(context, "install")
    folders = Storage.as_release(&HalC2.Paths.dirs/0)
    file = Path.join(folders.config, "service.env")
    File.mkdir_p!(Path.dirname(file))
    lines = for name <- ["HOME", "XDG_DATA_HOME"], do: "#{name}=/nowhere\n"
    File.write!(file, ["#{context.env_name}=http://default.example\n" | lines])

    boot = boot_service(context)
    assert System.get_env(context.env_name) == "http://default.example"
    env = System.get_env()
    assert HalC2.Paths.mc_dirs(boot[:home], env, HalC2.Paths.user_home()) == folders
    context
  end

  # A PEM key, as upstream #35976 split it, with both kinds of quote and a line that looks
  # like a setting.
  step "service.env contains a quoted multiline variable alongside another setting", context do
    home = Mc.tmp_dir(context.mc, "srv-home")
    file = Path.join([home, "config", "service.env"])
    File.mkdir_p!(Path.dirname(file))
    key = "-----BEGIN KEY-----\nit's \"quoted\" # here\nHTTPS_PROXY=no\n-----END KEY-----\n"
    quoted = String.replace(key, ~s("), ~S(\"))
    text = "SIGNING_KEY=\"#{quoted}\"\nHTTPS_PROXY=http://proxy.example:3128\n"
    File.write!(file, text)

    context = Storage.service(context, ["install", "--home-dir", home])
    vars = %{"SIGNING_KEY" => key, "HTTPS_PROXY" => "http://proxy.example:3128"}
    Map.merge(context, %{env_file: file, env_text: text, env_vars: vars})
  end

  step "the MC starts as the background service", context do
    for name <- Map.keys(context.env_vars), do: World.put_os_env(name, nil)
    boot_service(context)
    context
  end

  step "it has both variables, the multiline one with its newlines and quotes intact", context do
    assert Map.take(System.get_env(), Map.keys(context.env_vars)) == context.env_vars
    context
  end

  # --- JAVA_HOME from the login shell (upstream #22856) -------------------------------------

  step "the user's login shell sets JAVA_HOME to {string}", %{args: [java]} = context do
    shell = Path.join(Mc.tmp_dir(context.mc, "shell"), "login-shell")
    File.write!(shell, "#!/bin/sh\nexport JAVA_HOME=#{sh(java)}\nexec /bin/sh -c \"$2\"\n")
    File.chmod!(shell, 0o755)
    home = Mc.tmp_dir(context.mc, "home")
    env = %{"PATH" => "/usr/bin:/bin", "HOME" => home, "SHELL" => shell}
    Map.put(context, :launch, %{env: env, opts: []})
  end

  step ~r/^the service's own environment (?:has no JAVA_HOME|sets JAVA_HOME to "(?<java>[^"]+)")$/,
       %{args: args} = context do
    case args do
      [java] when java != "" -> put_in(context.launch.env["JAVA_HOME"], java)
      _ -> context
    end
  end

  step "the background service starts the MC", context do
    Map.put(context, :booted, Launch.boot(context.launch))
  end

  step "the MC uses JAVA_HOME {string}", %{args: [java]} = context do
    assert Launch.run(context.booted, ~s(printf %s "$JAVA_HOME")) == {java, 0}
    context
  end

  # --- waiting for space (upstream #25924) ---------------------------------------------------

  step "the MC home or database filesystem has less than 64 MiB free", context do
    # The database on another disk than the home, as a link to it.
    runs =
      for short <- [:home, :database], ends <- [:service_starts, :mc_exits] do
        wrapper = ServiceWrapper.new(Mc.tmp_dir(context.mc, "#{short}-#{ends}"))
        home = Path.join(wrapper.dir, "home")
        database = Path.join(home, "data/hal-c2.sqlite")
        File.mkdir_p!(Path.dirname(database))
        File.write!(Path.join(wrapper.dir, "other-disk.sqlite"), "")
        File.ln_s!(Path.join(wrapper.dir, "other-disk.sqlite"), database)
        places = %{home: home, database: database}

        for place <- [home, Path.dirname(database), database],
            do: ServiceWrapper.free(wrapper, place, 65_536)

        %{wrapper: wrapper, home: home, place: places[short], ends: ends}
      end

    Map.put(context, :spaces, runs)
  end

  step "the service starts or its MC exits", context do
    runs =
      for %{wrapper: wrapper, place: place} = run <- context.spaces do
        if run.ends == :service_starts do
          ServiceWrapper.free(wrapper, place, 65_535)
        else
          # The space ran out while the MC ran, and it asks to be started again (75).
          full = ServiceWrapper.free_script(wrapper, place, 65_535)
          ServiceWrapper.ends(wrapper, "[ $count -eq 1 ] || exit 0; #{full}; exit 75")
        end

        room = ServiceWrapper.free_script(wrapper, place, 65_536)
        ServiceWrapper.on_sleep(wrapper, "[ $count -lt 4 ] || #{room}")
        Map.put(run, :result, ServiceWrapper.run(wrapper, ["--home-dir", run.home]))
      end

    Map.put(context, :spaces, runs)
  end

  step "the service checks space every 30 seconds without repeatedly launching the MC", context do
    for %{wrapper: wrapper, result: {said, _}, place: place} = run <- context.spaces do
      before = if run.ends == :mc_exits, do: ["start"], else: []
      waits = List.duplicate("sleep 30", 4)

      assert {run.ends, before ++ waits} ==
               {run.ends, wrapper |> ServiceWrapper.events() |> Enum.drop(-1)}

      assert said =~ "less than 64 MiB is free at #{place}, so the MC waits."
    end

    context
  end

  step "it starts the MC once both locations have enough space", context do
    for %{wrapper: wrapper, result: {_, status}} <- context.spaces do
      assert wrapper |> ServiceWrapper.events() |> List.last() == "start"
      assert status == 0
    end

    context
  end

  # --- the service's search path --------------------------------------------------------------

  step "a provider tool that is on the user's PATH at install time", context do
    context = Storage.user(context)
    tools = Mc.tmp_dir(context.mc, "my tools")
    tool = provider_tool(tools, "an-agent")
    World.put_os_env("PATH", System.get_env("PATH") <> ":" <> tools)
    Map.put(context, :provider_tool, tool)
  end

  step "the service can start that provider tool", context do
    assert run_by_service(context, context.provider_tool) == {"an-agent ran\n", 0}
    context
  end

  step "the folders where providers are usually installed are searched as well", context do
    # Installed after the service was, where the providers' own installers put them.
    for {folder, name} <- [{".local/bin", "late-agent"}, {".opencode/bin", "other-agent"}] do
      tool = provider_tool(Host.path(context, "~/" <> folder), name)
      assert run_by_service(context, tool) == {"#{name} ran\n", 0}
    end

    context
  end

  # --- a repair that fails -------------------------------------------------------------------

  step "the background service is running", context do
    # The service managers are made once, so both platforms' keep their state.
    context = context |> Storage.user() |> Storage.service("status")

    # On each of the platforms whose service manager can say so.
    services =
      for {platform, manager} <- [{:linux, :systemd}, {:darwin, :launchd}] do
        World.put_app_env(:service_platform, {:unix, platform})
        context = Storage.service(context, "install")
        assert context.service_output =~ ~r/^Background service (installed|updated)\. Logs: /
        name = if manager == :systemd, do: "hal-c2.service", else: "io.github.halc2.service"
        path = Storage.unit_path(context, manager, name)
        # An older definition than the one a repair writes.
        File.write!(path, File.read!(path) <> "\n<!-- before the repair -->\n")
        running = if manager == :systemd, do: "active", else: "loaded"
        assert service_state?(context, running)
        %{platform: platform, path: path, text: File.read!(path), running: running}
      end

    Map.put(context, :services, services)
  end

  step "the user repairs it and the repair fails", context do
    outputs =
      for service <- context.services do
        World.put_app_env(:service_platform, {:unix, service.platform})
        Storage.service_state(context.service_tools, "start-fails-once", true)
        Storage.service(context, "install").service_output
      end

    Map.put(context, :repairs, outputs)
  end

  step "the service that was running before is started again", context do
    for {service, output} <- Enum.zip(context.services, context.repairs) do
      # The repair failed, and says so, with the service back as it was.
      refute output =~ "Background service updated"
      assert output =~ "failed: "
      assert output =~ "The service that was running before was started again."
      assert File.read!(service.path) == service.text

      assert {service.platform, true} ==
               {service.platform, service_state?(context, service.running)}
    end

    context
  end

  # --- a restart from inside (upstream #14361) ------------------------------------------------

  # The command under test is this VM. What runs it stands for the service's MC, whose
  # terminal the command would run in.
  step "the user restarts the service from a terminal in one of its threads", context do
    context = Storage.service(context, "install")
    {parent, 0} = System.cmd("ps", ["-o", "ppid=", "-p", System.pid()])
    state = Path.dirname(context.service_tools)
    File.write!(Path.join(state, "main-pid"), String.trim(parent))

    restarts =
      for {platform, running} <- [linux: "active", darwin: "loaded"] do
        World.put_app_env(:service_platform, {:unix, platform})

        # On a Mac the service is one the login started, and stopping it takes the
        # terminal along.
        if platform == :darwin do
          Storage.service(context, ["install", "--no-start"])
          Storage.service_state(context.service_tools, "loaded", true)
          Storage.service_state(context.service_tools, "ends-caller", true)
        end

        File.rm(context.service_tools)
        output = Storage.service(context, "restart").service_output

        %{
          platform: platform,
          output: output,
          calls: calls(context),
          running: service_state?(context, running)
        }
      end

    Map.put(context, :restarts, restarts)
  end

  step "the user is told the restart is under way", context do
    for restart <- context.restarts,
        do: assert(restart.output =~ ~r/\AThe restart is under way\. This terminal /)

    context
  end

  step "the MC comes back running under the service", context do
    [linux, mac] = context.restarts
    # systemd does the whole restart without the caller, which it ends.
    assert "systemctl --user restart --no-block hal-c2.service" in linux.calls
    assert ["launchctl submit " <> _ | _] = mac.calls

    for restart <- context.restarts,
        do: assert({restart.platform, true} == {restart.platform, restart.running})

    context
  end

  # --- no login session (upstream #29923) -----------------------------------------------------

  step "a Linux host whose user has no login session but a running user service manager",
       context do
    context = Storage.user(context)
    log = Storage.service_manager(context)
    {uid, 0} = System.cmd("id", ["-u"])
    root = Mc.tmp_dir(context.mc, "run-user")
    runtime = Path.join(root, String.trim(uid))
    File.mkdir_p!(runtime)
    World.put_app_env(:runtime_dir_root, root)
    # What only a login session sets, and what logind knows only of a user with one.
    World.put_os_env("XDG_RUNTIME_DIR", nil)
    World.put_os_env("SUDO_USER", nil)
    Storage.service_state(log, "no-session", true)
    File.write!(Path.join(Path.dirname(log), "runtime-dir"), runtime)
    Map.put(context, :service_tools, log)
  end

  step "the service is installed and starts the MC", context do
    for state <- ~w(enabled active linger), do: assert(service_state?(context, state))
    assert %{"installed" => true, "current" => true, "problems" => []} = status()
    assert [_] = SystemdUnit.values(File.read!(unit_path(context)), "ExecStart")
    context
  end

  # --- helpers -------------------------------------------------------------------------------

  defp status, do: Storage.as_release(&HalC2.Service.status/0)

  defp provider_tool(folder, name) do
    File.mkdir_p!(folder)
    tool = Path.join(folder, name)
    File.write!(tool, "#!/bin/sh\necho #{sh(name <> " ran")}\n")
    File.chmod!(tool, 0o755)
    tool
  end

  # Runs `tool` by its name as the MC the installed unit starts would, with a login shell
  # whose profile knows none of the folders.
  defp run_by_service(context, tool) do
    path =
      for raw <- SystemdUnit.values(File.read!(unit_path(context)), "Environment"),
          {"PATH", path} <- [SystemdUnit.env(raw)],
          do: path

    shell = Path.join(Mc.tmp_dir(context.mc, "plain-shell"), "login-shell")
    File.write!(shell, "#!/bin/sh\nexport PATH=/usr/bin:/bin\nexec /bin/sh -c \"$2\"\n")
    File.chmod!(shell, 0o755)
    home = Host.path(context, "~")
    env = %{"PATH" => hd(path), "HOME" => home, "SHELL" => shell}
    Launch.run(Launch.boot(%{env: env, opts: []}), sh(Path.basename(tool)))
  end

  # T3 Code's unit, which keeps no log in a HAL-C2 home and does not say who can reach it.
  defp t3_code_service(context) do
    t3_code_unit(context, :systemd, "t3code.service", "[Service]\nExecStart=/usr/bin/t3 serve\n")
  end

  defp t3_code_agent(context) do
    t3_code_unit(context, :launchd, "com.t3tools.t3code.service", """
    <plist version="1.0"><dict>
    <key>ProgramArguments</key><array><string>/usr/bin/t3</string><string>serve</string></array>
    </dict></plist>
    """)
  end

  defp t3_code_unit(context, manager, name, text) do
    context = Storage.service(context, "status")
    path = Storage.unit_path(context, manager, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
    Map.merge(context, %{t3_code_unit: path, t3_code_text: text})
  end

  # The single files of 1.3.0 and 1.4.0, and the home their MC runs in.
  defp single_files(context) do
    dir = Mc.tmp_dir(context.mc, "single")
    log = Path.join(dir, "runs.log")

    files =
      for version <- ["1.3.0", "1.4.0"],
          into: %{},
          do: {version, SingleFile.build(dir, version, log)}

    Map.merge(context, %{
      single_files: files,
      single_home: Mc.tmp_dir(context.mc, "single-home"),
      single_log: log
    })
  end

  # Runs the single file of `version`, then the command its script handed on, as the release
  # the script ran.
  defp run_file(context, version, args) do
    assert {_, 0} = SingleFile.run(context.single_files[version], context.single_home, args)
    [ran | ^args] = context.single_log |> SingleFile.runs() |> List.last() |> String.split(" ")
    running_version(ran)
    World.put_os_env("RELEASE_ROOT", SingleFile.root(context.single_home))
    Storage.service(context, args)
  end

  # The homes left by a 1.3.0 file killed at its first step, at its second, and so on until
  # it takes no more.
  defp stopped_at_each_step(context, args) do
    homes =
      Enum.reduce_while(Stream.iterate(1, &(&1 + 1)), [], fn n, homes ->
        home = copy_home(context, context.single_home)

        case SingleFile.run(context.single_files["1.3.0"], home, args, stop_at: n) do
          {_, 0} -> {:halt, homes}
          {_, 137} -> {:cont, [home | homes]}
        end
      end)

    # Unpacking alone takes more steps than this.
    assert length(homes) > 3
    homes
  end

  defp copy_home(context, home) do
    copy = Mc.tmp_dir(context.mc, "stopped-home")
    File.cp_r!(home, copy)
    copy
  end

  defp assert_release(home, version) do
    assert SingleFile.next_start(home) == version
    assert SingleFile.launchers(home) == [version]
  end

  defp unit_path(context), do: Storage.unit_path(context, :systemd, "hal-c2.service")

  # The log the installed unit writes to, as systemd reads it.
  defp service_log(context) do
    ["append:" <> log] = SystemdUnit.values(File.read!(unit_path(context)), "StandardOutput")
    SystemdUnit.path(log)
  end

  # Every file under `dir` with its contents.
  defp files(dir) do
    for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true),
        File.regular?(path),
        into: %{},
        do: {Path.relative_to(path, dir), File.read!(path)}
  end

  # The config a release boots with under the installed unit: its variables, and the home
  # its command names, if any, which `hal-c2-data-dir` puts in the environment.
  defp boot_service(context) do
    unit = File.read!(unit_path(context))
    env = unit |> Storage.unit_env() |> Map.new()

    for name <- ~w(HAL_C2_WAIT_FOR_HOME HAL_C2_MC_HOST HAL_C2_HOST),
        do: World.put_os_env(name, env[name])

    [exec] = SystemdUnit.values(unit, "ExecStart")

    home =
      case exec |> SystemdUnit.exec() |> Enum.take(-2) do
        ["--home-dir", home] -> home
        _ -> nil
      end

    World.put_os_env("HAL_C2_MC_HOME", home)
    Storage.boot_config(:prod)
  end

  # The address a release started with the installed unit's environment listens on.
  defp listens_on(context) do
    env = context |> unit_path() |> File.read!() |> Storage.unit_env() |> Map.new()
    for name <- ~w(HAL_C2_MC_HOST HAL_C2_HOST), do: World.put_os_env(name, env[name])
    Storage.boot_config(:prod)[:host] || "127.0.0.1"
  end

  # A restart or uninstall from this home changed nothing, and named the other one's.
  defp assert_left_alone(context, verb) do
    assert context.service_output =~ "The background service serves another HAL-C2 home"
    assert context.service_output =~ "`hal-c2-mc #{verb} --home-dir #{context.other_home}`"
    assert Storage.service_calls(context.service_tools) == []
    assert File.exists?(unit_path(context))
    assert Storage.as_release(&HalC2.Service.installed_home/0) == {:mc, context.other_home}
    context
  end

  # The version the installing `hal-c2-mc` is.
  defp running_version(version) do
    key = {HalC2.Upgrade, :version}
    HalC2.PersistentTerm.put(key, version)
    ExUnit.Callbacks.on_exit({:running_version, self()}, fn -> :persistent_term.erase(key) end)
  end

  # Keeps the unit as it is now, for `assert_service_unchanged/1`.
  defp watched(context) do
    File.rm(context.service_tools)
    Map.put(context, :unit_before, File.read!(unit_path(context)))
  end

  defp assert_service_unchanged(context) do
    assert File.read!(unit_path(context)) == context.unit_before
    assert calls(context) == []
    assert service_state?(context, "active")
  end

  defp calls(context), do: Storage.service_calls(context.service_tools)

  defp service_state?(context, name),
    do: File.exists?(Path.join(Path.dirname(context.service_tools), name))

  # A project with the thread "Work", and the service with a stand-in for the system's
  # program and its timers in this process's mailbox.
  defp keep_awake(context) do
    fake = FakeKeepAwake.new(Mc.tmp_dir(context.mc, "awake"))
    World.put_app_env(:keep_awake, fake.commands)
    Mc.ensure(HalC2.Settings)
    Mc.ensure({KeepAwake, schedule: FakeKeepAwake.schedule()})

    context
    |> World.create_project("shop")
    |> World.create_thread("Work", "shop")
    |> Map.put(:fake, fake)
  end

  defp log_in_at_the_screen(%{fake: fake}) do
    session = "Class=user\nState=active\nType=wayland\nSeat=seat0\n"
    FakeKeepAwake.log_in(fake, "desktop", session)
  end

  # The hold lasts the whole minute.
  defp a_minute_passes do
    assert KeepAwake.holding?()
    assert_received {:timer, timer, 60_000}
    send(KeepAwake, timer)
  end

  # Nothing keeps the computer awake: the one program that did has ended.
  defp released(%{fake: fake}) do
    refute KeepAwake.holding?()
    assert FakeKeepAwake.await(fake, :end) == FakeKeepAwake.await(fake, :start)
    refute FakeKeepAwake.event?(fake)
  end

  # The agent of the thread `kind` asks for an answer or an approval.
  defp ask(context, kind) do
    at = World.iso_from_now(0)

    World.put_entity(context, kind, "runtime-request", "rr-#{kind}", %{
      "s" => %{
        "id" => "rr-#{kind}",
        "threadId" => World.thread_id(context, kind),
        "kind" => kind,
        "status" => "pending",
        "createdAt" => at,
        "updatedAt" => at
      }
    })
  end

  # A foreground client's report on `scopes`, once the policy has it.
  defp report_activity(context, scopes, extra \\ %{}) do
    policy = HalC2.Test.Mc.ensure(BackgroundPolicy)
    :erlang.trace(policy, true, [:receive])

    report =
      Map.merge(
        %{
          "clientId" => "web-1",
          "clientKind" => "web",
          "visible" => true,
          "focused" => true,
          "recentlyInteracted" => true,
          "appState" => "active",
          "lowPowerMode" => "false",
          "batteryState" => "charging",
          "scopes" => scopes
        },
        extra
      )

    {reply, context} = World.call(context, "server.reportClientActivity", report)
    assert reply == {:ok, nil}
    assert_receive {:trace, ^policy, :receive, {:"$gen_cast", {:lease, _, _, _}}}, 2_000
    Map.put(context, :policy, policy)
  end

  defp vcs_status(context), do: %{"type" => "vcs-status", "cwd" => World.project(context).root}

  defp ms(text) do
    [n, unit] = String.split(text)
    n = String.to_integer(n)

    case unit do
      "seconds" -> :timer.seconds(n)
      "minutes" -> :timer.minutes(n)
    end
  end
end
