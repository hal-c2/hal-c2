defmodule HalC2.Steps.Settings.Updates do
  @moduledoc """
  Steps for features/settings/updates.feature: server updates with progress (the
  release from `HalC2.Steps.Settings.HotCodeUpgrade`), desktop app updates
  (`HalC2.DesktopUpdate`) and provider updates (`HalC2.ProviderUpdates`).

  For a desktop app update the MC is one the desktop app started
  (`HAL_C2_DESKTOP_HOST=1`), and the app is a socket on its bootstrap session that
  listens for update control messages and answers with the reports a scenario lays
  out. A client asks with a `serverUpdate` subscription, as the clients do.

  Providers are fake CLIs under the MC's home, laid out the way each installer
  lays them out, as `HalC2.ProviderUpdatesTest` does. `--version` prints the version
  in the file beside the script; an update writes 9.9.9 there, after the seconds in
  `delay`, or says what `stderr` holds and fails. The latest release
  is 9.9.9, as if already read from the registry.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Steps.Providers.ModelsManifest
  alias HalC2.Steps.Settings.HotCodeUpgrade
  alias HalC2.Test.HeldCommand
  alias HalC2.Test.Machines
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.Test.ReleaseHost
  alias HalC2.Test.WsClient
  alias HalC2.Upgrade.Source

  @latest "9.9.9"
  @drivers %{"Codex" => "codex", "Claude" => "claudeAgent"}

  @fake_codex Path.expand("../../support/fake_codex.py", __DIR__)

  # A provider CLI: `--version`, Claude's own `update`, and Codex's app-server, which
  # answers the check after an update.
  @cli """
  #!/bin/sh
  dir=$(dirname "$(readlink -f "$0")")
  case "$1" in
    --version) printf "$(cat "$dir/format")\\n" "$(cat "$dir/version")" ;;
    update)
      [ -f "$dir/delay" ] && sleep "$(cat "$dir/delay")"
      [ -f "$dir/progress" ] && sh "$dir/progress"
      if [ -f "$dir/stderr" ]; then cat "$dir/stderr" >&2; exit 1; fi
      echo 9.9.9 > "$dir/version" ;;
    *) exec python3 -u #{sh(@fake_codex)} "$@" ;;
  esac
  """

  # npm at a global prefix: logs its arguments and installs 9.9.9 of Codex.
  @npm """
  #!/bin/sh
  prefix=$(dirname "$(dirname "$0")")
  echo "$@" >> "$prefix/npm.log"
  echo 9.9.9 > "$prefix/lib/node_modules/@openai/codex/bin/version"
  """

  # --- server updates ----------------------------------------------------------------------

  step "the user updates the server to {string} with progress", %{args: [version]} = context do
    context = HotCodeUpgrade.cached_bundle(context, version, :hot)
    {client, id} = start_update(World.client(context), version)
    {frames, client} = collect(client, id, [])
    context |> World.put_client(client) |> Map.put(:update_frames, frames)
  end

  step "the user sees it downloading, then installing", context do
    stages =
      for %{"t" => "serverUpdate", "event" => %{"type" => "progress", "stage" => stage}} <-
            context.update_frames,
          do: stage

    assert stages == ["downloading", "installing"]
    context
  end

  step "the update ends as complete", context do
    assert [
             %{"t" => "serverUpdate", "event" => %{"type" => "complete", "result" => result}},
             %{"t" => "end"}
           ] = Enum.take(context.update_frames, -2)

    assert %{"targetVersion" => "1.4.0", "method" => "hot-upgrade"} = result
    assert HalC2.Upgrade.version() == "1.4.0"
    context
  end

  # The first update waits on a download that never answers.
  step "a server update is in progress", context do
    context = HotCodeUpgrade.running_release(context)
    {:ok, listen} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, port} = :inet.port(listen)
    World.put_env("HAL_C2_UPGRADE_URL", "http://127.0.0.1:#{port}/{version}.tar.gz")

    {client, id} = start_update(Mc.connect(context.mc), "1.4.0")

    {_frame, client} =
      Mc.await(client, &(&1["id"] == id and &1["event"]["stage"] == "downloading"))

    context |> World.put_client("first", client) |> Map.put(:listen, listen)
  end

  step "the user starts another server update", context do
    {reply, context} = World.call(context, "server.updateServer", %{"targetVersion" => "1.4.1"})
    Map.put(context, :reply, reply)
  end

  step "the second update is refused", context do
    assert {:error, "ServerSelfUpdateError", %{"reason" => reason}} = context.reply
    assert reason =~ "already in progress"
    assert HalC2.Upgrade.version() == "1.3.0"
    context
  end

  # --- the release location ----------------------------------------------------------------

  # The bundle is at the release location alone, so an update downloads it.
  defp released(context, answer) do
    {context, archive} = HotCodeUpgrade.bundle(context, "1.4.0", :hot)
    System.delete_env("HAL_C2_UPGRADE_URL")
    ReleaseHost.start(archive, bundle_name(), answer)
    context
  end

  defp sockets do
    {:ok, pids} = ThousandIsland.connection_pids(HalC2.Web.Listener)
    pids
  end

  defp bundle_name, do: Source.file_name("1.4.0", HalC2.Upgrade.platform())

  step "the release host returns a transient gateway timeout once while fetching checksums or the runtime archive",
       context do
    ReleaseHost.put(:upgrade_retry_ms, [1, 1])

    released(context, fn name, count ->
      if count == 1 and not String.ends_with?(name, ".minisig"), do: 504, else: :ok
    end)
  end

  step "a server self-update runs", context do
    {client, id} = start_update(World.client(context), "1.4.0")
    {frames, client} = collect(client, id, [])
    context |> World.put_client(client) |> Map.put(:update_frames, frames)
  end

  step "the updater retries the transient download failure and completes the update", context do
    for file <- [bundle_name() <> ".sha256", bundle_name()] do
      assert_received {:release_host, ^file, 1}
      assert_received {:release_host, ^file, 2}
    end

    assert %{"event" => %{"type" => "complete"}} = Enum.at(context.update_frames, -2)
    assert HalC2.Upgrade.version() == "1.4.0"
    context
  end

  step "the user started updating a remote server", context do
    test = self()
    name = bundle_name()

    context =
      released(context, fn asked, _count ->
        if asked == name do
          send(test, {:download_held, self()})
          receive(do: (:send_the_bundle -> :ok))
        else
          :ok
        end
      end)

    # Another client hears of the update's end once the first is gone.
    context = World.put_client(context, Mc.config(World.client(context)))
    others = sockets()
    {client, _id} = start_update(Mc.connect(context.mc), "1.4.0")
    [socket] = sockets() -- others
    context |> World.put_client("remote", client) |> Map.put(:remote_socket, socket)
  end

  step "the client disconnects while the update downloads", context do
    assert_receive {:download_held, download}, HalC2.Test.Wait.ms()
    ref = Process.monitor(context.remote_socket)
    context = World.disconnect(context, "remote")
    # The MC knows the client is gone before the download goes on.
    assert_receive {:DOWN, ^ref, _, _, _}, HalC2.Test.Wait.ms()
    assert HalC2.Upgrade.version() == "1.3.0"
    send(download, :send_the_bundle)
    context
  end

  step "the update carries on to the end", context do
    {ready, client} = Mc.await(World.client(context), &(&1["t"] == "config.ready"))
    assert ready["updateOutcome"]["status"] == "committed"
    World.put_client(context, client)
  end

  step "the client sees the server's new version when it reconnects", context do
    client = Mc.connect(context.mc)
    client = Mc.sub(client, 1, %{"type" => "config", "mc" => Atom.to_string(node())})
    {frame, client} = Mc.await_config(client, 1)
    assert frame["config"]["environment"]["serverVersion"] == "1.4.0"
    assert frame["updateOutcome"]["status"] == "committed"
    World.put_client(context, "remote", client)
  end

  # --- desktop app updates -------------------------------------------------------------------

  step "this server was not started by the desktop app", context do
    System.delete_env("HAL_C2_DESKTOP_HOST")
    Mc.ensure(HalC2.DesktopUpdate)
    context
  end

  # As the MC's descriptor tells clients there is nothing to drive, the request goes
  # to the service itself.
  step "a client asks for a desktop update", context do
    if context[:desktop],
      do: ask(context),
      else: Map.put(context, :reply, HalC2.DesktopUpdate.update())
  end

  # A client asks with a `serverUpdate` subscription; the desktop app answers the
  # request with its plays.
  @doc false
  def ask(context) do
    {client, id} = start_update(World.client(context), "latest")
    context = World.put_client(context, client) |> Map.put(:update_id, id)
    {request, context} = control(context, "requestDesktopUpdate")
    context = Enum.reduce(context.plays, context, &play(&2, &1, request))
    {frames, client} = collect(World.client(context), id, [])
    context |> World.put_client(client) |> Map.put(:update_frames, frames)
  end

  step "the request fails saying the server cannot drive a desktop update", context do
    assert {:error, %{"_tag" => "ServerSelfUpdateError", "reason" => reason}} = context.reply
    assert reason =~ "was not started by the HAL-C2 desktop app"
    assert HalC2.Upgrade.capability() != "desktop-managed"
    context
  end

  step "the desktop app is already on the latest version", context do
    desktop_plays(context, [{:run, report("idle", %{}, %{"outcome" => "up-to-date"})}])
  end

  step "the request says the desktop app is already up to date on its version", context do
    assert failure(context) ==
             "The HAL-C2 desktop app on this machine is already up to date on 1.2.3."

    context
  end

  step ~r/^the desktop app checks, finds "(?<version>[^"]+)", downloads it and has it ready to install$/,
       %{args: [version]} = context do
    found = %{"availableVersion" => version}
    downloaded = Map.put(found, "downloadedVersion", version)

    desktop_plays(context, [
      {:run, report("checking")},
      {:run, report("available", found)},
      {:run, report("downloading", Map.put(found, "downloadPercent", 10))},
      {:run, report("downloading", Map.put(found, "downloadPercent", 60))},
      {:run, report("downloaded", downloaded)},
      {:run, report("downloaded", downloaded, %{"outcome" => "ready-to-install"})}
    ])
  end

  step "it also sends a failure that belongs to an earlier request", context do
    earlier =
      report("error", %{"message" => "an earlier failure"}, %{
        "requestId" => "desktop-update-earlier",
        "outcome" => "failed",
        "reason" => "an earlier failure"
      })

    %{context | plays: [{:as_is, earlier} | context.plays]}
  end

  step ~r/^the client is told "(?<first>\w+)" once, then "(?<second>\w+)"$/,
       %{args: [first, second]} = context do
    assert stages(context) == [first, second]
    context
  end

  step "the update's target version is {string}", %{args: [version]} = context do
    assert %{"t" => "serverUpdate", "event" => %{"type" => "complete", "result" => result}} =
             Enum.at(context.update_frames, -2)

    assert %{"targetVersion" => ^version, "method" => "desktop-app"} = result
    # A ready update is installed from the MC, for the run that prepared it.
    {commit, context} = control(context, "commitDesktopUpdate")
    assert commit == result["desktopUpdateToken"]
    context
  end

  step "the earlier request's failure is not shown", context do
    assert List.last(context.update_frames)["t"] == "end"
    refute Enum.any?(context.update_frames, &(&1["t"] == "error"))
    context
  end

  step ~r/^the desktop app reports that the update failed because "(?<reason>[^"]+)"$/,
       %{args: [reason]} = context do
    failed = report("error", %{}, %{"outcome" => "failed", "reason" => reason})
    desktop_plays(context, [{:run, report("checking")}, {:run, failed}])
  end

  step "the desktop app stops reporting before it has an outcome", context do
    desktop_plays(context, [{:run, report("checking")}, :hang_up])
  end

  step "the request fails saying {string}", %{args: [reason]} = context do
    assert failure(context) == reason
    context
  end

  step "a desktop update is in progress", context do
    context = desktop_plays(context, [{:run, report("checking")}])
    {client, id} = start_update(Mc.connect(context.mc), "latest")
    context = World.put_client(context, "first", client)
    {request, context} = control(context, "requestDesktopUpdate")
    context = play(context, {:run, report("checking")}, request)
    first = World.client(context, "first")

    {_, first} =
      Mc.await(first, &(&1["id"] == id and &1["event"]["stage"] == "downloading"), 10_000)

    context |> World.put_client("first", first) |> Map.put(:request, request)
  end

  step "a client asks for another desktop update", context do
    {reply, context} = World.call(context, "server.updateServer", %{"targetVersion" => "latest"})
    Map.put(context, :reply, reply)
  end

  step "the request fails saying a desktop app update is already in progress", context do
    assert {:error, "ServerSelfUpdateError", %{"reason" => reason}} = context.reply
    assert reason == "A desktop app update is already in progress."
    context
  end

  step "the client that asked for it goes away", context do
    Mint.HTTP.close(World.client(context, "first").conn)
    context
  end

  step "the MC tells the desktop app to cancel that update", context do
    {cancelled, context} = control(context, "cancelDesktopUpdate")
    assert cancelled == context.request
    context
  end

  step "a new desktop update can be asked for", context do
    {_client, _id} = start_update(World.client(context), "latest")
    {request, context} = control(context, "requestDesktopUpdate")
    assert request != context.request
    context
  end

  step "a desktop update was prepared and is ready to install", context do
    ready =
      report("downloaded", %{"downloadedVersion" => "1.2.4"}, %{"outcome" => "ready-to-install"})

    context = desktop_plays(context, [{:run, ready}])
    context = ask(context)
    assert List.last(context.update_frames)["t"] == "end"
    {request, context} = control(context, "commitDesktopUpdate")
    Map.put(context, :request, request)
  end

  step "a client asks for a desktop update again", context do
    {client, id} = start_update(World.client(context), "latest")
    context |> World.put_client(client) |> Map.put(:update_id, id)
  end

  step "the MC does not refuse it as already in progress", context do
    {request, context} = control(context, "requestDesktopUpdate")
    assert request != context.request
    Mc.refute_frame(World.client(context), &(&1["t"] == "error"))
    context
  end

  # Nothing is allowed any time: the deadline passes as soon as the run, or the
  # install, starts.
  step "the desktop app does not finish the update for longer than allowed", context do
    World.put_app_env(:desktop_update_timeout, 0)
    context = desktop_plays(context, [])
    ask(context)
  end

  step "a client's desktop update is committed and the app stopped its MC to install", context do
    Mc.ensure(HalC2.Settings)

    ready =
      report("downloaded", %{"downloadedVersion" => "1.2.4"}, %{"outcome" => "ready-to-install"})

    context = desktop_plays(context, [{:run, ready}])
    context = ask(context)
    {request, context} = control(context, "commitDesktopUpdate")
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    Mc.ensure(HalC2.DesktopUpdate)
    Mc.ensure(HalC2.Settings)

    assert {200, %{"access_token" => access}} =
             Mc.exchange(context.mc, "desktop-update-token", %{"client_label" => "HAL-C2 desktop"})

    desktop = Mc.sub(Mc.connect_as(context.mc, access), 1, %{"type" => "desktopUpdateControl"})
    context |> Map.put(:desktop, desktop) |> Map.put(:request, request)
  end

  step "the app reconnects and reports that the install failed because {string}",
       %{args: [reason]} = context do
    send_report(
      context,
      report("downloaded", %{}, %{
        "requestId" => context.request,
        "outcome" => "failed",
        "reason" => reason
      })
    )
  end

  step "the app relaunched and reconnects", context do
    send_report(context, report("idle"))
  end

  step "the MC's last update outcome is failed saying {string}", %{args: [reason]} = context do
    _ = HalC2.DesktopUpdate.latest()
    assert %{"status" => "failed", "reason" => ^reason} = HalC2.Upgrade.outcome()
    context
  end

  step "no install is left waiting and no failure is recorded", context do
    _ = HalC2.DesktopUpdate.latest()
    assert :sys.get_state(HalC2.DesktopUpdate).install == nil
    # An outcome is global to the VM: an earlier scenario's may still be there.
    refute match?(%{"id" => id} when id == context.request, HalC2.Upgrade.outcome())
    context
  end

  step "the MC cannot write its update state", context do
    block_upgrades_dir()
    context
  end

  step "a client's desktop update is ready to install", context do
    Mc.ensure(HalC2.Settings)

    ready =
      report("downloaded", %{"downloadedVersion" => "1.2.4"}, %{"outcome" => "ready-to-install"})

    context |> desktop_plays([{:run, ready}]) |> ask()
  end

  step "the desktop app is told to cancel and not to install", context do
    {_request, context} = control(context, "cancelDesktopUpdate")
    context
  end

  step "the MC stops being able to write its update state", context do
    block_upgrades_dir()
    config = Mc.sub(Mc.connect(context.mc), 2, %{"type" => "config", "mc" => mc()})
    {_, config} = Mc.await(config, &(&1["t"] == "config"))
    World.put_client(context, "config", config)
  end

  step "clients watching the MC's config are told it failed saying {string}",
       %{args: [reason]} = context do
    {frame, _config} =
      Mc.await(
        context.clients["config"],
        &(&1["updateOutcome"]["id"] == context.request)
      )

    assert frame["updateOutcome"]["reason"] == reason
    context
  end

  step "the MC keeps running with no install left waiting", context do
    _ = HalC2.DesktopUpdate.latest()
    assert :sys.get_state(HalC2.DesktopUpdate).install == nil
    context
  end

  step "the MC's descriptor says the desktop app updates it", context do
    context = desktop_plays(context, [])
    capabilities = HalC2.Environment.descriptor()["capabilities"]
    assert capabilities["serverSelfUpdate"] == "desktop-managed"
    assert capabilities["desktopAppUpdate"] == true
    context
  end

  step ~r/^the desktop app started its local MC where self-update is (?<state>unavailable, such as an extracted Linux package|available, even when the nightly channel is blocked by policy)$/,
       %{args: [state]} = context do
    # What the app's updater says of itself when it connects.
    connect_report =
      if String.starts_with?(state, "available"),
        do: report("idle", %{"channel" => "latest"}),
        else: report("disabled", %{"enabled" => false})

    desktop_plays(context, [], connect_report)
  end

  step ~r/^the MC's descriptor (?<state>advertises|does not advertise) desktop-app-managed updates$/,
       %{args: [state]} = context do
    {config, _client} =
      context.mc
      |> Mc.connect()
      |> Mc.sub(1, %{"type" => "config", "mc" => mc()})
      |> Mc.await(&(&1["t"] == "config"))

    for descriptor <- [HalC2.Environment.descriptor(), config["config"]["environment"]] do
      capabilities = descriptor["capabilities"]
      assert Map.get(capabilities, "desktopAppUpdate", false) == (state == "advertises")
      # Either way the update is the app's, so no client offers to install one itself.
      assert capabilities["serverSelfUpdate"] == "desktop-managed"
    end

    context
  end

  step "the desktop app does not report an install for longer than allowed", context do
    World.put_app_env(:desktop_install_timeout, 0)
    Mc.ensure(HalC2.Settings)

    ready =
      report("downloaded", %{"downloadedVersion" => "1.2.4"}, %{"outcome" => "ready-to-install"})

    context = desktop_plays(context, [{:run, ready}])
    config = Mc.sub(Mc.connect(context.mc), 2, %{"type" => "config", "mc" => mc()})
    {_, config} = Mc.await(config, &(&1["t"] == "config"))
    context = World.put_client(context, "config", config)
    ask(context)
  end

  step ~r/^the update fails saying the desktop app (?<message>.+)$/,
       %{args: [message]} = context do
    reason = "The desktop app #{message}."

    case message do
      "did not finish the update in time" ->
        assert failure(context) == reason
        {cancelled, context} = control(context, "cancelDesktopUpdate")
        assert is_binary(cancelled)
        context

      "did not report an install result in time" ->
        {frame, config} = Mc.await(World.client(context, "config"), &(&1["t"] == "config.ready"))

        assert %{"status" => "failed", "reason" => ^reason, "targetVersion" => "1.2.4"} =
                 frame["updateOutcome"]

        World.put_client(context, "config", config)
    end
  end

  # --- provider updates ----------------------------------------------------------------------

  step ~r/^(?<provider>Codex|Claude) is installed with (?<installer>Homebrew|a global npm install|its own updater) and a newer version is released$/,
       %{args: [provider, installer]} = context do
    install(context, provider, installer)
  end

  step "the MC checks provider versions", context do
    check(context)
  end

  step ~r/^(?<provider>Codex|Claude) is reported behind the latest version with an update command$/,
       %{args: [provider]} = context do
    advisory = advisory(context, provider)
    assert advisory["status"] == "behind_latest"
    assert advisory["currentVersion"] == "0.1.0"
    assert advisory["latestVersion"] == @latest
    assert advisory["canUpdate"]
    assert advisory["updateCommand"] == update_command(context, provider)
    context
  end

  step "Codex is behind the latest version", context do
    context = context |> install("Codex", "a global npm install") |> check()
    assert advisory(context, "Codex")["status"] == "behind_latest"
    context
  end

  step "the MC runs Codex's update command", context do
    prefix = Path.join(context.mc.home, "npm")
    assert {:ok, %{"providers" => providers}} = context.reply

    assert File.read!(Path.join(prefix, "npm.log")) ==
             "install -g --prefix #{prefix} @openai/codex@latest\n"

    Map.put(context, :providers, providers)
  end

  step "Codex is reported current", context do
    advisory = advisory(context, "Codex")
    assert advisory["status"] == "current"
    assert advisory["currentVersion"] == @latest
    context
  end

  step "updating Codex takes longer than the MC waits", context do
    context = install(context, "Codex", "a global npm install")
    npm = Path.join([context.mc.home, "npm", "bin", "npm"])
    File.write!(npm, "#!/bin/sh\nsleep 5\n")
    File.chmod!(npm, 0o755)
    World.put_app_env(:provider_update_minute, 10)
    context
  end

  step "Codex is not installed", context do
    context = context |> setup_providers() |> watch_lookups()
    World.put_app_env(:codex_command, ["hal-c2-test-no-codex"])
    context
  end

  step ~r/^Codex is (?<state>disabled|installed but reports no version)$/,
       %{args: [state]} = context do
    context = context |> install("Codex", "a global npm install") |> watch_lookups()

    if state == "disabled" do
      World.update_settings(context, %{"providers" => %{"codex" => %{"enabled" => false}}})
    else
      codex = Path.join(context.mc.home, "npm/lib/node_modules/@openai/codex/bin")
      for file <- ["format", "version"], do: File.write!(Path.join(codex, file), "")
      context
    end
  end

  # Version checks run, nothing is known of Codex's latest release, and an npm on the PATH
  # logs who asks it for one (`npm-lookups.log`).
  defp watch_lookups(context) do
    npm = Path.join(context.mc.home, "lookup-bin/npm")
    File.mkdir_p!(Path.dirname(npm))
    log = Path.join(context.mc.home, "npm-lookups.log")
    File.write!(npm, "#!/bin/sh\necho \"$*\" >> #{sh(log)}\necho '\"9.9.9\"'\n")
    File.chmod!(npm, 0o755)
    World.put_os_env("PATH", Path.dirname(npm) <> ":" <> System.get_env("PATH"))
    :persistent_term.erase({HalC2.ProviderUpdates, "codex"})
    World.put_app_env(:provider_update_checks, true)
    context
  end

  step "no latest version is looked up for Codex", context do
    codex = Enum.find(context.providers, &(&1["instanceId"] == "codex"))
    assert get_in(codex, ["versionAdvisory", "latestVersion"]) == nil
    refute :persistent_term.get({HalC2.ProviderUpdates, "codex", :reading}, false)
    assert :persistent_term.get({HalC2.ProviderUpdates, "codex"}, nil) == nil

    log =
      with {:error, :enoent} <- File.read(context.mc.home <> "/npm-lookups.log"), do: {:ok, ""}

    assert {:ok, asked} = log
    refute asked =~ "@openai/codex"
    context
  end

  step "Codex was installed in a way the MC cannot update", context do
    context = setup_providers(context)
    World.put_app_env(:codex_command, [cli(context, "opt/codex", "bin/codex", "codex-cli %s")])
    context
  end

  # A newer model catalog is out too, which the checks would bring.
  step "the user turned off provider update checks", context do
    context =
      context
      |> ModelsManifest.publish_newer()
      |> install("Codex", "a global npm install")
      |> World.update_settings(%{"enableProviderUpdateChecks" => false})

    assert HalC2.Settings.settings()["enableProviderUpdateChecks"] == false
    context
  end

  step "the MC would check provider versions", context do
    check(context)
  end

  # The latest release is known here, yet not reported, nor read again.
  step "no version check is made", context do
    advisory = advisory(context, "Codex")
    assert advisory["status"] == "unknown"
    assert advisory["latestVersion"] == nil
    assert advisory["currentVersion"] == "0.1.0"
    refute :persistent_term.get({HalC2.ProviderUpdates, "codex", :reading}, false)
    context
  end

  # --- version order -------------------------------------------------------------------------

  # `HalC2.ProviderUpdates.newer?/2` is the one place the MC orders release versions;
  # `prop/hal_c2/provider_versions_prop_test.exs` states its laws.
  step "an environment runs {string}", %{args: [version]} = context do
    context = install(context, "Codex", "a global npm install")
    codex = Path.join([context.mc.home, "npm/lib/node_modules/@openai/codex/bin"])
    File.write!(Path.join(codex, "version"), version <> "\n")
    Map.put(context, :running, version)
  end

  step "{string} is released", %{args: [version]} = context do
    HalC2.PersistentTerm.put(
      {HalC2.ProviderUpdates, "codex"},
      {version, System.monotonic_time(:millisecond)}
    )

    context |> check() |> Map.put(:released, version)
  end

  step "{string} is offered as an update", %{args: [version]} = context do
    advisory = advisory(context, "Codex")
    assert advisory["currentVersion"] == context.running
    assert advisory["latestVersion"] == version
    assert advisory["status"] == "behind_latest"
    context
  end

  step ~r/^two prereleases differ only in the identifiers "(?<low>[^"]+)" and "(?<high>[^"]+)"$/,
       %{args: [one, other]} = context do
    Map.put(context, :pair, {"1.0.0-" <> one, "1.0.0-" <> other})
  end

  step ~r/^two prereleases end in "(?<one>\d+)" and "(?<other>\d+)"$/,
       %{args: [one, other]} = context do
    Map.put(context, :pair, {"1.0.0-rc." <> one, "1.0.0-rc." <> other})
  end

  step "the updater compares them", context do
    {one, other} = context.pair

    Map.put(
      context,
      :order,
      {HalC2.ProviderUpdates.newer?(one, other), HalC2.ProviderUpdates.newer?(other, one)}
    )
  end

  # Byte order, whatever LC_ALL says: the comparison never asks the locale.
  step ~r/^it ranks "(?<first>[^"]+)" before "(?<second>[^"]+)" in every locale$/,
       %{args: [first, second]} = context do
    {one, other} = context.pair
    assert String.ends_with?(one, first) and String.ends_with?(other, second)
    assert {false, true} = context.order

    for locale <- ["C", "en_US.UTF-8", "tr_TR.UTF-8", "sv_SE.UTF-8"] do
      previous = System.get_env("LC_ALL")
      System.put_env("LC_ALL", locale)
      assert HalC2.ProviderUpdates.newer?(other, one)
      refute HalC2.ProviderUpdates.newer?(one, other)
      if previous, do: System.put_env("LC_ALL", previous), else: System.delete_env("LC_ALL")
    end

    context
  end

  step "it ranks the second release higher", context do
    assert {false, true} = context.order
    context
  end

  # --- what npm would install ----------------------------------------------------------------

  step "npm would install an older version than the latest published release", context do
    npm_says(
      context,
      ~s({"@openai/codex":{"current":"0.1.0","wanted":"9.8.0","latest":"9.8.0"}}),
      1
    )
  end

  step "the user checks a global npm provider for updates", context do
    read_provider_latest(context)
  end

  step "only the version npm would install is offered if it is newer than the installed one",
       context do
    advisory = advisory(context, "Codex")
    assert advisory["latestVersion"] == "9.8.0"
    assert advisory["status"] == "behind_latest"
    # `npm view` would have said 9.9.9: it never asked.
    refute File.read!(npm_log(context)) =~ "@openai/codex@latest"
    context
  end

  step "npm finds nothing newer than the installed version it would install", context do
    npm_says(context, "{}", 0)
  end

  step "the provider reads as current", context do
    advisory = advisory(context, "Codex")
    assert advisory["status"] == "current"
    assert advisory["latestVersion"] == "0.1.0"
    assert advisory["currentVersion"] == "0.1.0"
    refute File.read!(npm_log(context)) =~ "@openai/codex@latest"
    context
  end

  step "npm cannot check an installed provider's eligible releases", context do
    context
    |> npm_says(~s({"error":{"code":"ENOTFOUND","summary":"registry unreachable"}}), 1)
    |> read_provider_latest()
  end

  step "the user sees no advertised update based on the registry tag alone", context do
    advisory = advisory(context, "Codex")
    assert advisory["status"] == "unknown"
    assert advisory["latestVersion"] == nil
    assert advisory["currentVersion"] == "0.1.0"
    context
  end

  # --- what a failed update says -------------------------------------------------------------

  step ~r/^updating Codex fails and its updater wrote (?<output>.+)$/,
       %{args: [output]} = context do
    {stdout, stderr} =
      case output do
        ~s("EACCES: permission denied" as its last error line) ->
          {"installing @openai/codex\n", "EACCES: permission denied\n"}

        ~s(no error lines and "npm ERR! code E404" as its last output line) ->
          {"looking up @openai/codex\nnpm ERR! code E404\n", ""}

        "an error line 500 characters long" ->
          {"", "Error: " <> String.duplicate("x", 493) <> "\n"}
      end

    context = install(context, "Codex", "a global npm install")
    prefix = Path.join(context.mc.home, "npm")
    File.write!(Path.join(prefix, "stdout"), stdout)
    File.write!(Path.join(prefix, "stderr"), stderr)

    npm = Path.join(prefix, "bin/npm")

    File.write!(
      npm,
      "#!/bin/sh\nprefix=$(dirname \"$(dirname \"$0\")\")\ncat \"$prefix/stdout\"\ncat \"$prefix/stderr\" >&2\nexit 1\n"
    )

    Map.put(context, :said, String.trim(stderr <> stdout))
  end

  step ~r/^the update fails with a message ending in (?<ending>.+)$/,
       %{args: [ending]} = context do
    ending =
      case ending do
        "its first 200 characters" ->
          context.said |> String.split("\n") |> hd() |> String.slice(0, 200)

        quoted ->
          String.trim(quoted, ~s("))
      end

    assert {:error, message, _} = context.reply
    assert message == "Update command exited with code 1: " <> ending
    context
  end

  step "updating Claude fails with the error {string}", %{args: [error]} = context do
    context = install(context, "Claude", "its own updater")
    File.write!(Path.join(claude_dir(context), "stderr"), "Error: " <> error <> "\n")
    context
  end

  step "the updater ends its output with a hint to run its diagnostics", context do
    File.write!(
      Path.join(claude_dir(context), "stderr"),
      ~s(Try running "claude doctor" for diagnostics\n),
      [:append]
    )

    context
  end

  step "the update fails with a message naming {string}", %{args: [error]} = context do
    assert {:error, message, _} = context.reply
    assert message =~ error
    refute message =~ "claude doctor"
    context
  end

  # A minute is a tenth of a second here, so the 30 minutes an update is given pass in 3.
  step ~r/^updating Claude stays silent for (?<minutes>\d+) minutes while it downloads$/,
       %{args: [minutes]} = context do
    World.put_app_env(:provider_update_minute, 100)
    context = install(context, "Claude", "its own updater")
    delay = :erlang.float_to_binary(String.to_integer(minutes) / 10, decimals: 1)
    File.write!(Path.join(claude_dir(context), "delay"), delay)
    context
  end

  step "the update finishes", context do
    assert {:ok, %{"providers" => providers}} = context.reply
    claude = Enum.find(providers, &(&1["instanceId"] == "claudeAgent"))
    assert %{"status" => "succeeded"} = claude["updateState"]
    context
  end

  # --- mise --------------------------------------------------------------------------------

  step "a provider is installed through mise under its backend name rather than a short alias",
       context do
    context = setup_providers(context)
    installs = Path.join(context.mc.home, "mise/installs/npm-openai-codex/0.1.0")

    codex =
      cli(context, "mise/installs/npm-openai-codex/0.1.0/bin/codex", "bin/codex", "codex-cli %s")

    World.put_app_env(:codex_command, [codex])

    bin = Path.join(context.mc.home, "mise-bin")
    File.mkdir_p!(bin)

    File.write!(
      Path.join(bin, "mise.json"),
      JSON.encode!(%{
        "node" => [%{"install_path" => Path.join(context.mc.home, "mise/installs/node/22.0.0")}],
        "npm:@openai/codex" => [
          %{"install_path" => installs, "active" => true, "requested_version" => "latest"}
        ]
      })
    )

    File.write!(Path.join(bin, "mise"), """
    #!/bin/sh
    dir=$(dirname "$0")
    echo "$@" >> "$dir/mise.log"
    case "$1" in
      ls) cat "$dir/mise.json" ;;
      latest) echo 9.9.9 ;;
      upgrade) echo 9.9.9 > #{sh(Path.join(installs, "bin/version"))} ;;
    esac
    """)

    # Version checks on, as by default, so the update reads mise's name for the tool
    # afresh; the latest release comes from an npm beside it, never the registry.
    File.write!(Path.join(bin, "npm"), """
    #!/bin/sh
    case "$1" in
      view) echo '"9.9.9"' ;;
    esac
    """)

    File.chmod!(Path.join(bin, "mise"), 0o755)
    File.chmod!(Path.join(bin, "npm"), 0o755)
    :persistent_term.erase({HalC2.ProviderUpdates, "codex"})
    World.put_app_env(:provider_update_checks, true)
    World.put_env("PATH", bin <> ":" <> System.get_env("PATH"))
    Map.put(context, :mise_log, Path.join(bin, "mise.log"))
  end

  # The provider the scenario set up, which it names in `:update_provider`.
  step "the user updates that provider", context do
    provider = context[:update_provider] || "codex"
    {reply, context} = World.call(context, "server.updateProvider", %{"provider" => provider})
    assert {:ok, _} = reply
    Map.put(context, :reply, reply)
  end

  step "the MC matches the configured mise tool and runs the upgrade with that backend name",
       context do
    # The update lists mise's tools to find the one that holds the executable.
    lines = context.mise_log |> File.read!() |> String.split("\n", trim: true)
    assert "ls --json --installed" in lines

    assert Enum.filter(lines, &String.starts_with?(&1, "upgrade")) == [
             "upgrade npm:@openai/codex"
           ]

    context
  end

  step "the update command shown for that provider is the one the MC ran", context do
    assert {:ok, %{"providers" => providers}} = context.reply
    shown = advisory(%{providers: providers}, "Codex")["updateCommand"]
    assert shown == "mise upgrade npm:@openai/codex"
    context
  end

  # An npm on the PATH that logs what it is asked, answers `npm outdated` with `json` and
  # exits `status`, and answers `npm view` with the registry's 9.9.9 (which ignores a
  # minimum release age).
  defp npm_says(context, json, status) do
    context = install(context, "Codex", "a global npm install")
    :persistent_term.erase({HalC2.ProviderUpdates, "codex"})
    World.put_app_env(:provider_update_checks, true)
    :ok = HalC2.Settings.watch(self())

    bin = Path.join(context.mc.home, "path-bin")
    File.mkdir_p!(bin)
    File.write!(Path.join(bin, "outdated.json"), json)

    File.write!(
      Path.join(bin, "ls.json"),
      ~s({"dependencies":{"@openai/codex":{"version":"0.1.0"}}})
    )

    File.write!(Path.join(bin, "npm"), """
    #!/bin/sh
    dir=$(dirname "$0")
    echo "$@" >> "$dir/npm.log"
    case "$1" in
      outdated) cat "$dir/outdated.json"; exit #{sh(to_string(status))} ;;
      ls) cat "$dir/ls.json" ;;
      view) echo '"9.9.9"' ;;
    esac
    """)

    File.chmod!(Path.join(bin, "npm"), 0o755)
    World.put_env("PATH", bin <> ":" <> System.get_env("PATH"))
    Map.put(context, :npm_log, Path.join(bin, "npm.log"))
  end

  defp npm_log(context), do: context.npm_log

  # A check starts the read of the latest release; the providers are asked again once it ends.
  defp read_provider_latest(context) do
    context = check(context)
    await_read()
    check(context)
  end

  defp await_read do
    assert_receive {:hal_c2_providers_changed, _}, 15_000
    :ok
  end

  defp claude_dir(context), do: Path.join(context.mc.home, "claude/versions")

  @doc """
  Makes Claude's own updater print `script` (shell, run by the updater itself) as it
  updates, the way an installer writes its progress to the terminal.
  """
  def updater_prints(context, script) do
    File.write!(Path.join(claude_dir(context), "progress"), script)
    context
  end

  # --- desktop app helpers -------------------------------------------------------------------

  defp mc, do: Atom.to_string(node())

  # Starts the MC as the desktop app does, and the app's socket listening for control
  # messages; `plays` is what it answers a request with. It says `connect_report` first.
  @doc false
  def desktop_plays(context, plays, connect_report \\ nil)

  def desktop_plays(%{desktop: %{}} = context, plays, nil), do: %{context | plays: plays}

  def desktop_plays(context, plays, connect_report) do
    World.put_env("HAL_C2_DESKTOP_HOST", "1")
    Application.put_env(:hal_c2, :desktop_token, "desktop-update-token")
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :desktop_token) end)
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    Mc.ensure(HalC2.DesktopUpdate)

    assert {200, %{"access_token" => access}} =
             Mc.exchange(context.mc, "desktop-update-token", %{"client_label" => "HAL-C2 desktop"})

    desktop =
      Mc.sub(Mc.connect_as(context.mc, access), 1, %{"type" => "desktopUpdateControl"})

    context = Map.merge(context, %{desktop: desktop, plays: plays})
    # Its connect report: once answered, its subscription before it is in place.
    context = send_report(context, connect_report || report("idle"))
    # Answered as it is taken; once this reads it back, it is handled.
    assert %{"state" => _} = HalC2.DesktopUpdate.latest()
    context
  end

  defp play(context, :hang_up, _request) do
    Mint.HTTP.close(context.desktop.conn)
    context
  end

  defp play(context, {:as_is, report}, _request), do: send_report(context, report)

  defp play(context, {:run, report}, request),
    do: send_report(context, Map.put(report, "requestId", request))

  # A file where the directory goes: nothing can be written below it.
  defp block_upgrades_dir do
    dir = Path.join(HalC2.Paths.data_dir(), "upgrades")
    File.rm_rf!(dir)
    File.write!(dir, "")
  end

  defp send_report(context, report) do
    {reply, desktop} =
      Mc.call(context.desktop, context.mc.environment, "server.reportDesktopUpdateStatus", report)

    assert reply == {:ok, %{}}
    %{context | desktop: desktop}
  end

  # The next control message of `type` the desktop app is sent: its requestId.
  @doc false
  def control(context, type) do
    {frame, desktop} =
      Mc.await(
        context.desktop,
        &(&1["t"] == "desktopUpdateControl" and &1["event"]["type"] == type),
        10_000
      )

    assert %{"version" => 1, "requestId" => request} = frame["event"]
    {request, %{context | desktop: desktop}}
  end

  defp report(status, fields \\ %{}, extra \\ %{}) do
    state =
      Map.merge(%{"enabled" => true, "status" => status, "currentVersion" => "1.2.3"}, fields)

    Map.merge(%{"version" => 1, "type" => "desktopUpdateStatus", "state" => state}, extra)
  end

  defp stages(context),
    do:
      for(
        %{"t" => "serverUpdate", "event" => %{"type" => "progress", "stage" => stage}} <-
          context.update_frames,
        do: stage
      )

  # Why the update the client asked for failed.
  defp failure(%{reply: reply}) do
    assert {:error, %{"_tag" => "ServerSelfUpdateError", "reason" => reason}} = reply
    reason
  end

  defp failure(context) do
    assert %{"t" => "error", "detail" => %{"_tag" => "ServerSelfUpdateError", "reason" => reason}} =
             List.last(context.update_frames)

    reason
  end

  # --- helpers -------------------------------------------------------------------------------

  @doc false
  def start_update(client, version) do
    id = System.unique_integer([:positive])

    client =
      Mc.sub(client, id, %{
        "type" => "serverUpdate",
        "mc" => Atom.to_string(node()),
        "input" => %{"targetVersion" => version}
      })

    {client, id}
  end

  # The update's frames, through its `end` or error.
  @doc false
  def collect(client, id, frames) do
    {frame, client} = Mc.await(client, &(&1["id"] == id), 10_000)
    frames = frames ++ [frame]
    if frame["t"] in ["end", "error"], do: {frames, client}, else: collect(client, id, frames)
  end

  # --- checking every machine for provider updates ----------------------------------------

  step "{string} and {string} last looked up Claude's newest version before its new release",
       %{args: [local, other]} = context do
    World.reset_provider_caches()
    context = Machines.cluster(context, local, [other])

    context =
      Map.put(
        context,
        :npm_dirs,
        for(label <- [local, other], do: {label, old_npm(context, label)})
      )

    for label <- [local, other], reduce: context do
      context ->
        {advisory, context} = shown_advisory(context, label, "0.1.0")
        assert advisory["status"] == "current"
        # A client sends the check only to an MC that says it knows it.
        descriptor = Machines.on(context, label, HalC2.Environment, :descriptor, [])
        assert descriptor["capabilities"]["providerVersionCheck"] == true
        context
    end
  end

  # The second machine's npm is slow: it answers once the first machine has.
  step "the user checks for updates", context do
    [{quick, _}, {slow, slow_npm}] = context.npm_dirs
    gate = Path.join(slow_npm, "gate")
    {_, 0} = System.cmd("mkfifo", [gate])
    [quick_id, slow_id] = ids = for _ <- 1..2, do: System.unique_integer([:positive])

    client =
      for {label, id} <- Enum.zip([quick, slow], ids), reduce: World.client(context) do
        client ->
          Mc.rpc(client, environment(context, label), id, "server.refreshProviders", %{
            "latestVersionsOnly" => true
          })
      end

    held = HeldCommand.await_held(gate)
    {quick_reply, client} = Mc.await(client, &(&1["id"] == quick_id))

    # The slow machine answers what is asked of it after the check, and not the check.
    ping = System.unique_integer([:positive])
    client = Mc.rpc(client, environment(context, slow), ping, "server.probe", %{})
    {_, before, client} = WsClient.recv_until(client, &(&1["id"] == ping))
    refute Enum.any?(before, &(&1["id"] == slow_id)), "#{slow} answered before its lookup did"

    HeldCommand.let_go(held)
    {slow_reply, client} = Mc.await(client, &(&1["id"] == slow_id))

    context
    |> World.put_client(client)
    |> Map.put(:check_replies, [{quick, quick_reply}, {slow, slow_reply}])
  end

  step "{string} and {string} look up provider versions again", %{args: labels} = context do
    for label <- labels do
      {_, npm} = List.keyfind(context.npm_dirs, label, 0)
      asked = npm |> Path.join("npm.log") |> File.read!() |> String.split("\n", trim: true)
      assert [_once] = Enum.filter(asked, &(&1 =~ ~r/^outdated .*claude-code$/))
    end

    context
  end

  step "the Claude update is offered for both", context do
    for {label, _} <- context.npm_dirs, reduce: context do
      context ->
        {advisory, context} = shown_advisory(context, label, @latest)
        assert %{"status" => "behind_latest", "canUpdate" => true} = advisory
        context
    end
  end

  # Each machine's answer comes with its lookup done (the slow one's was waited for above),
  # so a client is busy until it has them all.
  step "the check stays busy until both have answered", context do
    for {_, reply} <- context.check_replies do
      assert %{"t" => "rpc.result", "result" => %{"providers" => providers}} = reply
      assert advisory(%{providers: providers}, "Claude")["latestVersion"] == @latest
    end

    context
  end

  # Claude 0.1.0 as `label`'s npm installed it, with 0.1.0 read as the newest and 9.9.9 out
  # since. The npm logs what it is asked, and waits at `gate` when there is one.
  defp old_npm(context, label) do
    package = "@anthropic-ai/claude-code"
    home = Machines.home(context, label)

    claude =
      cli(
        home,
        "npm/lib/node_modules/#{package}/bin/claude",
        "npm/bin/claude",
        "%s (Claude Code)"
      )

    dir = Path.dirname(claude)
    npm = Path.join(dir, "npm")
    outdated = ~s({"#{package}":{"latest":"9.9.9"}})

    File.write!(npm, """
    #!/bin/sh
    dir=#{sh(dir)}
    echo "$@" >> "$dir/npm.log"
    case "$*" in
      outdated*claude-code)
        [ -p "$dir/gate" ] && read _ < "$dir/gate"
        echo #{sh(outdated)}; exit 1 ;;
      *) echo '"0.0.1"' ;;
    esac
    """)

    File.chmod!(npm, 0o755)

    known =
      {{HalC2.ProviderUpdates, "claudeAgent"}, {"0.1.0", System.monotonic_time(:millisecond)}}

    path = dir <> ":" <> System.get_env("PATH")

    {put_env, put_app_env} =
      if Machines.machine(context, label) == :local,
        do: {{World, :put_env, []}, {World, :put_app_env, []}},
        else: {{System, :put_env, []}, {Application, :put_env, [:hal_c2]}}

    run = fn {module, function, first}, args ->
      Machines.on(context, label, module, function, first ++ args)
    end

    run.(put_env, ["PATH", path])
    run.(put_app_env, [:claude_command, [claude]])
    run.({HalC2.PersistentTerm, :put, []}, Tuple.to_list(known))
    run.(put_app_env, [:provider_update_checks, true])
    dir
  end

  defp environment(context, label) do
    case Machines.machine(context, label) do
      :local -> context.mc.environment
      %{environment: environment} -> environment
    end
  end

  # Claude's advisory in the config a client of `label` is shown, once it names `latest`:
  # the CLI's own version is read as the config is first asked for.
  defp shown_advisory(context, label, latest) do
    id = System.unique_integer([:positive])
    mc = context |> Machines.mc_of(label) |> Atom.to_string()
    client = Mc.sub(World.client(context), id, %{"type" => "config", "mc" => mc})

    shown = fn frame ->
      providers = frame["providers"] || frame["config"]["providers"]
      if frame["id"] == id and providers, do: advisory(%{providers: providers}, "Claude")
    end

    {frame, client} =
      Mc.await(
        client,
        &match?(%{"latestVersion" => ^latest, "currentVersion" => "0.1.0"}, shown.(&1))
      )

    {shown.(frame), World.put_client(context, Mc.unsub(client, id))}
  end

  # A fresh provider state: no cached versions, the latest release already read.
  defp setup_providers(context) do
    Mc.ensure(HalC2.Settings)

    # A native Claude install is compared with its release channel, not npm, so
    # the channel's newest is read already too.
    channels =
      for channel <- ["latest", "stable"], do: {HalC2.ProviderUpdates, :claude_channel, channel}

    keys =
      [{HalC2.Codex.Provider, :version}, {HalC2.Claude.Provider, :version}] ++
        channels ++
        for driver <- Map.values(@drivers), do: {HalC2.ProviderUpdates, driver}

    Enum.each(keys, &:persistent_term.erase/1)
    ExUnit.Callbacks.on_exit(fn -> Enum.each(keys, &:persistent_term.erase/1) end)

    for key <-
          channels ++ for(driver <- Map.values(@drivers), do: {HalC2.ProviderUpdates, driver}),
        do: HalC2.PersistentTerm.put(key, {@latest, System.monotonic_time(:millisecond)})

    context
  end

  @doc "Installs a fake Codex or Claude CLI at 0.1.0 the way `installer` would; 9.9.9 is released."
  def install(context, provider, installer) do
    context = setup_providers(context)

    {key, path} =
      case {provider, installer} do
        {"Codex", "Homebrew"} ->
          # The `brew` of that Homebrew, whose latest is read already too.
          brew = Path.join(context.mc.home, "bin/brew")
          File.mkdir_p!(Path.dirname(brew))
          File.write!(brew, "#!/bin/sh\nexit 1\n")
          File.chmod!(brew, 0o755)
          World.put_os_env("PATH", Path.dirname(brew) <> ":" <> System.get_env("PATH"))
          key = {HalC2.ProviderUpdates, {:homebrew, brew, "--formula", "codex"}}
          HalC2.PersistentTerm.put(key, {@latest, System.monotonic_time(:millisecond)})
          ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase(key) end)

          {:codex_command,
           cli(context, "Cellar/codex/0.1.0/bin/codex", "bin/codex", "codex-cli %s")}

        {"Codex", "a global npm install"} ->
          npm = Path.join([context.mc.home, "npm", "bin", "npm"])
          File.mkdir_p!(Path.dirname(npm))
          File.write!(npm, @npm)
          File.chmod!(npm, 0o755)

          link =
            cli(
              context,
              "npm/lib/node_modules/@openai/codex/bin/codex.js",
              "npm/bin/codex",
              "codex-cli %s"
            )

          {:codex_command, link}

        {"Claude", "its own updater"} ->
          {:claude_command,
           cli(context, "claude/versions/claude", "local/bin/claude", "%s (Claude Code)")}
      end

    World.put_app_env(key, [path])
    context
  end

  # A CLI at `real` under the MC's home (or a machine's), found through a link at `link`.
  defp cli(%{mc: mc}, real, link, format), do: cli(mc.home, real, link, format)

  defp cli(home, real, link, format) do
    real = Path.join(home, real)
    link = Path.join(home, link)
    File.mkdir_p!(Path.dirname(real))
    File.mkdir_p!(Path.dirname(link))
    File.write!(real, @cli)
    File.chmod!(real, 0o755)
    File.write!(Path.join(Path.dirname(real), "version"), "0.1.0\n")
    File.write!(Path.join(Path.dirname(real), "format"), format)
    File.ln_s!(real, link)
    link
  end

  defp update_command(context, "Codex") do
    prefix = Path.join(context.mc.home, "npm")

    if File.dir?(prefix),
      do: "#{prefix}/bin/npm install -g --prefix #{prefix} @openai/codex@latest",
      else: "brew upgrade codex"
  end

  defp update_command(context, "Claude"),
    do: "#{Path.join([context.mc.home, "local", "bin", "claude"])} update"

  @doc "Asks the MC for the scenario's provider status again; the providers land in `context.providers`."
  def check(context) do
    {result, context} =
      World.call!(context, "server.refreshProviders", %{
        "instanceId" => context[:provider] || "codex"
      })

    Map.put(context, :providers, result["providers"])
  end

  @doc "The `versionAdvisory` of `provider` (\"Codex\" or \"Claude\") in `context.providers`."
  def advisory(context, provider) do
    driver = @drivers[provider]
    entry = Enum.find(context.providers, &(&1["driver"] == driver))
    assert entry, "#{provider} is not among the MC's providers"
    entry["versionAdvisory"]
  end
end
