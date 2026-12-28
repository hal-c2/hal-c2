defmodule HalC2.Steps.Providers.ProviderSetup do
  @moduledoc """
  Steps for `features/providers/provider-setup.feature`: status checks that never
  set anything up, updates run by the installer that owns a provider, and ACP
  sign-in (`provider.auth.*`), which belongs to the client that started it.

  The ACP agent that signs in is Grok run as the fake agent of
  `HalC2.Test.AcpFixtures`; it asks the user to open a sign-in page
  (`https://acme.test/login`) and is signed in once the user accepts.
  """
  use Cucumber.StepDefinition
  import HalC2.Test.Shell, only: [sh: 1]

  import ExUnit.Assertions

  alias HalC2.Steps.Providers.Antigravity
  alias HalC2.Test.AcpFixtures, as: Acp
  alias HalC2.Test.FakeAcp
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @login [%{"id" => "acme-login", "name" => "Log in with Acme"}]
  @fake_codex Path.expand("../../support/fake_codex.py", __DIR__)

  # The ledger's words for a compatibility status, and the title clients show for it.
  @compatibility %{
    "of limited support" => {"graceful", "Limited support"},
    "unsupported" => {"unsupported", "Unsupported version"},
    "known to be broken" => {"broken", "Known broken version"}
  }

  step ~r/^the MC was started from (?<place>where the release installer puts it|a release that was put anywhere else|a source checkout)$/,
       %{args: [place]} = context do
    case place do
      "where the release installer puts it" ->
        release_at(Path.join(HalC2.Paths.data_dir(), "release"))

      "a release that was put anywhere else" ->
        release_at(Path.join(HalC2.Paths.data_dir(), "elsewhere/release"))

      # As these scenarios run.
      "a source checkout" ->
        :ok
    end

    context
  end

  step "the MC says its installation is {string}", %{args: [kind]} = context do
    assert context.server_config["environment"]["installation"] == kind
    context
  end

  defp release_at(root) do
    File.mkdir_p!(root)
    World.put_app_env(:release_root, root)
  end

  # Grok, enabled and signed out, offering a browser sign-in.
  defp signed_out_grok(ctx, control \\ %{}) do
    ctx = Acp.ready(ctx)
    Acp.run_as(ctx, "grok", "grok")
    Acp.control(ctx, "grok", Map.merge(%{"auth" => "file", "methods" => @login}, control))
    Acp.put_provider("grok", %{"enabled" => true})
    ctx
  end

  defp start_sign_in(ctx, name \\ "default") do
    {state, ctx} =
      World.call!(
        ctx,
        "provider.auth.start",
        %{"instanceId" => "grok", "methodId" => "acme-login"},
        name
      )

    {state, ctx}
  end

  # Starts a sign-in the agent dies during, accepting its sign-in page first when
  # `accept?`, and keeps the failed state it shows as `:shown`.
  defp signed_in_until_dying(ctx, accept?) do
    {%{"flowId" => flow_id}, ctx} = start_sign_in(ctx)

    ctx =
      if accept? do
        {%{"interaction" => interaction}, ctx} = Acp.await_auth(ctx, "grok", waiting?(flow_id))

        {_, ctx} =
          World.call!(ctx, "provider.auth.respond", %{
            "instanceId" => "grok",
            "flowId" => flow_id,
            "interactionId" => interaction["id"],
            "response" => %{"type" => "browser", "action" => "accept"}
          })

        ctx
      else
        ctx
      end

    {state, ctx} = Acp.await_auth(ctx, "grok", &(&1["phase"] == "failed"))
    Map.put(ctx, :shown, state)
  end

  defp waiting?(flow_id), do: &(&1["phase"] == "waiting" and &1["flowId"] == flow_id)

  # The config snapshot a client gets when it opens its settings.
  defp opened_providers(ctx, name \\ "default") do
    sub = 2000 + System.unique_integer([:positive])

    client =
      Mc.sub(World.client(ctx, name), sub, %{
        "type" => "config",
        "mc" => Atom.to_string(node())
      })

    {frame, client} = Mc.await(client, &(&1["t"] == "config" and &1["id"] == sub), 5_000)
    {frame["config"]["providers"], World.put_client(ctx, name, client)}
  end

  # Codex 0.1.0 installed by Homebrew, behind the latest release 0.2.0, under no
  # compatibility policy unless the scenario set one.
  defp homebrew_codex(ctx) do
    ctx = Acp.ready(ctx)
    homebrew(ctx, "codex", :codex_command, "fake_codex.py", "codex-cli %s", "0.1.0")
    brew_said(ctx, "codex", "0.2.0")

    assert Acp.provider("codex")["versionAdvisory"]["status"] == "behind_latest"
    # The check an MC runs at boot, here against the Homebrew fake just installed.
    HalC2.Codex.Provider.load()
    ctx
  end

  # A Homebrew install of `name` at `version`, run through the `app_key` command. Its
  # executable lives in the Cellar, linked into Homebrew's bin, and reports the
  # version in `homebrew/<name>.version` (printed with `format`); anything else runs
  # the fake. Its `brew` is `fake_brew/1`.
  defp homebrew(ctx, name, app_key, fake, format, version) do
    home = ctx.mc.home
    # Its versions are made up: the bundled manifest's policies would call them
    # broken or unsupported, and an update to one is refused. A scenario sets its own.
    unless Application.get_env(:hal_c2, :provider_compatibility),
      do: World.put_app_env(:provider_compatibility, [])

    brew = Path.join(home, "homebrew")
    fake = Path.expand("../../support/#{fake}", __DIR__)
    version_file = Path.join(brew, "#{name}.version")
    File.mkdir_p!(brew)
    File.write!(version_file, version)

    cellar = Path.join(brew, "Cellar/#{name}/#{version}/bin/#{name}")
    File.mkdir_p!(Path.dirname(cellar))
    line = String.replace(format, "%s", "$(cat #{sh(version_file)})")

    File.write!(cellar, """
    #!/bin/sh
    if [ "$1" = "--version" ]; then echo "#{line}"; exit 0; fi
    exec python3 -u #{sh(fake)} "$@"
    """)

    File.chmod!(cellar, 0o755)
    linked = Path.join(brew, "bin/#{name}")
    File.mkdir_p!(Path.dirname(linked))
    File.ln_s!(cellar, linked)
    Application.put_env(:hal_c2, app_key, [linked])

    fake_brew(ctx)
    ctx
  end

  # The Homebrew at `<home>/homebrew`, whose `brew` comes first on the PATH, and answers
  # its path. It logs each upgrade to `brew.log`, holds while `homebrew/<name>.hold` is a
  # pipe nobody wrote to, and moves the version to `homebrew/<name>.upgrade` when that
  # exists. Asked what it knows of `<name>` (logged to `brew-info.log`), it says the
  # release in `homebrew/<name>.stable`, fails without one, and never answers while
  # `homebrew/<name>.silent` exists. The `npm` beside it says every package is at the
  # version in `homebrew/npm.latest`, failing without one, and logs to `brew.log` when it
  # is asked for anything else.
  defp fake_brew(ctx) do
    home = ctx.mc.home
    brew = Path.join(home, "homebrew")
    program = Path.join(brew, "bin/brew")
    npm = Path.join(home, "fake-bin/npm")

    unless File.exists?(program) do
      log = Path.join(home, "brew.log")
      for path <- [program, npm], do: File.mkdir_p!(Path.dirname(path))

      File.write!(program, """
      #!/bin/sh
      cd #{sh(brew)} || exit 1
      if [ "$1" = info ]; then
        echo "$*" >> #{sh(Path.join(home, "brew-info.log"))}
        if [ -f "$4.silent" ]; then exec sleep 600; fi
        [ -f "$4.stable" ] || exit 1
        case "$3" in
          --cask) printf '{"casks":[{"version":"%s"}]}' "$(cat "$4.stable")" ;;
          --formula) printf '{"formulae":[{"versions":{"stable":"%s"}}]}' "$(cat "$4.stable")" ;;
        esac
        exit 0
      fi
      echo "start $2" >> #{sh(log)}
      if [ -p "$2.hold" ]; then read line < "$2.hold"; fi
      if [ -f "$2.upgrade" ]; then cp "$2.upgrade" "$2.version"; fi
      echo "end $2" >> #{sh(log)}
      """)

      File.write!(npm, """
      #!/bin/sh
      case "$1" in view | outdated)
        echo "$*" >> #{sh(Path.join(home, "npm-lookups.log"))}
        [ -f #{sh(brew)}/npm.latest ] || exit 1
        printf '"%s"' "$(cat #{sh(brew)}/npm.latest)"
        exit 0
      esac
      echo "npm $*" >> #{sh(log)}
      """)

      for path <- [program, npm], do: File.chmod!(path, 0o755)
      path = Enum.map_join([program, npm], ":", &Path.dirname/1)
      World.put_os_env("PATH", path <> ":" <> System.get_env("PATH"))
    end

    program
  end

  # Homebrew's newest release of the formula `name` is `version`, which the MC has read.
  defp brew_said(ctx, name, version) do
    brew_has(ctx, name, version)
    key = {HalC2.ProviderUpdates, {:homebrew, fake_brew(ctx), "--formula", name}}
    :persistent_term.put(key, {version, System.monotonic_time(:millisecond)})
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase(key) end)
  end

  # The same, not read yet.
  defp brew_has(ctx, name, version),
    do: File.write!(Path.join(ctx.mc.home, "homebrew/#{name}.stable"), version)

  defp brew_log(ctx), do: logged_lines(ctx, "brew.log")

  # The lines of the scenario's log `name`.
  defp logged_lines(ctx, name) do
    case File.read(Path.join(ctx.mc.home, name)) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  # Opening the pipe read-write never blocks, whether or not brew is reading it. With
  # nobody reading yet the line is lost, so this is only for cleaning up.
  defp release(hold), do: System.cmd("sh", ["-c", "echo go 1<>#{hold}"])

  # Hands brew its line: opening the pipe to write waits until brew has opened it to
  # read, however long brew takes to get there. Off the caller's process, which goes
  # on reporting; a writer brew never meets is let go by `release/1` at the end.
  defp release_to_reader(hold),
    do: spawn(fn -> System.cmd("sh", ["-c", "echo go > #{hold}"]) end)

  # Reports Codex's and Claude's update states to `test`, releasing Claude's brew
  # once Codex's update waits for it.
  defp watch_updates(test, hold) do
    receive do
      {:hal_c2_providers_changed, _} ->
        for driver <- ["codex", "claudeAgent"],
            state = :persistent_term.get({HalC2.ProviderUpdates, driver, :state}, nil) do
          send(test, {:update_state, driver, state})
          if driver == "codex" and state["status"] == "queued", do: release_to_reader(hold)
        end

        watch_updates(test, hold)

      _ ->
        watch_updates(test, hold)
    end
  end

  defp refusal({:error, error, detail}), do: "#{error} #{inspect(detail)}"
  defp refusal(other), do: flunk("expected a refusal, got #{inspect(other)}")

  # --- status checks -----------------------------------------------------------------

  step "Grok is enabled but not signed in", context do
    signed_out_grok(context)
  end

  step "the MC checks its providers in the background", context do
    HalC2.Acp.load()
    Map.put(context, :providers, HalC2.Environment.providers())
  end

  step "no sign-in or installation is started", context do
    # The check did read Grok, and found it signed out.
    assert [_ | _] = Acp.launches(context, "grok")
    grok = Enum.find(context.providers, &(&1["instanceId"] == "grok"))
    assert grok["auth"]["status"] == "unauthenticated"
    assert grok["setup"]["canAuthenticate"]

    assert Acp.requests(context, "grok", "authenticate") == []
    assert Acp.auth_server("grok") == nil
    refute File.exists?(Path.join(context.mc.home, "tools"))
    context
  end

  # Everything the check at boot reads was read, so the periodic one finds nothing new.
  step "Grok is disabled and a client is watching provider status", context do
    ctx = Acp.ready(context)
    Acp.run_as(ctx, "grok", "grok")
    Acp.put_provider("grok", %{"enabled" => false})
    HalC2.Codex.Provider.load()
    HalC2.Claude.Provider.load()
    HalC2.Environment.providers()
    settled_providers()
    {_, ctx} = opened_providers(ctx)
    :ok = HalC2.Settings.watch(self())

    test = self()
    handler = "periodic-provider-check-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:hal_c2, :model_refresh, :read],
      fn _, _, read, _ -> send(test, {:periodic_check, read}) end,
      nil
    )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler) end)
    # Its ticks come when `periodic_check/0` says it is time.
    World.put_app_env(:model_refresh_ms, 900_000)
    World.put_app_env(:model_refresh_retry_ms, 900_000)
    ExUnit.Callbacks.start_supervised!(HalC2.ModelRefresh)
    ctx
  end

  step "the periodic provider check runs", context do
    Map.put(context, :checked, periodic_check())
  end

  step "Grok is not checked and no status is sent for it", context do
    refute "grok" in context.checked.acp
    assert Acp.launches(context, "grok") == []
    # Nor is one about to be: the news of a burst of changes is sent a moment after them.
    refute :sys.get_state(HalC2.Settings)[:providers_pending]
    refute_received {:hal_c2_providers_changed, _}
    context
  end

  # A check of a provider that is off says it is off: it starts no agent (upstream's
  # `managedProvider` answers its disabled snapshot).
  step "Grok is checked", context do
    grok = Enum.find(context.providers, &(&1["instanceId"] == "grok"))
    assert %{"enabled" => false, "status" => "disabled", "checkedAt" => at} = grok
    assert Acp.launches(context, "grok") == []

    {sent, ctx} = await_provider(context, "grok", &(&1["checkedAt"] >= at))
    assert sent["status"] == "disabled"
    ctx
  end

  step "Grok is checked at once and on the schedule after that", context do
    {_, ctx} = await_provider(context, "grok", &(&1["status"] == "ready" and &1["models"] != []))
    assert [_] = Acp.launches(ctx, "grok")

    assert "grok" in periodic_check().acp
    assert [_, _] = Acp.launches(ctx, "grok")
    ctx
  end

  # Runs the periodic check as if its interval had passed, and answers what it read.
  defp periodic_check do
    :sys.replace_state(
      HalC2.ModelRefresh,
      &%{&1 | full_at: System.monotonic_time(:millisecond)}
    )

    send(HalC2.ModelRefresh, :tick)
    assert_receive {:periodic_check, %{action: :full} = read}, 60_000
    read
  end

  # Waits until client "default" is sent a provider list whose entry `id` matches `fun`.
  defp await_provider(ctx, id, fun) do
    entry = fn frame -> Enum.find(frame["providers"] || [], &(&1["instanceId"] == id)) end

    {frame, client} =
      Mc.await(
        World.client(ctx, "default"),
        &(&1["t"] == "config.providers" and entry.(&1) != nil and fun.(entry.(&1))),
        30_000
      )

    {entry.(frame), World.put_client(ctx, "default", client)}
  end

  # Waits until no news of the providers is about to be sent.
  defp settled_providers do
    :ok = HalC2.Settings.watch(self())

    if :sys.get_state(HalC2.Settings)[:providers_pending] do
      assert_receive {:hal_c2_providers_changed, _}, 15_000
      settled_providers()
    end
  end

  # --- updates -----------------------------------------------------------------------

  # Codex 0.1.0 under a policy that gives every release before 0.2 that status.
  step ~r/^the installed provider version is (?<status>of limited support|unsupported|known to be broken) for this HAL-C2 release$/,
       %{args: [status]} = context do
    {status, _title} = Map.fetch!(@compatibility, status)

    Application.put_env(:hal_c2, :provider_compatibility, [
      %{
        "driver" => "codex",
        "halC2Range" => ">=0",
        "recommendedRange" => ">=0.2",
        "ranges" => [%{"range" => "<0.2", "status" => status}]
      }
    ])

    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :provider_compatibility) end)
    context |> homebrew_codex() |> Map.put(:compatibility, status)
  end

  # The title is the client's label for the status the MC reports.
  step "the provider shows {string}", %{args: [title]} = context do
    if context[:compatibility],
      do: compatibility_shown(context, title),
      else: auth_shown(context, title)
  end

  defp auth_shown(context, message) do
    assert context.shown["message"] == message
    context
  end

  defp compatibility_shown(context, title) do
    status = context.compatibility
    assert {status, title} in Map.values(@compatibility)
    codex = Enum.find(context.providers, &(&1["instanceId"] == "codex"))

    assert %{
             "status" => ^status,
             "message" => message,
             "recommendedRange" => ">=0.2",
             "recommendedVersion" => nil
           } = codex["compatibilityAdvisory"]

    assert message =~ "with this HAL-C2 release" or message =~ "for this HAL-C2 release"
    assert message =~ "Use >=0.2."
    # The provider still runs; the advisory only warns.
    assert codex["status"] == "ready"
    context
  end

  step "Codex was installed with Homebrew and is outdated", context do
    ctx = homebrew_codex(context)
    # Its upgrade brings it to the latest release.
    File.write!(Path.join(context.mc.home, "homebrew/codex.upgrade"), "0.2.0")
    ctx
  end

  step "Codex is updated through Homebrew", context do
    assert {:ok, %{"providers" => providers}} = context.reply
    assert brew_log(context) == ["start codex", "end codex"]
    codex = Enum.find(providers, &(&1["instanceId"] == "codex"))
    assert codex["version"] == "0.2.0"
    assert %{"status" => "succeeded", "message" => "Provider updated."} = codex["updateState"]
    context
  end

  step "the user is told this installation cannot install {string}",
       %{args: [version]} = context do
    assert {:error, message, _} = context.reply
    assert message == "This installation cannot install #{version}."
    assert brew_log(context) == []
    refute Acp.provider("codex")["versionAdvisory"]["canInstallVersion"]
    context
  end

  step "a Claude update is running", context do
    ctx = homebrew_codex(context)
    home = context.mc.home
    File.write!(Path.join(home, "homebrew/codex.upgrade"), "0.2.0")
    homebrew(ctx, "claude-code", :claude_command, "fake_claude.py", "%s (Claude Code)", "1.0.0")

    brew_said(ctx, "claude-code", "1.1.0")
    File.write!(Path.join(home, "homebrew/claude-code.upgrade"), "1.1.0")
    # Shown before it is updated: an update is refused when the installer is not the shown one.
    assert Acp.provider("claudeAgent")["versionAdvisory"]["status"] == "behind_latest"

    # Claude's brew holds until Codex's update is seen waiting for it.
    hold = Path.join(home, "homebrew/claude-code.hold")
    {_, 0} = System.cmd("mkfifo", [hold])
    ExUnit.Callbacks.on_exit(fn -> release(hold) end)
    test = self()

    watcher =
      spawn_link(fn ->
        :ok = HalC2.Settings.watch(self())
        send(test, :watching)
        watch_updates(test, hold)
      end)

    assert_receive :watching
    ExUnit.Callbacks.on_exit(fn -> Process.exit(watcher, :kill) end)
    claude = Task.async(fn -> HalC2.ProviderUpdates.update(%{"provider" => "claudeAgent"}) end)
    assert_receive {:update_state, "claudeAgent", %{"status" => "running"}}, 5_000
    Map.put(ctx, :claude_update, claude)
  end

  step "Codex's update waits for the Claude update to finish", context do
    assert_received {:update_state, "codex",
                     %{
                       "status" => "queued",
                       "message" => "Waiting for another provider update to finish."
                     }}

    assert {:ok, _} = Task.await(context.claude_update)
    assert {:ok, _} = context.reply

    assert brew_log(context) == [
             "start claude-code",
             "end claude-code",
             "start codex",
             "end codex"
           ]

    context
  end

  step "an update finishes but the provider still reports the old version", context do
    # Homebrew runs the upgrade but leaves Codex where it was.
    ctx = homebrew_codex(context)
    {reply, ctx} = World.call(ctx, "server.updateProvider", %{"provider" => "codex"})
    Map.put(ctx, :reply, reply)
  end

  step "the user is told the provider is still outdated", context do
    assert {:ok, %{"providers" => providers}} = context.reply
    assert brew_log(context) == ["start codex", "end codex"]
    codex = Enum.find(providers, &(&1["instanceId"] == "codex"))
    assert codex["versionAdvisory"]["status"] == "behind_latest"

    assert %{
             "status" => "unchanged",
             "message" =>
               "Update command completed, but HAL-C2 still detects an outdated provider version."
           } = codex["updateState"]

    context
  end

  step "Codex was reinstalled somewhere else after the last check", context do
    ctx = homebrew_codex(context)
    # The check offered Homebrew's upgrade.
    assert Acp.provider("codex")["versionAdvisory"]["updateCommand"] == "brew upgrade codex"

    # Then Codex was installed again with npm, which the MC has not reported yet.
    home = context.mc.home
    real = Path.join(home, "npm/lib/node_modules/@openai/codex/bin/codex.js")
    File.mkdir_p!(Path.dirname(real))
    File.cp!(Path.join(home, "homebrew/Cellar/codex/0.1.0/bin/codex"), real)
    linked = Path.join(home, "npm/bin/codex")
    File.mkdir_p!(Path.dirname(linked))
    File.ln_s!(real, linked)
    Application.put_env(:hal_c2, :codex_command, [linked])
    ctx
  end

  step "the update fails asking the user to refresh and try again", context do
    assert {:error, "Provider installation changed. Refresh and try again.", _} = context.reply
    # Neither installer ran.
    assert brew_log(context) == []

    assert %{"status" => "failed"} =
             Acp.provider("codex")["updateState"]

    context
  end

  step "the user opens Claude's update details", context do
    {providers, ctx} = opened_providers(context)
    Map.put(ctx, :claude, Enum.find(providers, &(&1["instanceId"] == "claudeAgent")))
  end

  step "no update command is offered for Claude", context do
    advisory = context.claude["versionAdvisory"]
    # The MC knows Claude is behind; it only has no updater to run.
    assert advisory["status"] == "behind_latest"
    assert advisory["updateCommand"] == nil
    assert advisory["canUpdate"] == false
    context
  end

  # --- a Chocolatey Claude on Windows --------------------------------------------------

  # Windows is the MC's `:os_type` and a path under `chocolatey/`, where Chocolatey puts
  # its shims; Claude 2.1.0 runs from there, and a fake npm on the PATH logs every call
  # and says 9.9.9, so any look at npm shows.
  step "Claude was installed with Chocolatey on Windows", context do
    ctx = Acp.ready(context)
    World.put_app_env(:os_type, {:win32, :nt})
    World.put_app_env(:provider_compatibility, [])
    root = Mc.tmp_dir(ctx.mc, "chocolatey")
    # Under a `claude` folder, as a Chocolatey package can keep it: Claude's own installer
    # does too, so only the Chocolatey path decides it is not updated in place.
    shim = Path.join(root, "chocolatey/lib/claude-code/tools/claude/claude")
    File.mkdir_p!(Path.dirname(shim))

    File.write!(shim, """
    #!/bin/sh
    if [ "$1" = "--version" ]; then echo "2.1.0 (Claude Code)"; exit 0; fi
    exec python3 -u #{sh(Path.expand("../../support/fake_claude.py", __DIR__))} "$@"
    """)

    File.chmod!(shim, 0o755)
    World.put_app_env(:claude_command, [shim])

    bin = Path.join(root, "bin")
    npm_log = Path.join(root, "npm.log")
    File.mkdir_p!(bin)

    File.write!(
      Path.join(bin, "npm"),
      "#!/bin/sh\necho \"$*\" >> #{sh(npm_log)}\necho '\"9.9.9\"'\n"
    )

    File.chmod!(Path.join(bin, "npm"), 0o755)
    World.put_os_env("PATH", bin <> ":" <> System.get_env("PATH"))
    World.reset_provider_caches()
    Map.merge(ctx, %{choco_bin: bin, npm_log: npm_log})
  end

  @choco_answers %{
    "a newer Claude than the installed one" => "newer",
    "a newer four-part release of the installed version" => "four-part",
    "the installed version, though npm has a newer one" => "installed",
    "no answer to the version lookup" => "none"
  }

  # The `choco` on the PATH answers the search; the read it starts is waited for.
  step ~r/^Chocolatey (?<offers>a newer Claude than the installed one|a newer four-part release of the installed version|the installed version, though npm has a newer one|no answer to the version lookup)$/,
       %{args: [offers]} = context do
    choco = Path.join(context.choco_bin, "choco")

    File.write!(choco, """
    #!/bin/sh
    case #{sh(Map.fetch!(@choco_answers, offers))} in
      newer) echo 'claude-code|2.2.0' ;;
      four-part) echo 'claude-code|2.1.0.1' ;;
      installed) echo 'claude-code|2.1.0' ;;
      *) echo 'Unable to reach the feed' >&2; exit 1 ;;
    esac
    """)

    File.chmod!(choco, 0o755)
    World.put_app_env(:provider_update_checks, true)
    :ok = HalC2.Settings.watch(self())
    Acp.provider("claudeAgent")
    choco_read_ended()
    context
  end

  defp choco_read_ended do
    assert_receive {:hal_c2_providers_changed, _}, 15_000

    if :persistent_term.get({HalC2.ProviderUpdates, :choco, "claude-code", :reading}, false),
      do: choco_read_ended()
  end

  step ~r/^the user can copy "(?<command>[^"]+)"$/, %{args: [command]} = context do
    advisory = context.claude["versionAdvisory"]
    assert advisory["status"] == "behind_latest"
    assert advisory["updateCommand"] == command
    context
  end

  step "Claude shows no update", context do
    assert %{"status" => "current", "latestVersion" => "2.1.0"} =
             context.claude["versionAdvisory"]

    context
  end

  step "Claude's latest version is unknown and npm is not asked", context do
    assert %{"status" => "unknown", "latestVersion" => nil} = context.claude["versionAdvisory"]
    # Other providers may look themselves up; Claude's package is the one that matters.
    log = with {:ok, text} <- File.read(context.npm_log), do: text, else: (_ -> "")
    refute log =~ "claude-code"
    context
  end

  step "the user is not offered to update Claude now", context do
    assert context.claude["versionAdvisory"]["canUpdate"] == false
    context
  end

  # --- a Claude that mise installed -----------------------------------------------------

  # A fake mise holding Claude 2.1.0 at `requested`, whose latest is 2.4.0, while npm says
  # 9.9.9. The one program is `mise` itself and, under another name, its shim and command
  # wrapper. Claude logs a run of its own updater; mise logs every call.
  defp mise_claude(context, requested, reach) do
    ctx = Acp.ready(context)
    World.put_app_env(:provider_compatibility, [])
    root = Mc.tmp_dir(ctx.mc, "mise-claude")
    bin = Path.join(root, "bin")
    install = Path.join(root, "mise/installs/claude/2.1.0")
    claude = Path.join(install, "bin/claude")
    version = Path.join(root, "version")
    mise = Path.join(bin, "mise")
    native_log = Path.join(root, "claude-update.log")
    mise_log = Path.join(root, "mise.log")
    for dir <- [bin, Path.dirname(claude)], do: File.mkdir_p!(dir)
    File.write!(version, "2.1.0")

    File.write!(claude, """
    #!/bin/sh
    if [ "$1" = "--version" ]; then echo "$(cat #{sh(version)}) (Claude Code)"; exit 0; fi
    if [ "$1" = "update" ]; then echo ran >> #{sh(native_log)}; exit 0; fi
    exec python3 -u #{sh(Path.expand("../../support/fake_claude.py", __DIR__))} "$@"
    """)

    File.write!(Path.join(root, "mise.json"), """
    {"claude": [{"install_path": #{JSON.encode!(install)}, "active": true,
                 "requested_version": "#{requested}"}]}
    """)

    File.write!(mise, """
    #!/bin/sh
    if [ "$(basename "$0")" = claude ]; then exec #{sh(claude)} "$@"; fi
    echo "$*" >> #{sh(mise_log)}
    case "$1" in
      which) echo #{sh(claude)} ;;
      ls) cat #{sh(Path.join(root, "mise.json"))} ;;
      latest) echo 2.4.0 ;;
      upgrade) echo 2.4.0 > #{sh(version)} ;;
      x) shift 3; exec #{sh(claude)} "$@" ;;
    esac
    """)

    File.write!(Path.join(bin, "npm"), "#!/bin/sh\necho '\"9.9.9\"'\n")
    for file <- [claude, mise, Path.join(bin, "npm")], do: File.chmod!(file, 0o755)

    World.put_app_env(:claude_command, [reach_mise(root, mise, reach)])
    World.put_os_env("PATH", bin <> ":" <> System.get_env("PATH"))
    World.put_app_env(:provider_update_checks, true)
    World.reset_provider_caches()
    :ok = HalC2.Settings.watch(self())
    Acp.provider("claudeAgent")
    mise_read_ended()
    Map.merge(ctx, %{mise_log: mise_log, native_log: native_log})
  end

  # Listing the providers asks mise in the background; the scenario looks once it has said.
  defp mise_read_ended do
    reading? =
      Enum.any?(:persistent_term.get(), fn
        {{HalC2.ProviderUpdates, :mise_tool, _, :reading}, reading} -> reading
        _ -> false
      end)

    if reading? do
      assert_receive {:hal_c2_providers_changed, _}, 15_000
      mise_read_ended()
    end
  end

  defp link_to(target, link) do
    File.mkdir_p!(Path.dirname(link))
    File.ln_s!(target, link)
    link
  end

  defp reach_mise(root, mise, "a mise shim"),
    do: link_to(mise, Path.join(root, "mise/shims/claude"))

  defp reach_mise(root, mise, "a mise command wrapper"),
    do: link_to(mise, Path.join(root, "mise/command-wrappers/claude"))

  # Where Claude's own installer puts `claude`, here a link to mise's shim.
  defp reach_mise(root, mise, "its native install location"),
    do:
      link_to(
        reach_mise(root, mise, "a mise shim"),
        Path.join(root, "home/.local/bin/claude")
      )

  defp reach_mise(root, _mise, "a \"mise x\" wrapper script") do
    script = Path.join(root, "home/.local/bin/claude")
    File.mkdir_p!(Path.dirname(script))

    File.write!(script, """
    #!/bin/sh
    PATH=#{sh(Path.join(root, "bin"))}:"$PATH" exec mise x claude@latest -- claude "$@"
    """)

    File.chmod!(script, 0o755)
    script
  end

  step "Claude's launcher sits in its native install location but is owned by mise", context do
    mise_claude(context, "latest", "its native install location")
  end

  step "an update for Claude is available", context do
    {providers, ctx} = opened_providers(context)
    claude = Enum.find(providers, &(&1["instanceId"] == "claudeAgent"))
    assert %{"status" => "behind_latest", "latestVersion" => "2.4.0"} = claude["versionAdvisory"]
    Map.put(ctx, :claude, claude)
  end

  step "the update is offered through mise", context do
    assert %{"updateCommand" => "mise upgrade claude", "canUpdate" => true} =
             context.claude["versionAdvisory"]

    context
  end

  step "the native updater is not run", context do
    updated_through_mise(context)
  end

  step ~r/^Claude was installed by mise (?<how>as "latest"|pinned to a version) and is reached through (?<path>.+)$/,
       %{args: [how, path]} = context do
    mise_claude(context, if(how == "pinned to a version", do: "2.1.0", else: "latest"), path)
  end

  step "the update runs \"mise upgrade claude\" to mise's latest version", context do
    assert %{
             "updateCommand" => "mise upgrade claude",
             "canUpdate" => true,
             "latestVersion" => "2.4.0"
           } = context.claude["versionAdvisory"]

    updated_through_mise(context)
  end

  defp updated_through_mise(context) do
    {reply, context} =
      World.call(context, "server.updateProvider", %{"provider" => "claudeAgent"})

    assert {:ok, %{"providers" => providers}} = reply
    claude = Enum.find(providers, &(&1["instanceId"] == "claudeAgent"))
    assert claude["version"] == "2.4.0"
    assert %{"status" => "succeeded"} = claude["updateState"]

    lines = context.mise_log |> File.read!() |> String.split("\n", trim: true)
    assert Enum.filter(lines, &String.starts_with?(&1, "upgrade")) == ["upgrade claude"]
    refute File.exists?(context.native_log)
    context
  end

  # --- where an own installer puts a CLI -----------------------------------------------

  step "Codex was installed by its own installer", context do
    real = "codex-home/packages/standalone/releases/0.1.0/bin/codex"
    context = codex_at(context, real, "bin-link/codex")
    home = Path.join(context.mc.home, "codex-home")

    File.write!(Path.join(context.mc.home, real), """
    #!/bin/sh
    dir=$(dirname "$(readlink -f "$0")")
    if [ "$1" = update ]; then echo "$CODEX_HOME" > #{sh(Path.join(home, "updated"))}; echo 9.9.9 > "$dir/version"; exit 0; fi
    if [ -f "$dir/version" ]; then v=$(cat "$dir/version"); else v=0.1.0; fi
    echo "codex-cli $v"
    """)

    # The release channel has answered; nothing asks it over the network.
    key = {HalC2.ProviderUpdates, :codex_channel, "latest"}
    HalC2.PersistentTerm.put(key, {"9.9.9", System.monotonic_time(:millisecond)})
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase(key) end)
    Map.put(context, :codex_home, home)
  end

  step "this Codex instance uses its own provider home", context do
    World.merge_settings(%{"providers" => %{"codex" => %{"homePath" => context.codex_home}}})
    context
  end

  step "Codex's updater runs against that home and not the default one", context do
    assert File.read!(Path.join(context.codex_home, "updated")) == context.codex_home <> "\n"
    context
  end

  # Codex as its own installer leaves it, in no package manager's folder. Its updater says
  # it worked and leaves the version it found.
  step "a provider whose package manager cannot be proven", context do
    real = "codex-home/packages/standalone/releases/0.1.0/bin/codex"
    context = codex_at(context, real, "bin-link/codex")
    runs = Path.join(context.mc.home, "codex-runs.log")
    real = Path.join(context.mc.home, real)

    File.write!(real, """
    #!/bin/sh
    if [ "$1" = --version ]; then echo "codex-cli 0.1.0"; exit 0; fi
    if [ "$1" = update ]; then echo "$0 $*" >> #{sh(runs)}; echo "Already up to date"; exit 0; fi
    exec python3 -u #{sh(@fake_codex)} "$@"
    """)

    key = {HalC2.ProviderUpdates, :codex_channel, "latest"}
    HalC2.PersistentTerm.put(key, {"9.9.9", System.monotonic_time(:millisecond)})
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase(key) end)
    Map.put(context, :own_updater_runs, runs)
  end

  step "the user updates it", context do
    {reply, context} =
      World.call_keeping(
        context,
        "server.updateProvider",
        %{"provider" => "codex"},
        "default",
        60_000
      )

    Map.put(context, :reply, reply)
  end

  step "the MC runs the provider's own update command", context do
    assert File.read!(context.own_updater_runs) == context.codex_link <> " update\n"
    context
  end

  step "a version check afterwards reports an updater that exited without updating", context do
    message =
      "Update command completed, but HAL-C2 still detects an outdated provider version."

    assert {:ok, %{"providers" => providers}} = context.reply
    codex = Enum.find(providers, &(&1["instanceId"] == "codex"))
    assert %{"status" => "unchanged", "message" => ^message} = codex["updateState"]
    assert %{"version" => "0.1.0", "versionAdvisory" => %{"latestVersion" => "9.9.9"}} = codex
    context
  end

  step ~r/^OpenCode's executable is (?<location>.+)$/, %{args: [location]} = context do
    ctx = Acp.ready(context)
    root = Mc.tmp_dir(ctx.mc, "opencode-install")

    {real, link} =
      case location do
        "in OpenCode's own install folder" ->
          {"home/.opencode/bin/opencode", "home/bin/opencode"}

        "a launcher script no installer claims" ->
          {"tools/opencode-launcher", "bin/opencode"}

        "a distribution package the MC cannot identify" ->
          {"usr/lib/opencode/opencode", "usr/bin/opencode"}
      end

    [real, link] = Enum.map([real, link], &Path.join(root, &1))
    for path <- [real, link], do: File.mkdir_p!(Path.dirname(path))

    # The curl installer leaves a program, a launcher is a script.
    program =
      if location == "in OpenCode's own install folder",
        do: <<0, 1, 2, 3>>,
        else: "#!/bin/sh\necho 1.0.0\n"

    File.write!(real, program)
    File.chmod!(real, 0o755)
    File.ln_s!(real, link)
    Map.put(ctx, :opencode, link)
  end

  step "the user opens OpenCode's update details", context do
    advisory = HalC2.ProviderUpdates.advisory("opencode", context.opencode, "1.0.0")
    Map.put(context, :advisory, advisory)
  end

  step "the update command runs OpenCode's own upgrade", context do
    assert context.advisory["updateCommand"] == "#{context.opencode} upgrade --method curl"
    assert context.advisory["canUpdate"]
    context
  end

  step "no update command is offered for OpenCode", context do
    assert context.advisory["updateCommand"] == nil
    assert context.advisory["canUpdate"] == false
    context
  end

  # --- a status check ------------------------------------------------------------------------

  # A mise shim for Claude: it logs whether it was told to stay offline, which is what
  # keeps mise from downloading a tool, and fails its version check when told to.
  step "the provider's CLI is run through mise", context do
    ctx = Acp.ready(context)
    root = Mc.tmp_dir(ctx.mc, "mise-probe")
    shim = Path.join(root, "mise/shims/claude")
    log = Path.join(root, "runs.log")
    broken = Path.join(root, "broken")
    File.mkdir_p!(Path.dirname(shim))

    File.write!(shim, """
    #!/bin/sh
    echo "${MISE_OFFLINE:-online} $*" >> #{sh(log)}
    if [ "$1" = "--version" ]; then
      if [ -f #{sh(broken)} ]; then echo "mise ERROR 9.9.9 is not installed" >&2; exit 1; fi
      echo "2.1.0 (Claude Code)"; exit 0
    fi
    exec python3 -u #{sh(Path.expand("../../support/fake_claude.py", __DIR__))} "$@"
    """)

    File.chmod!(shim, 0o755)
    World.put_app_env(:claude_command, [shim])
    Map.merge(ctx, %{mise_runs: log, mise_broken: broken})
  end

  step "the MC checks the provider's status", context do
    {providers, ctx} = refreshed_claude(context)
    Map.put(ctx, :claude, providers)
  end

  step "mise downloads nothing", context do
    runs = context.mise_runs |> File.read!() |> String.split("\n", trim: true)
    assert Enum.any?(runs, &(&1 == "1 --version"))
    assert Enum.reject(runs, &String.starts_with?(&1, "1 ")) == []
    assert context.claude["version"] == "2.1.0"
    context
  end

  step "when the CLI's version check fails the provider shows no version", context do
    File.write!(context.mise_broken, "")
    {claude, context} = refreshed_claude(context)
    assert claude["version"] == nil
    context
  end

  # A check of Claude as the user's refresh makes it, and what the list then shows.
  defp refreshed_claude(context) do
    World.reset_provider_caches()

    {_reply, context} =
      World.call(context, "server.refreshProviders", %{"instanceId" => "claudeAgent"})

    {providers, context} = opened_providers(context)
    {Enum.find(providers, &(&1["instanceId"] == "claudeAgent")), context}
  end

  # --- sign-in -----------------------------------------------------------------------

  step "the user tries to sign in to Codex from HAL-C2", context do
    ctx = Acp.ready(context)
    {reply, ctx} = World.call(ctx, "provider.auth.start", %{"instanceId" => "codex"})
    Map.put(ctx, :reply, reply)
  end

  step "the user is told this provider does not sign in here", context do
    assert refusal(context.reply) =~ "This provider does not sign in here."
    context
  end

  step "the user starts signing in to an ACP agent on one client", context do
    ctx = signed_out_grok(context)
    {_, ctx} = Acp.watch_auth(ctx, "grok", "first")
    {_, ctx} = ctx |> paired("second") |> Acp.watch_auth("grok", "second")
    {%{"flowId" => flow_id}, ctx} = start_sign_in(ctx, "first")
    {state, ctx} = Acp.await_auth(ctx, "grok", waiting?(flow_id), "first")
    Map.put(ctx, :sign_in, state)
  end

  # Also used by acp-registry.feature, whose agent is `context.auth_instance`. The
  # other client sees that it runs, but not where to sign in.
  step "the other client shows the same sign-in in progress", context do
    instance = context[:auth_instance] || "grok"
    {state, ctx} = Acp.await_auth(context, instance, &(&1["phase"] == "waiting"), "second")
    assert_redacted(state)
    ctx
  end

  step "both clients see it finish when the client that started it completes it", context do
    %{"flowId" => flow_id, "interaction" => interaction} = context.sign_in
    ctx = accept(context, flow_id, interaction, "first")

    Enum.reduce(["first", "second"], ctx, fn name, ctx ->
      {state, ctx} = Acp.await_auth(ctx, "grok", &(&1["phase"] == "succeeded"), name)
      assert state["message"] == "Sign-in complete."
      ctx
    end)
  end

  step "the user started a sign-in for an ACP agent on one client", context do
    ctx = signed_out_grok(context)
    {_, ctx} = Acp.watch_auth(ctx, "grok", "first")
    {_, ctx} = ctx |> paired("second") |> Acp.watch_auth("grok", "second")
    {%{"flowId" => flow_id}, ctx} = start_sign_in(ctx, "first")
    {state, ctx} = Acp.await_auth(ctx, "grok", waiting?(flow_id), "first")
    Map.put(ctx, :sign_in, state)
  end

  step "another client looks at that provider", context do
    {state, ctx} = Acp.await_auth(context, "grok", &(&1["phase"] == "waiting"), "second")
    Map.put(ctx, :seen, state)
  end

  step "it shows {string}", %{args: [message]} = context do
    assert context.seen["message"] == message
    context
  end

  step "it shows no sign-in address or interaction", context do
    assert_redacted(context.seen)
    refute JSON.encode!(context.seen) =~ "acme.test"
    context
  end

  # Both refusals must say the same; `context.reply` is the last.
  step "another client answers or cancels that sign-in", context do
    %{"flowId" => flow_id, "interaction" => interaction} = context.sign_in

    {answered, ctx} =
      World.call(
        context,
        "provider.auth.respond",
        %{
          "instanceId" => "grok",
          "flowId" => flow_id,
          "interactionId" => interaction["id"],
          "response" => %{"type" => "browser", "action" => "accept"}
        },
        "second"
      )

    {cancelled, ctx} =
      World.call(
        ctx,
        "provider.auth.cancel",
        %{"instanceId" => "grok", "flowId" => flow_id},
        "second"
      )

    assert refusal(answered) =~ "This sign-in is no longer active in this client."
    Map.put(ctx, :reply, cancelled)
  end

  # The client that started it still has it, waiting for the user, and can finish it.
  step "the sign-in keeps running", context do
    %{"flowId" => flow_id, "interaction" => interaction} = context.sign_in
    {state, ctx} = start_sign_in(context, "first")
    assert %{"flowId" => ^flow_id, "phase" => "waiting"} = state
    ctx = accept(ctx, flow_id, interaction, "first")
    {_, ctx} = Acp.await_auth(ctx, "grok", &(&1["phase"] == "succeeded"), "first")
    ctx
  end

  step "the first sign-in keeps running", context do
    flow_id = context.sign_in["flowId"]
    {state, ctx} = start_sign_in(context, "first")
    assert %{"flowId" => ^flow_id, "phase" => "waiting"} = state
    assert [_] = Acp.requests(ctx, "grok", "authenticate")
    ctx
  end

  step "another client starts a sign-in for the same instance", context do
    {reply, ctx} =
      World.call(
        paired(context, "second"),
        "provider.auth.start",
        %{"instanceId" => "grok", "methodId" => "acme-login"},
        "second"
      )

    Map.put(ctx, :reply, reply)
  end

  # The flow's timer, five minutes after it started, fired.
  step "a sign-in for an ACP agent expired after five minutes", context do
    ctx = signed_out_grok(context)
    {_, ctx} = Acp.watch_auth(ctx, "grok")
    {%{"flowId" => flow_id}, ctx} = start_sign_in(ctx)
    {state, ctx} = Acp.await_auth(ctx, "grok", waiting?(flow_id))
    send(Acp.auth_server("grok"), {:expire, flow_id})
    {_, ctx} = Acp.await_auth(ctx, "grok", &(&1["phase"] == "failed"))
    Map.put(ctx, :sign_in, state)
  end

  step "the user answers the expired sign-in", context do
    %{"flowId" => flow_id, "interaction" => interaction} = context.sign_in

    {reply, ctx} =
      World.call(context, "provider.auth.respond", %{
        "instanceId" => "grok",
        "flowId" => flow_id,
        "interactionId" => interaction["id"],
        "response" => %{"type" => "browser", "action" => "accept"}
      })

    Map.put(ctx, :reply, reply)
  end

  step "the user starts a sign-in with a method the provider did not advertise", context do
    ctx = signed_out_grok(context)
    {_, ctx} = Acp.watch_auth(ctx, "grok")

    {reply, ctx} =
      World.call(ctx, "provider.auth.start", %{"instanceId" => "grok", "methodId" => "made-up"})

    Map.put(ctx, :reply, reply)
  end

  step "the user started a sign-in for an ACP agent", context do
    ctx = signed_out_grok(context)
    {_, ctx} = Acp.watch_auth(ctx, "grok")
    {state, ctx} = start_sign_in(ctx)
    Map.merge(ctx, %{sign_in: state, shown: state})
  end

  step "the provider has been asked to start", context do
    # What `provider.auth.start` answered.
    context
  end

  step "the provider waits for the user to finish", context do
    {state, ctx} = Acp.await_auth(context, "grok", waiting?(context.sign_in["flowId"]))
    Map.put(ctx, :shown, state)
  end

  step "the provider is checking the finished sign-in", context do
    flow_id = context.sign_in["flowId"]
    {%{"interaction" => interaction}, ctx} = Acp.await_auth(context, "grok", waiting?(flow_id))
    ctx = accept(ctx, flow_id, interaction, "default")
    {state, ctx} = Acp.await_auth(ctx, "grok", &(&1["phase"] == "verifying"))
    Map.put(ctx, :shown, state)
  end

  step "the user cancels the sign-in", context do
    {state, ctx} =
      World.call!(context, "provider.auth.cancel", %{
        "instanceId" => "grok",
        "flowId" => context.sign_in["flowId"]
      })

    Map.put(ctx, :shown, state)
  end

  # The sign-in's worker goes down with a reason no step of it gives.
  step "the sign-in fails for no known reason", context do
    {_, ctx} = Acp.await_auth(context, "grok", waiting?(context.sign_in["flowId"]))
    Process.exit(:sys.get_state(Acp.auth_server("grok")).flow.worker, :crashed)
    {state, ctx} = Acp.await_auth(ctx, "grok", &(&1["phase"] == "failed"))
    Map.put(ctx, :shown, state)
  end

  step "five minutes pass with no answer from the user", context do
    flow_id = context.sign_in["flowId"]
    {_, ctx} = Acp.await_auth(context, "grok", waiting?(flow_id))
    send(Acp.auth_server("grok"), {:expire, flow_id})
    {state, ctx} = Acp.await_auth(ctx, "grok", &(&1["phase"] == "failed"))
    Map.put(ctx, :shown, state)
  end

  # --- a sign-in address that is no web page -------------------------------------------

  step "an environment supplies a sign-in address with a script scheme", context do
    ctx = signed_out_grok(context)
    {_, ctx} = Acp.watch_auth(ctx, "grok")
    Map.put(ctx, :script_urls, ["javascript:alert('code')", "JavaScript://acme.test/%0aalert(1)"])
  end

  # A client opens the address a sign-in shows it, so this keeps every state shown.
  step "the user tries to open it", context do
    test = self()

    Enum.reduce(context.script_urls, context, fn url, ctx ->
      Acp.control(ctx, "grok", %{"loginUrl" => url})
      {%{"flowId" => flow_id} = started, ctx} = start_sign_in(ctx)
      send(test, {:shown, started})

      {_, ctx} =
        Acp.await_auth(ctx, "grok", fn state ->
          if state["flowId"] == flow_id, do: send(test, {:shown, state})
          state["flowId"] == flow_id and state["phase"] in ["waiting", "failed"]
        end)

      ctx
    end)
  end

  # The client's half is to open nothing but a web address; the MC's is to show it none.
  step "the client refuses the address without executing it", context do
    shown = shown_states()
    assert Enum.count(shown, &(&1["phase"] == "failed")) == length(context.script_urls)

    for state <- shown do
      assert state["authorizationUrl"] == nil
      assert state["interaction"] == nil
      refute JSON.encode!(state) =~ ~r/javascript|alert/i
    end

    # The agent was told no, and its sign-in did not go through.
    assert length(Acp.requests(context, "grok", "authenticate")) == length(context.script_urls)
    refute File.exists?(Path.join(Acp.dir(context), "grok.auth"))
    context
  end

  defp shown_states do
    receive do
      {:shown, state} -> [state | shown_states()]
    after
      0 -> []
    end
  end

  # --- one login, two instances --------------------------------------------------------

  # Grok twice, signed in, the second with a turn running.
  step "two instances of a provider share one login", context do
    ctx = signed_out_grok(context)
    File.write!(Path.join(Acp.dir(ctx), "grok.auth"), "signed in")
    Acp.run_as(ctx, "grok-work", "grok")
    Acp.put_instance("grok-work", %{"driver" => "grok", "enabled" => true})
    assert %{"status" => "authenticated"} = Acp.check("grok")["auth"]
    assert %{"status" => "authenticated"} = Acp.check("grok-work")["auth"]

    ctx = Acp.launch(ctx, "Running", "grok-work", "wait for me")

    Acp.await_stream(ctx.threads["Running"], fn state ->
      Enum.any?(HalC2.StreamState.list(state, "run"), &(&1["status"] == "running"))
    end)

    {_, ctx} = Acp.watch_auth(ctx, "grok-work")
    {_, ctx} = Acp.watch_auth(ctx, "grok")
    ctx
  end

  # The user signs in again, as with another account.
  step "the login of one of them changes", context do
    {%{"flowId" => flow_id}, ctx} = start_sign_in(context)
    {%{"interaction" => interaction}, ctx} = Acp.await_auth(ctx, "grok", waiting?(flow_id))
    ctx = accept(ctx, flow_id, interaction, "default")
    ctx
  end

  step "the other instance shows {string}", %{args: [message]} = context do
    {state, ctx} = Acp.await_auth(context, "grok-work", &(&1["message"] != nil))
    assert %{"message" => ^message, "phase" => "idle", "flowId" => nil} = state
    ctx
  end

  step "its running sessions stop", context do
    assert [%{"status" => "interrupted"}] = Acp.await_runs(context.threads["Running"], 1)
    context
  end

  step "the sign-in shows {string}", %{args: [message]} = context do
    assert context.shown["message"] == message
    context
  end

  step "an ACP agent's sign-in methods were listed", context do
    ctx = signed_out_grok(context)
    {state, ctx} = Acp.watch_auth(ctx, "grok")
    assert [%{"id" => "acme-login"}] = state["methods"]
    Map.put(ctx, :listed, state["methods"])
  end

  # The agent no longer starts, and the user refreshes its provider.
  step "the MC cannot refresh them", context do
    Acp.control(context, "grok", %{"initializeError" => "agent is broken"})

    # The sign-in's news may come before the reply, so frames ahead of it are kept.
    {{:ok, _}, ctx} =
      World.call_keeping(
        context,
        "server.refreshProviders",
        %{"instanceId" => "grok"},
        "default",
        30_000
      )

    {state, ctx} = Acp.await_auth(ctx, "grok", &(&1["message"] != nil))
    Map.put(ctx, :refreshed, state)
  end

  # The agent dies as it starts, printing a key, and the user refreshes its provider.
  step "the agent dies printing a key as the MC refreshes them", context do
    said = "panic: refused key sk-ant-api03-AbCdEf_GhIjKlMnOpQr-AA\n"
    Acp.control(context, "grok", %{"die" => ["initialize"], "stderr" => said, "exitCode" => 3})

    # The sign-in's news may come before the reply, so frames ahead of it are kept.
    {{:ok, _}, ctx} =
      World.call_keeping(
        context,
        "server.refreshProviders",
        %{"instanceId" => "grok"},
        "default",
        30_000
      )

    {state, ctx} = Acp.await_auth(ctx, "grok", &(&1["message"] != nil))
    Map.put(ctx, :refreshed, state)
  end

  # The agent dies at `method` once the methods are listed, so only the sign-in meets it;
  # dying at `session/new`, it first has the user accept its sign-in page.
  step "the user signs in and the agent dies printing a key when it is sent {string}",
       %{args: [method]} = context do
    said = "panic: refused key sk-ant-api03-AbCdEf_GhIjKlMnOpQr-AA\n"
    Acp.control(context, "grok", %{"die" => [method], "stderr" => said, "exitCode" => 3})
    signed_in_until_dying(context, method == "session/new")
  end

  step "the user signs in and the agent dies after printing a sign-in code", context do
    said = "Enter WXYZ-9876 at https://acme.test/device\npanic: refused key sk-ant-api03-AbCd\n"
    Acp.control(context, "grok", %{"die" => ["authenticate"], "stderr" => said, "exitCode" => 3})
    signed_in_until_dying(context, false)
  end

  step "the sign-in fails saying {string} and the agent printed {string}",
       %{args: [failure, said]} = context do
    assert context.shown["message"] == "#{failure}\n#{said}"
    refute inspect(context.shown) =~ "sk-ant-api03"
    context
  end

  step "the user is told the agent exited with code {int} and printed {string}",
       %{args: [code, said]} = context do
    assert context.refreshed["message"] ==
             "Could not discover this agent's sign-in methods. Grok process exited with code #{code}.\n#{said}"

    refute inspect(context.refreshed) =~ "sk-ant-api03"
    context
  end

  step "the earlier methods stay listed", context do
    assert context.refreshed["methods"] == context.listed
    context
  end

  step "the user is told why they could not be refreshed", context do
    assert context.refreshed["message"] == "Could not discover this agent's sign-in methods."
    context
  end

  # Grok's agent holds its sign-out until the pipe it waits on gets a line; a shell
  # opens the pipe to write, which waits until the agent opened it to read, and says
  # so. The MC's own sign-out runs off this process.
  step "the provider is signing out", context do
    ctx = signed_out_grok(context)
    File.write!(Path.join(Acp.dir(ctx), "grok.auth"), "signed in")
    hold = Path.join(Acp.dir(ctx), "logout.hold")
    {_, 0} = System.cmd("mkfifo", [hold])
    Acp.control(ctx, "grok", %{"logoutHold" => hold})
    test = self()

    spawn(fn ->
      send(test, {:signed_out, HalC2.ProviderAuth.logout(%{"instanceId" => "grok"})})
    end)

    port =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :binary,
        :exit_status,
        args: ["-c", "exec 3>#{hold}; echo holding; read line; echo go >&3"]
      ])

    assert_receive {^port, {:data, "holding\n"}}, 30_000
    Map.put(ctx, :logout_hold, port)
  end

  step "the user starts a sign-in", context do
    {reply, ctx} =
      World.call(context, "provider.auth.start", %{
        "instanceId" => "grok",
        "methodId" => "acme-login"
      })

    # The sign-out then finishes.
    port = ctx.logout_hold
    Port.command(port, "\n")
    assert_receive {^port, {:exit_status, 0}}, 30_000
    assert_receive {:signed_out, {:ok, %{"message" => "Signed out."}}}, 30_000
    Map.put(ctx, :reply, reply)
  end

  # --- sign-out ------------------------------------------------------------------------

  step "the user signs out and it succeeds", context do
    {_, ctx} = Acp.watch_auth(context, "grok")
    {state, ctx} = World.call!(ctx, "provider.auth.logout", %{"instanceId" => "grok"})
    Map.put(ctx, :shown, state)
  end

  # The calling client's frames before the reply are skipped, so another client watches.
  step "the user signs out and it fails", context do
    Acp.control(context, "grok", %{"logoutError" => "token store is locked"})
    {_, ctx} = Acp.watch_auth(context, "grok", "watcher")
    {reply, ctx} = World.call(ctx, "provider.auth.logout", %{"instanceId" => "grok"})
    assert refusal(reply) =~ "Could not sign out. Try again."
    refute refusal(reply) =~ "token store"
    {state, ctx} = Acp.await_auth(ctx, "grok", &(&1["phase"] == "failed"), "watcher")
    Map.put(ctx, :shown, state)
  end

  # The client `name`, reconnected as another paired device: the MC's own token's sockets
  # (`two clients are connected to the MC`) are all one client, which sees its sign-ins
  # whole on each of them.
  def paired(ctx, name) do
    if name in (ctx[:paired] || []),
      do: ctx,
      else:
        ctx
        |> World.put_client(name, Mc.connect_as(ctx.mc, Mc.pair()))
        |> Map.update(:paired, [name], &[name | &1])
  end

  defp assert_redacted(state) do
    assert %{
             "flowId" => nil,
             "authorizationUrl" => nil,
             "interaction" => nil,
             "expiresAt" => nil,
             "message" => "Sign-in is in progress in another client."
           } = state

    refute Map.has_key?(state, "_owner")
  end

  defp accept(ctx, flow_id, interaction, name) do
    {_, ctx} =
      World.call!(
        ctx,
        "provider.auth.respond",
        %{
          "instanceId" => "grok",
          "flowId" => flow_id,
          "interactionId" => interaction["id"],
          "response" => %{"type" => "browser", "action" => "accept"}
        },
        name
      )

    ctx
  end

  step "a sign-in is in progress for an ACP agent", context do
    ctx = signed_out_grok(context)
    {_, ctx} = Acp.watch_auth(ctx, "grok")
    {%{"flowId" => flow_id}, ctx} = start_sign_in(ctx)
    {state, ctx} = Acp.await_auth(ctx, "grok", waiting?(flow_id))
    Map.put(ctx, :sign_in, state)
  end

  step "the user starts another sign-in for the same instance", context do
    {state, ctx} = start_sign_in(context)
    Map.put(ctx, :again, state)
  end

  step "the running sign-in is kept", context do
    assert context.again["flowId"] == context.sign_in["flowId"]
    assert context.again["phase"] == "waiting"
    assert context.again["interaction"] == context.sign_in["interaction"]
    # The agent was asked to sign in once.
    assert [_] = Acp.requests(context, "grok", "authenticate")
    context
  end

  # The agent's terminal method runs `<agent> login`, which asks for a code (`ok`).
  step "a terminal sign-in for an ACP agent is waiting for input", context do
    terminal = [
      %{"id" => "cli", "name" => "CLI login", "type" => "terminal", "args" => ["login"]}
    ]

    ctx = signed_out_grok(context, %{"methods" => terminal})
    # Started on the mobile app, the only client that may answer it.
    {_, ctx} = Acp.watch_auth(ctx, "grok", "mobile")

    {%{"flowId" => flow_id}, ctx} =
      World.call!(
        ctx,
        "provider.auth.start",
        %{"instanceId" => "grok", "methodId" => "cli"},
        "mobile"
      )

    {state, ctx} =
      Acp.await_auth(
        ctx,
        "grok",
        fn state ->
          waiting?(flow_id).(state) and state["interaction"]["type"] == "terminal" and
            state["interaction"]["output"] =~ "Paste code"
        end,
        "mobile"
      )

    Map.put(ctx, :sign_in, state)
  end

  # The mobile app is another client of the MC, answering over `provider.auth.respond`.
  step "the user sends a response from the mobile app", context do
    %{"flowId" => flow_id, "interaction" => interaction} = context.sign_in

    {_, ctx} =
      World.call!(
        context,
        "provider.auth.respond",
        %{
          "instanceId" => "grok",
          "flowId" => flow_id,
          "interactionId" => interaction["id"],
          "response" => %{"type" => "terminal", "data" => "ok\n"}
        },
        "mobile"
      )

    ctx
  end

  step "the response reaches the sign-in terminal on the MC", context do
    flow_id = context.sign_in["flowId"]

    {_, ctx} =
      Acp.await_auth(
        context,
        "grok",
        fn state ->
          state["flowId"] == flow_id and state["interaction"]["type"] == "terminal" and
            state["interaction"]["output"] =~ "Signed in."
        end,
        "mobile"
      )

    {_, ctx} =
      Acp.await_auth(
        ctx,
        "grok",
        &(&1["flowId"] == flow_id and &1["phase"] == "succeeded"),
        "mobile"
      )

    ctx
  end

  step "the user pastes a return address", context do
    {reply, ctx} =
      World.call(context, "provider.auth.complete", %{
        "instanceId" => "grok",
        "flowId" => context.sign_in["flowId"],
        "callbackUrl" => "http://localhost:1455/auth/callback?code=secret-code"
      })

    Map.put(ctx, :reply, reply)
  end

  step "the user is told this provider does not accept a pasted redirect URL", context do
    assert refusal(context.reply) =~ "This provider does not accept a pasted redirect URL."
    # The sign-in it was pasted into still runs.
    assert Acp.auth_server("grok") != nil
    context
  end

  step "a sign-in fails", context do
    # The agent's error carries the code and the address it asked the user to visit.
    ctx =
      signed_out_grok(context, %{
        "authenticateError" => "Visit https://acme.test/device?code=WXYZ-9876 and enter WXYZ-9876"
      })

    {_, ctx} = Acp.watch_auth(ctx, "grok")
    {%{"flowId" => flow_id}, ctx} = start_sign_in(ctx)

    {state, ctx} =
      Acp.await_auth(ctx, "grok", &(&1["flowId"] == flow_id and &1["phase"] == "failed"))

    Map.put(ctx, :failed, state)
  end

  step "the error shown to the user contains no sign-in code or return address", context do
    assert context.failed["message"] == "The ACP agent could not complete sign-in."
    shown = JSON.encode!(context.failed)
    refute shown =~ "WXYZ-9876"
    refute shown =~ "acme.test"
    context
  end

  # --- managed runtimes ---------------------------------------------------------------
  #
  # Antigravity is the provider whose runtime the MC installs itself; its release,
  # download and the older runtime already active come from antigravity_steps.exs.

  step "the user installs a managed provider runtime on one client", context do
    ctx = Antigravity.installer(context)
    ctx = Enum.reduce(["first", "second"], ctx, &watch_install(&2, &1))
    input = %{"instanceId" => "antigravity"}
    {_, ctx} = World.call!(ctx, "provider.install.start", input, "first")
    ctx
  end

  step "both clients show the download progress", context do
    total = context.release.archive_bytes

    Enum.reduce(["first", "second"], context, fn name, ctx ->
      {states, ctx} = install_states(ctx, name, &(&1["phase"] in ~w(succeeded failed)))
      downloading = Enum.filter(states, &(&1["phase"] == "downloading"))
      assert Enum.any?(downloading, &(&1["downloadedBytes"] == total))
      assert Enum.all?(downloading, &(&1["totalBytes"] == total))
      assert %{"phase" => "succeeded"} = List.last(states)
      ctx
    end)
  end

  step "a managed provider runtime is downloading", context do
    Antigravity.downloading(context)
  end

  step "the download stops and the previous runtime is unchanged", context do
    assert {:ok, %{"phase" => "cancelled", "operationId" => op}} = context.reply
    assert op == context.install_state["operationId"]
    ref = Process.monitor(context.fetch_worker)
    assert_receive {:DOWN, ^ref, :process, _, reason} when reason in [:killed, :noproc], 5_000
    Antigravity.previous_unchanged(context)
  end

  step "a managed provider runtime is installed and not in use", context do
    ctx = Antigravity.installer(context)

    assert %{"installedVersion" => "agy_acp_server_1.1.0", "canRemove" => true} =
             HalC2.Acp.Antigravity.Installation.state()

    assert HalC2.Acp.Antigravity.sessions("antigravity") == []
    ctx
  end

  step "the user removes it", context do
    input = %{"instanceId" => "antigravity"}
    {reply, ctx} = World.call(context, "provider.install.remove", input)
    Map.put(ctx, :reply, reply)
  end

  step "the provider shows that it is not installed", context do
    assert {:ok, %{"installedVersion" => nil, "canRemove" => false}} = context.reply
    {providers, ctx} = opened_providers(context)
    assert %{"installed" => false} = Enum.find(providers, &(&1["instanceId"] == "antigravity"))
    ctx
  end

  step "the user installs it again", context do
    ctx = Antigravity.watch_install(context)
    {_, ctx} = World.call!(ctx, "provider.install.start", %{"instanceId" => "antigravity"})
    {states, ctx} = Antigravity.collect_install(ctx, &(&1["phase"] in ~w(succeeded failed)))
    Map.put(ctx, :install_states, states)
  end

  step "the provider is installed", context do
    assert %{"phase" => "succeeded", "installedVersion" => "agy_acp_server_1.1.1"} =
             List.last(context.install_states)

    {providers, ctx} = opened_providers(context)
    assert %{"installed" => true} = Enum.find(providers, &(&1["instanceId"] == "antigravity"))
    ctx
  end

  # Subscribes client `name` to the Antigravity install state.
  defp watch_install(ctx, name) do
    sub = 3000 + System.unique_integer([:positive])

    shape = %{
      "type" => "providerInstall",
      "mc" => Atom.to_string(node()),
      "instanceId" => "antigravity"
    }

    client = Mc.sub(World.client(ctx, name), sub, shape)
    {_, client} = Mc.await(client, &(&1["t"] == "providerInstall" and &1["id"] == sub))

    ctx
    |> World.put_client(name, client)
    |> Map.update(:install_subs, %{name => sub}, &Map.put(&1, name, sub))
  end

  # The install states client `name` receives until one satisfies `done?`.
  defp install_states(ctx, name, done?, acc \\ []) do
    sub = ctx.install_subs[name]
    match = &(&1["t"] == "providerInstall" and &1["id"] == sub)
    {frame, client} = Mc.await(World.client(ctx, name), match, 15_000)
    ctx = World.put_client(ctx, name, client)
    acc = [frame["state"] | acc]

    if done?.(frame["state"]),
      do: {Enum.reverse(acc), ctx},
      else: install_states(ctx, name, done?, acc)
  end

  # --- an update to a release that does not work here ----------------------------------

  step "Codex is behind the latest release", context do
    homebrew_codex(context)
  end

  # Codex 0.1.0 is supported; its latest release, 0.2.0, is not.
  step "that latest release is known to be broken with this HAL-C2 release", context do
    Application.put_env(:hal_c2, :provider_compatibility, [
      %{
        "driver" => "codex",
        "halC2Range" => ">=0",
        "recommendedRange" => "<0.2",
        "ranges" => [
          %{"range" => "<0.2", "status" => "supported"},
          %{"range" => ">=0.2", "status" => "broken"}
        ]
      }
    ])

    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :provider_compatibility) end)
    context
  end

  # A client offers an update unless the provider says its latest release is broken or
  # unsupported here (`getProviderVersionAdvisoryPresentation`).
  step "Codex is not offered an update to that release", context do
    codex = Enum.find(context.providers, &(&1["instanceId"] == "codex"))
    assert %{"status" => "behind_latest", "latestVersion" => "0.2.0"} = codex["versionAdvisory"]

    assert %{"status" => "supported", "latestVersionStatus" => "broken"} =
             codex["compatibilityAdvisory"]

    context
  end

  # --- sign-out ------------------------------------------------------------------------

  # Grok, signed in, with one thread in the middle of a turn and one that finished.
  step "the user is signed in to an ACP agent", context do
    ctx = signed_out_grok(context)
    File.write!(Path.join(Acp.dir(ctx), "grok.auth"), "signed in")
    assert %{"status" => "authenticated", "canLogout" => true} = Acp.check("grok")["auth"]

    ctx = Acp.launch(ctx, "Finished", "grok", "hello")
    [%{"status" => "completed"}] = Acp.await_runs(ctx.threads["Finished"], 1)

    ctx = Acp.launch(ctx, "Running", "grok", "wait for me")

    Acp.await_stream(ctx.threads["Running"], fn state ->
      Enum.any?(HalC2.StreamState.list(state, "run"), &(&1["status"] == "running"))
    end)

    assert [_ | _] = Acp.requests(ctx, "grok", "session/prompt")
    ctx
  end

  # The client asks first; the MC is told once the user confirms.
  step "the user signs out and confirms", context do
    {state, ctx} = World.call!(context, "provider.auth.logout", %{"instanceId" => "grok"})
    assert %{"phase" => "idle", "message" => "Signed out."} = state
    ctx
  end

  step "running threads sharing that sign-in stop", context do
    assert [%{"status" => "interrupted"}] = Acp.await_runs(context.threads["Running"], 1)
    assert [_] = Acp.requests(context, "grok", "logout")
    assert Acp.check("grok")["auth"]["status"] == "unauthenticated"
    # The thread that had finished keeps what the agent said ("thread history is kept"
    # checks every thread's messages).
    assert Acp.assistant_text(context.threads["Finished"]) != ""
    context
  end

  # --- which registry says what is latest -----------------------------------------------

  # Codex 0.1.0 at a global npm prefix, not yet compared with any release. The public
  # registry (a fake) has 9.9.9.
  step "Codex was installed with npm", context do
    ctx = HalC2.Steps.Settings.Updates.install(context, "Codex", "a global npm install")
    :persistent_term.erase({HalC2.ProviderUpdates, "codex"})
    World.put_app_env(:provider_update_checks, true)

    {url, registry} =
      HalC2.Test.FakeHttp.start(%{"/@openai%2Fcodex/latest" => {200, %{"version" => "9.9.9"}}})

    World.put_app_env(:npm_registry_url, url)
    HalC2.Test.LogTap.attach()
    :ok = HalC2.Settings.watch(self())
    Map.put(ctx, :registry, registry)
  end

  # npm on the PATH answers from the registry it is set up with, which has 8.8.8.
  step "npm on the MC's path is configured for a company registry", context do
    npm_on_path(
      context,
      ~s(echo '{"@openai/codex":{"current":"0.1.0","wanted":"8.8.8","latest":"8.8.8"}}'; exit 1)
    )
  end

  step "npm on the MC's path fails to look the version up", context do
    npm_on_path(context, ~s(echo "npm error code E401" >&2; exit 1))
  end

  step "npm is not installed on the machine", context do
    without_npm(context)
  end

  # Only the tools a provider's version check runs, and no npm: the public registry
  # (the fake) is asked.
  defp without_npm(context) do
    bin = Path.join(context.mc.home, "path-without-npm")

    unless File.dir?(bin) do
      File.mkdir_p!(bin)

      for tool <- ~w(sh dirname readlink cat printf git env uname),
          path = System.find_executable(tool),
          do: File.ln_s!(path, Path.join(bin, tool))

      # The interpreter itself: a version manager's shim finds none on this PATH.
      {python, 0} = System.cmd("python3", ["-c", "import sys; print(sys.executable, end='')"])
      File.ln_s!(python, Path.join(bin, "python3"))

      World.put_env("PATH", bin)
    end

    refute System.find_executable("npm")
    context
  end

  step "the MC checks provider versions twice within an hour", context do
    context = context |> without_npm() |> HalC2.Steps.Settings.Updates.check()
    assert latest_read(context) == "9.9.9"
    HalC2.Steps.Settings.Updates.check(context)
  end

  step "the registry is asked for the latest Codex version once", context do
    assert [_] = public_reads(context)
    context
  end

  # A deadline of 200ms stands in for four seconds. The reply, 9.9.9, comes far later,
  # so a status that is unknown (not 9.9.9) is the deadline's doing.
  step "the package registry does not answer within four seconds", context do
    stalled_registry(context, fn _conn ->
      Process.sleep(3_000)
      {200, %{"version" => "9.9.9"}}
    end)
  end

  step "the package registry answers at once but stops sending before the version arrives",
       context do
    stalled_registry(context, fn conn ->
      conn = Plug.Conn.send_chunked(conn, 200)
      {:ok, conn} = Plug.Conn.chunk(conn, ~s({"name":"@openai/codex","versi))
      Process.sleep(3_000)
      # The MC has hung up by now.
      _ = Plug.Conn.chunk(conn, ~s(on":"9.9.9"}))
      conn
    end)
  end

  step ~r/^(after four seconds )?Codex's update status is unknown(, with no message for the user)?$/,
       context do
    # Which source was asked, once, and has not answered.
    if context[:registry] do
      read_ended()
      assert [_] = public_reads(context)
    else
      assert ["info --json=v2 --formula codex"] = logged_lines(context, "brew-info.log")
      refute Enum.any?(logged_lines(context, "npm-lookups.log"), &(&1 =~ "@openai/codex"))
    end

    advisory = Acp.provider("codex")["versionAdvisory"]
    assert %{"status" => "unknown", "latestVersion" => nil, "message" => nil} = advisory
    context
  end

  defp stalled_registry(context, answer) do
    World.put_app_env(:npm_registry_timeout, 200)
    {url, registry} = HalC2.Test.FakeHttp.start(%{"/@openai%2Fcodex/latest" => answer})
    World.put_app_env(:npm_registry_url, url)
    context |> without_npm() |> Map.put(:registry, registry)
  end

  # Every read, found or not, ends with the providers announced (after it stops reading).
  defp read_ended do
    assert_receive {:hal_c2_providers_changed, _}, 15_000
    if :persistent_term.get({HalC2.ProviderUpdates, "codex", :reading}, false), do: read_ended()
  end

  step "the latest version comes from the company registry", context do
    assert latest_read(context) == "8.8.8"
    prefix = Path.join(context.mc.home, "npm")

    assert context.mc.home |> Path.join("npm-view.log") |> File.read!() |> codex_lines() ==
             ["outdated -g --prefix #{prefix} --json @openai/codex"]

    assert public_reads(context) == []
    context
  end

  step "Codex's update status is unknown and the public registry is not asked", context do
    assert_receive {:logged, :warning, "Configured npm version lookup failed" <> _}, 15_000
    advisory = Acp.provider("codex")["versionAdvisory"]
    assert %{"status" => "unknown", "latestVersion" => nil, "message" => nil} = advisory
    assert public_reads(context) == []
    context
  end

  step "the latest version comes from the public npm registry", context do
    assert latest_read(context) == "9.9.9"

    assert [_] = public_reads(context)

    context
  end

  # Other providers found on this machine are looked up too.
  defp codex_lines(log), do: log |> String.split("\n") |> Enum.filter(&(&1 =~ "@openai/codex"))

  defp public_reads(context),
    do:
      Enum.filter(
        HalC2.Test.FakeHttp.requests(context.registry),
        &(&1["path"] == "/@openai%2Fcodex/latest")
      )

  defp npm_on_path(context, answer) do
    bin = Path.join(context.mc.home, "path-bin")
    log = Path.join(context.mc.home, "npm-view.log")
    File.mkdir_p!(bin)
    File.write!(Path.join(bin, "npm"), "#!/bin/sh\necho \"$*\" >> #{sh(log)}\n#{answer}\n")
    File.chmod!(Path.join(bin, "npm"), 0o755)
    World.put_env("PATH", bin <> ":" <> System.get_env("PATH"))
    context
  end

  # The read lands, and the providers are announced with it.
  defp latest_read(context) do
    assert_receive {:hal_c2_providers_changed, _}, 15_000

    case Acp.provider("codex")["versionAdvisory"]["latestVersion"] do
      nil -> latest_read(context)
      version -> version
    end
  end

  # --- how an update runs ---------------------------------------------------------------

  # Codex's update command, the npm at its global prefix (`Codex is behind the latest
  # version`), replaced with `script`.
  defp npm_update(context, script) do
    npm = Path.join([context.mc.home, "npm", "bin", "npm"])
    File.write!(npm, "#!/bin/sh\n" <> script <> "\n")
    File.chmod!(npm, 0o755)
    context
  end

  defp update_ran?(context),
    do: File.exists?(Path.join([context.mc.home, "npm", "npm.log"])) or brew_log(context) != []

  defp codex_update_state, do: Acp.provider("codex")["updateState"]

  # Claude 1.0.0 from Homebrew, reported behind 1.1.0; then, before the MC reads
  # its version again, it is at 1.1.0 already.
  # The user was offered 1.2.0, read within the hour. By the update, Claude is 1.1.0,
  # and Homebrew now says 1.1.0 is the latest (1.2.0 was pulled): only a reread of the
  # latest finds Claude current.
  step "a fresh check finds Claude installed at its latest version", context do
    ctx = claude_cached_at(context, "1.2.0", "1.1.0")
    File.write!(Path.join(ctx.mc.home, "homebrew/claude-code.version"), "1.1.0")
    ctx
  end

  # Claude 1.0.0 from Homebrew; the hour's cache says `cached` is its latest, while
  # brew now says `fresh` is.
  defp claude_cached_at(context, cached, fresh) do
    ctx = Acp.ready(context)
    homebrew(ctx, "claude-code", :claude_command, "fake_claude.py", "%s (Claude Code)", "1.0.0")
    brew_said(ctx, "claude-code", cached)
    assert Acp.provider("claudeAgent")["versionAdvisory"]["status"] == "behind_latest"
    brew_has(ctx, "claude-code", fresh)
    World.put_app_env(:provider_update_checks, true)
    ctx
  end

  # The cache says 1.2.0, which the policy supports; the source now says 1.3.0, which
  # it marks broken. Only a reread of the latest sees that.
  step "a read within the hour found Claude behind a supported latest version", context do
    claude_cached_at(context, "1.2.0", "1.3.0")
  end

  step "the latest version has since been marked broken for this HAL-C2 release", context do
    World.put_app_env(:provider_compatibility, [
      %{
        "driver" => "claudeAgent",
        "halC2Range" => ">=0",
        "recommendedRange" => "<1.3",
        "ranges" => [
          %{"range" => "<1.3", "status" => "supported"},
          %{"range" => ">=1.3", "status" => "broken"}
        ]
      }
    ])

    context
  end

  step "the update fails saying Claude's latest version is incompatible with this HAL-C2 release",
       context do
    message =
      "The latest provider version is incompatible with this HAL-C2 release. Review provider settings."

    assert {:error, ^message, _} = context.reply
    context
  end

  step "the update finishes with {string}", %{args: [message]} = context do
    assert {:ok, %{"providers" => providers}} = context.reply
    claude = Enum.find(providers, &(&1["instanceId"] == "claudeAgent"))
    assert %{"status" => "succeeded", "message" => ^message} = claude["updateState"]
    assert claude["versionAdvisory"]["status"] == "current"
    context
  end

  step "Claude's installer is not run", context do
    assert brew_log(context) == []
    context
  end

  # It runs until it is killed, and says which process it is.
  step "its update command does not finish within 30 minutes", context do
    World.put_app_env(:provider_update_minute, 10)
    pid = Path.join(context.mc.home, "npm/update.pid")
    context |> npm_update(~s(echo $$ > #{sh(pid)}\nexec sleep 600)) |> Map.put(:update_pid, pid)
  end

  step "the update fails as timed out", context do
    assert {:error, "Update timed out after 30 minutes.", _} = context.reply

    assert %{"status" => "failed", "message" => "Update timed out after 30 minutes."} =
             codex_update_state()

    # The command was stopped: `tail --pid` returns once that process is gone.
    pid = context.update_pid |> File.read!() |> String.trim()

    waiter =
      Task.async(fn -> System.cmd("tail", ["-s", "0.05", "--pid=#{pid}", "-f", "/dev/null"]) end)

    assert {_, 0} = Task.await(waiter, 5_000)
    context
  end

  step "its update command exits with code 1 and prints an error", context do
    npm_update(context, ~s(echo "fetching @openai/codex"\necho "npm error code E404" >&2\nexit 1))
  end

  step "the update fails naming exit code 1", context do
    assert {:error, "Update command exited with code 1: npm error code E404", _} = context.reply
    context
  end

  # Upstream joins stderr then stdout, a blank line between.
  step "the update's result carries the command's error output", context do
    assert %{
             "status" => "failed",
             "message" => "Update command exited with code 1: npm error code E404"
           } =
             state = codex_update_state()

    assert state["output"] =~ ~r/\Anpm error code E404\n\n+fetching @openai\/codex\z/
    context
  end

  step "its update command prints far more than ten thousand characters", context do
    npm_update(context, ~s(printf begin\nhead -c 30000 /dev/zero | tr '\\0' x\necho end\nexit 1))
  end

  step "the update's result carries only the first ten thousand characters of that output",
       context do
    assert {:error, _, _} = context.reply
    output = codex_update_state()["output"]
    assert String.length(output) == 10_000
    assert output == "begin" <> String.duplicate("x", 9_995)
    context
  end

  # Codex 0.1.0 at a global npm prefix under a policy that recommends 0.1.5.
  step "the user asked to install the recommended {string} of Codex",
       %{args: [version]} = context do
    context =
      context
      |> HalC2.Steps.Settings.Updates.install("Codex", "a global npm install")
      |> HalC2.Steps.Settings.Updates.check()

    World.put_app_env(:provider_compatibility, [recommending("codex", version)])
    Map.put(context, :target_version, version)
  end

  step "{string} stopped being the recommended version before the update ran",
       %{args: [version]} = context do
    [policy] = Application.get_env(:hal_c2, :provider_compatibility)
    assert policy["recommendedVersion"] == version
    World.put_app_env(:provider_compatibility, [%{policy | "recommendedVersion" => "0.1.6"}])
    context
  end

  step "the update starts", context do
    {reply, context} =
      World.call(context, "server.updateProvider", %{
        "provider" => "codex",
        "targetVersion" => context.target_version
      })

    Map.put(context, :reply, reply)
  end

  step "the update fails telling the user to refresh provider settings", context do
    message =
      "This version is no longer recommended or this installer cannot install a specific version. Refresh provider settings."

    assert {:error, ^message, _} = context.reply
    assert %{"status" => "failed", "message" => ^message} = codex_update_state()
    context
  end

  step "no update command is run", context do
    refute update_ran?(context)
    context
  end

  # Codex's latest release is 9.9.9; the policy now gives it `status`.
  step ~r/^that latest release was marked (?<status>unsupported|broken) for this HAL-C2 release after the last check$/,
       %{args: [status]} = context do
    assert HalC2.Steps.Settings.Updates.advisory(context, "Codex")["latestVersion"] == "9.9.9"

    World.put_app_env(:provider_compatibility, [
      %{
        "driver" => "codex",
        "halC2Range" => ">=0",
        "recommendedRange" => "<9",
        "ranges" => [
          %{"range" => "<9", "status" => "supported"},
          %{"range" => ">=9", "status" => status}
        ]
      }
    ])

    context
  end

  step "the update fails saying the latest version is incompatible with this HAL-C2 release",
       context do
    message =
      "The latest provider version is incompatible with this HAL-C2 release. Review provider settings."

    assert {:error, ^message, _} = context.reply
    assert %{"status" => "failed", "message" => ^message} = codex_update_state()
    context
  end

  # npm installs, but the Codex it leaves cannot say its version.
  step "its update command succeeds but the provider's version cannot be read afterwards",
       context do
    codex = Path.join(context.mc.home, "npm/lib/node_modules/@openai/codex/bin/codex.js")
    npm_update(context, ~s(printf '#!/bin/sh\\nexit 1\\n' > #{sh(codex)}))
  end

  step "the user is told the update finished but the version could not be verified", context do
    assert {:ok, _} = context.reply

    assert %{
             "status" => "unchanged",
             "message" =>
               "Update command completed, but HAL-C2 could not verify the provider version."
           } = codex_update_state()

    context
  end

  # Codex's npm holds until the scenario lets it go; the update is seen running.
  step "a Codex update is running", context do
    context = context |> HalC2.Steps.Settings.Updates.install("Codex", "a global npm install")
    context = HalC2.Steps.Settings.Updates.check(context)
    hold = Path.join(context.mc.home, "npm/update.hold")
    {_, 0} = System.cmd("mkfifo", [hold])
    ExUnit.Callbacks.on_exit(fn -> release(hold) end)
    npm = Path.join(context.mc.home, "npm")

    npm_update(
      context,
      ~s(read line < #{sh(hold)}\necho "$@" >> #{sh(npm)}/npm.log\necho 9.9.9 > #{sh(npm)}/lib/node_modules/@openai/codex/bin/version)
    )

    test = self()

    watcher =
      spawn_link(fn ->
        :ok = HalC2.Settings.watch(self())
        send(test, :watching)
        watch_codex(test)
      end)

    assert_receive :watching
    ExUnit.Callbacks.on_exit(fn -> Process.exit(watcher, :kill) end)
    update = Task.async(fn -> HalC2.ProviderUpdates.update(%{"provider" => "codex"}) end)
    assert_receive {:codex_update, %{"status" => "running"}}, 5_000
    context |> Map.put(:first_update, update) |> Map.put(:hold, hold)
  end

  step "the user updates Codex again", context do
    {reply, context} = World.call(context, "server.updateProvider", %{"provider" => "codex"})
    Map.put(context, :reply, reply)
  end

  step "the second update is refused saying an update is already running for that provider",
       context do
    assert {:error, "An update is already running for this provider.", _} = context.reply
    # The first goes on, and ends as its own.
    assert %{"status" => "running"} = codex_update_state()
    release_to_reader(context.hold)
    assert {:ok, _} = Task.await(context.first_update)
    assert %{"status" => "succeeded"} = codex_update_state()

    assert [_] =
             context.mc.home
             |> Path.join("npm/npm.log")
             |> File.read!()
             |> String.split("\n", trim: true)

    context
  end

  defp watch_codex(test) do
    receive do
      {:hal_c2_providers_changed, _} ->
        if state = :persistent_term.get({HalC2.ProviderUpdates, "codex", :state}, nil),
          do: send(test, {:codex_update, state})

        watch_codex(test)

      _ ->
        watch_codex(test)
    end
  end

  # --- who owns the executable ----------------------------------------------------------

  # A Codex 0.1.0 script at `real` (under the scratch home), found through a link at
  # `link`; every other argument prints the version. Installed as the MC's Codex.
  defp codex_at(context, real, link) do
    context =
      HalC2.Steps.Settings.Updates.install(context, "Codex", "a global npm install")

    real = Path.join(context.mc.home, real)
    link = Path.join(context.mc.home, link)
    for path <- [real, link], do: File.mkdir_p!(Path.dirname(path))

    File.write!(real, """
    #!/bin/sh
    [ "$1" = --version ] || exec python3 -u #{sh(@fake_codex)} "$@"
    dir=$(dirname "$(readlink -f "$0")")
    if [ -f "$dir/version" ]; then v=$(cat "$dir/version"); else v=0.1.0; fi
    echo "codex-cli $v"
    """)

    File.chmod!(real, 0o755)
    File.ln_s!(real, link)
    World.put_app_env(:codex_command, [link])
    Map.put(context, :codex_link, link)
  end

  # An npm that logs what it was asked and installs 9.9.9 of the Codex beside it.
  defp fake_npm(path, log, codex_dir) do
    File.mkdir_p!(Path.dirname(path))

    File.write!(path, """
    #!/bin/sh
    echo "$@" >> #{sh(log)}
    echo 9.9.9 > #{sh(codex_dir)}/version
    """)

    File.chmod!(path, 0o755)
  end

  step "Codex's executable is a shim that resolves into Homebrew's mise", context do
    codex_at(context, "homebrew/Cellar/mise/2025.1.0/bin/mise", "mise/shims/codex")
  end

  step "Codex was installed with npm into a Node that Homebrew installed", context do
    node = "homebrew/Cellar/node/22.1.0"

    context =
      codex_at(
        context,
        "#{node}/lib/node_modules/@openai/codex/bin/codex.js",
        "homebrew/bin/codex"
      )

    prefix = Path.join(context.mc.home, node)

    fake_npm(
      Path.join(prefix, "bin/npm"),
      Path.join(prefix, "npm.log"),
      Path.dirname(File.read_link!(context.codex_link))
    )

    Map.put(context, :prefix, prefix)
  end

  step "Codex's executable path contains spaces", context do
    context =
      codex_at(context, "my node/lib/node_modules/@openai/codex/bin/codex.js", "my bin/codex")

    prefix = Path.join(context.mc.home, "my node")

    fake_npm(
      Path.join(prefix, "bin/npm"),
      Path.join(prefix, "npm.log"),
      Path.dirname(File.read_link!(context.codex_link))
    )

    Map.put(context, :prefix, prefix)
  end

  # Where each package manager keeps a global package, and what updates it.
  @managers %{
    "a Vite+ global install" =>
      {"home/.vite-plus/packages/@openai/codex/lib/node_modules/@openai/codex/bin/codex.js",
       ~r/^vp install -g @openai\/codex@latest$/},
    "a Bun global install" =>
      {"home/.bun/install/global/node_modules/@openai/codex/bin/codex.js",
       ~r/^bun add -g @openai\/codex@latest$/},
    "a pnpm global install" =>
      {"home/.local/share/pnpm/global/5/node_modules/@openai/codex/bin/codex.js",
       ~r/^pnpm add -g @openai\/codex@latest$/},
    "an npm global prefix" =>
      {"prefix/lib/node_modules/@openai/codex/bin/codex.js",
       ~r/^npm install -g --prefix \S+\/prefix @openai\/codex@latest$/}
  }

  step ~r/^Codex's executable lives in (?<location>an? (?:Vite\+|Bun|pnpm|npm) global .+)$/,
       %{args: [location]} = context do
    {real, _} = Map.fetch!(@managers, location)
    context |> codex_at(real, "bin-link/codex") |> Map.put(:location, location)
  end

  step ~r/^the update command runs (?<updater>.+) to install the latest Codex$/,
       %{args: [_]} = context do
    {_, pattern} = Map.fetch!(@managers, context.location)
    assert context.codex["versionAdvisory"]["updateCommand"] =~ pattern
    assert context.codex["versionAdvisory"]["canUpdate"]
    context
  end

  step "the user opens Codex's update details", context do
    {providers, ctx} = opened_providers(context)
    Map.put(ctx, :codex, Enum.find(providers, &(&1["instanceId"] == "codex")))
  end

  step "no update command is offered for Codex", context do
    advisory = context.codex["versionAdvisory"]
    assert advisory["updateCommand"] == nil
    assert advisory["canUpdate"] == false
    context
  end

  step "the update command runs npm and not Homebrew", context do
    advisory = context.codex["versionAdvisory"]
    npm = Path.join(context.prefix, "bin/npm")

    assert advisory["updateCommand"] ==
             "#{npm} install -g --prefix #{context.prefix} @openai/codex@latest"

    assert advisory["canUpdate"]
    context
  end

  step "the update command quotes that path so it can be pasted into a shell", context do
    line = context.codex["versionAdvisory"]["updateCommand"]
    # What a shell makes of the pasted line is the argv the MC runs.
    {out, 0} = System.cmd("sh", ["-c", "printf '%s\\n' " <> line])

    assert String.split(out, "\n", trim: true) ==
             [
               Path.join(context.prefix, "bin/npm"),
               "install",
               "-g",
               "--prefix",
               context.prefix,
               "@openai/codex@latest"
             ]

    assert line =~ "'"
    context
  end

  # --- what the installer itself would install -------------------------------------------

  # Codex 0.1.0 from Homebrew, whose latest the MC has not asked for yet. The MC knows
  # which version is installed, as it does once it has listed its providers.
  defp unchecked_homebrew_codex(context) do
    context = Acp.ready(context)
    homebrew(context, "codex", :codex_command, "fake_codex.py", "codex-cli %s", "0.1.0")
    World.reset_provider_caches()
    key = {HalC2.ProviderUpdates, {:homebrew, fake_brew(context), "--formula", "codex"}}
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase(key) end)
    assert Acp.provider("codex")["version"] == "0.1.0"
    World.put_app_env(:provider_update_checks, true)
    context
  end

  step "Codex was installed with Homebrew", context do
    context = unchecked_homebrew_codex(context)
    brew_has(context, "codex", "0.1.0")
    context
  end

  step "npm already has a release that Homebrew has not published yet", context do
    File.write!(Path.join(context.mc.home, "homebrew/npm.latest"), "9.9.9")
    context
  end

  # Homebrew has nothing newer than the installed 0.1.0, whatever npm has.
  step "Codex is compared against the version Homebrew would install", context do
    codex = Enum.find(context.providers, &(&1["instanceId"] == "codex"))

    assert %{"status" => "current", "currentVersion" => "0.1.0", "latestVersion" => "0.1.0"} =
             codex["versionAdvisory"]

    assert logged_lines(context, "brew-info.log") == ["info --json=v2 --formula codex"]
    refute Enum.any?(logged_lines(context, "npm-lookups.log"), &(&1 =~ "@openai/codex"))
    context
  end

  # Half a second stands in for the ten.
  step "Homebrew does not answer within ten seconds", context do
    World.put_app_env(:installer_lookup_timeout, 500)
    File.write!(Path.join(context.mc.home, "homebrew/codex.silent"), "")
    context
  end

  # The MC read 0.1.0 with 0.2.0 to come; since then `brew upgrade` put 0.2.0 in a keg of
  # its own, and Homebrew has published 0.3.0.
  step "Codex was installed with Homebrew and upgraded outside HAL-C2", context do
    context = unchecked_homebrew_codex(context)
    brew_said(context, "codex", "0.2.0")
    before = Acp.provider("codex")
    assert before["version"] == "0.1.0"
    assert before["versionAdvisory"]["latestVersion"] == "0.2.0"

    brew = Path.join(context.mc.home, "homebrew")
    File.rename!(Path.join(brew, "Cellar/codex/0.1.0"), Path.join(brew, "Cellar/codex/0.2.0"))
    File.rm!(Path.join(brew, "bin/codex"))
    File.ln_s!(Path.join(brew, "Cellar/codex/0.2.0/bin/codex"), Path.join(brew, "bin/codex"))
    File.write!(Path.join(brew, "codex.version"), "0.2.0")
    brew_has(context, "codex", "0.3.0")
    context
  end

  step "the user refreshes Codex's status", context do
    assert logged_lines(context, "brew-info.log") == []
    HalC2.Steps.Settings.Updates.check(context)
  end

  step "the installed and latest versions are read anew from Homebrew", context do
    codex = Enum.find(context.providers, &(&1["instanceId"] == "codex"))
    assert codex["version"] == "0.2.0"

    assert %{
             "status" => "behind_latest",
             "currentVersion" => "0.2.0",
             "latestVersion" => "0.3.0"
           } = codex["versionAdvisory"]

    assert logged_lines(context, "brew-info.log") == ["info --json=v2 --formula codex"]
    context
  end

  # A check nobody asked for (a client connecting, the MC's own), with a newer release out.
  step "background checks keep using the cached answer", context do
    brew_has(context, "codex", "0.4.0")

    {{:ok, %{"providers" => providers}}, context} =
      World.call_keeping(context, "server.refreshProviders", %{}, "default", 60_000)

    {opened, context} = opened_providers(context, "opened after")

    for providers <- [providers, opened] do
      codex = Enum.find(providers, &(&1["instanceId"] == "codex"))
      assert codex["versionAdvisory"]["latestVersion"] == "0.3.0"
    end

    assert logged_lines(context, "brew-info.log") == ["info --json=v2 --formula codex"]
    context
  end

  # Homebrew's casks may name no version: `latest` is whatever is downloaded.
  step "Pi was installed from a Homebrew cask whose version is {string}",
       %{args: [version]} = context do
    context = Acp.ready(context)
    brew = fake_brew(context)
    pi = Path.join(context.mc.home, "homebrew/Caskroom/pi/#{version}/pi")
    context = FakeAcp.install_pi(context, %{}, enabled: true, path: pi)
    brew_has(context, "pi", version)

    ExUnit.Callbacks.on_exit(fn ->
      for key <- [{:homebrew, brew, "--cask", "pi"}, "pi"],
          do: :persistent_term.erase({HalC2.ProviderUpdates, key})

      :persistent_term.erase({HalC2.ProviderUpdates, "pi", :offered})
    end)

    assert is_binary(FakeAcp.probe("pi")["version"])
    World.put_app_env(:provider_update_checks, true)
    context
  end

  step "Pi's update status is unknown", context do
    assert logged_lines(context, "brew-info.log") == ["info --json=v2 --cask pi"]
    pi = FakeAcp.find(context.providers, "pi")
    assert is_binary(pi["version"])
    assert pi["versionAdvisory"]["currentVersion"] == pi["version"]
    assert pi["versionAdvisory"]["status"] == "unknown"
    context
  end

  step "no update to a version called {string} is offered", %{args: [version]} = context do
    advisory = FakeAcp.find(context.providers, "pi")["versionAdvisory"]
    assert advisory["latestVersion"] == nil
    refute advisory["updateCommand"] =~ version
    context
  end

  step "a provider is installed through Homebrew", context do
    context = Acp.ready(context)

    homebrew(
      context,
      "claude-code",
      :claude_command,
      "fake_claude.py",
      "%s (Claude Code)",
      "1.0.0"
    )

    brew_has(context, "claude-code", "1.1.0")
    World.reset_provider_caches()
    World.put_app_env(:provider_update_checks, true)
    context
  end

  # As a client connecting has it listed, and as its user refreshes it.
  step "the MC works out how that provider is installed and updated", context do
    {_, context} = opened_providers(context)

    HalC2.Steps.Settings.Updates.check(Map.put(context, :provider, "claudeAgent"))
  end

  step "Homebrew's registry is not asked about it", context do
    claude = Enum.find(context.providers, &(&1["instanceId"] == "claudeAgent"))

    assert %{
             "currentVersion" => "1.0.0",
             "latestVersion" => nil,
             "status" => "unknown",
             "updateCommand" => "brew upgrade claude-code"
           } = claude["versionAdvisory"]

    key = {:homebrew, fake_brew(context), "--formula", "claude-code"}
    refute :persistent_term.get({HalC2.ProviderUpdates, key, :reading}, false)
    assert logged_lines(context, "brew-info.log") == []
    context
  end

  # A pnpm first on the PATH, at `version`, that would install release `latest` of
  # `package` though the registry's newest is 9.9.9, and logs what it is asked. The
  # installed release is in the file `installed`; `pnpm add` then runs the script `added`,
  # if any, with that release and its own arguments.
  defp fake_pnpm(context, version, package, latest, installed, added \\ "") do
    pnpm = Path.join(context.mc.home, "pnpm-bin/pnpm")
    File.mkdir_p!(Path.dirname(pnpm))

    File.write!(pnpm, """
    #!/bin/sh
    echo "$*" >> #{sh(Path.join(context.mc.home, "pnpm.log"))}
    package=#{sh(package)} latest=#{sh(latest)} installed=$(cat #{sh(installed)})
    case "$1" in
      --version) echo #{sh(version)} ;;
      outdated)
        if [ "$installed" = "$latest" ]; then echo '{}'; exit 0; fi
        printf '{"%s":{"current":"%s","latest":"%s"}}' "$package" "$installed" "$latest"
        exit 1 ;;
      ls) printf '[{"dependencies":{"%s":{"version":"%s"}}}]' "$package" "$installed" ;;
      add)
        for spec; do :; done
        release=${spec##*@}
        [ "$release" = latest ] && release=9.9.9
        echo "$release" > #{sh(installed)}
        added=#{sh(added)}
        [ -z "$added" ] || sh "$added" "$release" "$*" ;;
    esac
    """)

    npm = Path.join(Path.dirname(pnpm), "npm")
    log = Path.join(context.mc.home, "npm-lookups.log")
    File.write!(npm, "#!/bin/sh\necho \"$*\" >> #{sh(log)}\necho '\"9.9.9\"'\n")
    for path <- [pnpm, npm], do: File.chmod!(path, 0o755)
    World.put_os_env("PATH", Path.dirname(pnpm) <> ":" <> System.get_env("PATH"))

    ExUnit.Callbacks.on_exit(fn ->
      for {{HalC2.ProviderUpdates, asked} = key, _} <- :persistent_term.get(),
          is_tuple(asked) and pnpm in Tuple.to_list(asked),
          do: :persistent_term.erase(key)
    end)

    World.put_app_env(:provider_update_checks, true)
    context
  end

  # The pnpm of the global install Codex 0.1.0 is in, which would install `latest`, under
  # no compatibility policy.
  defp codex_pnpm(context, latest) do
    World.put_app_env(:provider_compatibility, [])
    installed = Path.join(Path.dirname(File.read_link!(context.codex_link)), "version")
    File.write!(installed, "0.1.0")
    assert Acp.provider("codex")["version"] == "0.1.0"
    fake_pnpm(context, "9.15.0", "@openai/codex", latest, installed)
  end

  step "Codex was installed globally with pnpm", context do
    {real, _} = Map.fetch!(@managers, "a pnpm global install")
    context |> Acp.ready() |> codex_at(real, "bin-link/codex")
  end

  step "the registry's newest Codex is one pnpm will not install yet", context do
    codex_pnpm(context, "0.2.0")
  end

  step "the MC checks Codex for updates", context do
    HalC2.Steps.Settings.Updates.check(context)
  end

  step "only a version pnpm will install is offered", context do
    assert %{
             "status" => "behind_latest",
             "latestVersion" => "0.2.0",
             "canUpdate" => true,
             "updateCommand" => "pnpm add -g @openai/codex@0.2.0"
           } = HalC2.Steps.Settings.Updates.advisory(context, "Codex")

    context
  end

  step "Codex {string} is advertised as the latest version", %{args: [version]} = context do
    context = context |> codex_pnpm(version) |> HalC2.Steps.Settings.Updates.check()

    assert %{"status" => "behind_latest", "latestVersion" => ^version} =
             HalC2.Steps.Settings.Updates.advisory(context, "Codex")

    context
  end

  step "pnpm is asked to install Codex {string} and not {string}",
       %{args: [version, tag]} = context do
    assert {:ok, %{"providers" => providers}} = context.reply
    assert [install] = for("add " <> _ = line <- logged_lines(context, "pnpm.log"), do: line)
    assert install == "add -g @openai/codex@#{version}"
    refute install =~ tag

    assert %{"version" => ^version, "updateState" => %{"status" => "succeeded"}} =
             Enum.find(providers, &(&1["instanceId"] == "codex"))

    context
  end

  # As it was offered; the entry after the update shows the same.
  step "the copyable update command names {string} too", %{args: [version]} = context do
    command = "pnpm add -g @openai/codex@#{version}"
    offered = HalC2.Steps.Settings.Updates.advisory(context, "Codex")
    assert %{"updateCommand" => ^command, "canUpdate" => true} = offered
    assert Acp.provider("codex")["versionAdvisory"]["updateCommand"] == command
    context
  end

  # OpenCode 1.14.19 as pnpm lays it out. What pnpm installs only says its install script
  # has not run, as `opencode-ai` does, until that script puts the program in place.
  step "OpenCode was installed as a pnpm global package with pnpm 10.4 or newer", context do
    home = HalC2.Test.Mc.Host.home(context)
    package = Path.join(home, ".local/share/pnpm/global/5/node_modules/opencode-ai")
    bin = Path.join(package, "bin/opencode")
    context = FakeAcp.install(context, "opencode", %{}, enabled: true, path: bin)
    program = Path.join(package, "program")
    installed = Path.join(package, "version")
    File.cp!(bin, program)
    File.write!(installed, "1.14.19")
    config = Path.join(FakeAcp.fake(context).dir, "config.json")

    File.write!(Path.join(package, "postinstall.sh"), """
    echo ran >> #{sh(Path.join(context.mc.home, "postinstall.log"))}
    cp #{sh(program)} #{sh(bin)}
    python3 -c 'import json,sys; p=sys.argv[1]; c=json.load(open(p)); c["version"]=sys.argv[2]; json.dump(c,open(p,"w"))' #{sh(config)} "$1"
    """)

    ExUnit.Callbacks.on_exit(fn ->
      for key <- [:state, :offered],
          do: :persistent_term.erase({HalC2.ProviderUpdates, "opencode", key})
    end)

    assert FakeAcp.probe("opencode")["version"] == "1.14.19"

    added = Path.join(package, "added.sh")

    File.write!(added, """
    printf '#!/bin/sh\\necho "its install script has not run" >&2\\nexit 1\\n' > #{sh(bin)}
    case " $2 " in
      *" --allow-build=opencode-ai "*) sh #{sh(Path.join(package, "postinstall.sh"))} "$1" ;;
    esac
    """)

    fake_pnpm(context, "10.4.0", "opencode-ai", "1.15.0", installed, added)
  end

  step "the user updates OpenCode", context do
    input = %{"instanceId" => "opencode"}

    {{:ok, %{"providers" => providers}}, context} =
      World.call_keeping(context, "server.refreshProviders", input, "default", 60_000)

    assert %{"status" => "behind_latest", "latestVersion" => "1.15.0"} =
             FakeAcp.find(providers, "opencode")["versionAdvisory"]

    {reply, context} =
      World.call_keeping(
        context,
        "server.updateProvider",
        %{"provider" => "opencode"},
        "default",
        60_000
      )

    Map.put(context, :reply, reply)
  end

  step "OpenCode's install script runs as part of the update", context do
    assert {:ok, %{"providers" => providers}} = context.reply
    assert logged_lines(context, "postinstall.log") == ["ran"]

    assert %{"version" => "1.15.0", "updateState" => %{"status" => "succeeded"}} =
             FakeAcp.find(providers, "opencode")

    context
  end

  step "OpenCode is usable afterwards", context do
    assert %{"status" => "ready", "version" => "1.15.0"} = FakeAcp.probe("opencode")
    context = context |> FakeAcp.thread() |> FakeAcp.send_message("hello OpenCode")
    FakeAcp.await_run(context, "completed")
    context
  end

  # --- installs that only look like ones an updater here owns ------------------------------

  # The project's folder is called `lib`, so the path reads like npm's global folder.
  step "Codex's executable is a package inside a project's node_modules", context do
    context =
      codex_at(context, "shop/lib/node_modules/@openai/codex/bin/codex.js", "shop/bin/codex")

    manifest = ~s({"name":"shop","dependencies":{"@openai/codex":"0.1.0"}})
    File.write!(Path.join(context.mc.home, "shop/lib/package.json"), manifest)
    context
  end

  step "Codex's executable sits in a Homebrew keg under a different prefix than the brew on the path",
       context do
    fake_brew(context)
    codex_at(context, "other/Cellar/codex/0.1.0/bin/codex", "other/bin/codex")
  end

  step "Claude's executable on the path is a mise command wrapper for a pinned version",
       context do
    mise_claude(context, "2.1.0", "a mise command wrapper")
  end

  # --- Volta on Windows ------------------------------------------------------------------

  # Volta writes a `.cmd` for cmd.exe and a Bash script for Git Bash beside it. The
  # MC here runs the Bash one, through a `volta` on the PATH that answers for Codex.
  step "Volta installed a provider on Windows with a generated command script and matching package",
       context do
    World.put_app_env(:os_type, {:win32, :nt})
    context = HalC2.Steps.Settings.Updates.install(context, "Codex", "a global npm install")
    volta = Path.join(context.mc.home, "Volta")
    File.mkdir_p!(Path.join(volta, "tools/image/packages/@openai/codex"))
    File.mkdir_p!(Path.join(volta, "bin"))
    File.write!(Path.join(volta, "bin/codex.cmd"), "@echo off\r\nvolta run %~n0 %*\r\n")
    codex = Path.join(volta, "bin/codex")
    File.write!(codex, ~s|#!/bin/bash\nvolta run "$(basename $0)" "$@"\n|)
    File.chmod!(codex, 0o755)

    cli = Path.join(context.mc.home, "Program Files/Volta")
    File.mkdir_p!(cli)
    File.write!(Path.join(cli, "volta"), "#!/bin/sh\necho 'codex-cli 0.1.0'\n")
    File.chmod!(Path.join(cli, "volta"), 0o755)
    World.put_env("PATH", cli <> ":" <> System.get_env("PATH", ""))
    World.put_app_env(:codex_command, [codex])
    context
  end

  step "a new version is available", context do
    {providers, ctx} = opened_providers(context)
    codex = Enum.find(providers, &(&1["instanceId"] == "codex"))
    assert codex["versionAdvisory"]["latestVersion"] == "9.9.9"
    Map.put(ctx, :codex, codex)
  end

  step "the user can update the provider in the app", context do
    assert %{"canUpdate" => true, "updateCommand" => "volta install @openai/codex@latest"} =
             context.codex["versionAdvisory"]

    context
  end

  # --- an update runs with the provider's own PATH ---------------------------------------

  step "Codex was installed with npm into a Node that only Codex's environment puts on the PATH",
       context do
    context =
      codex_at(context, "node/lib/node_modules/@openai/codex/bin/codex.js", "bin-link/codex")

    context = without_npm(context)
    prefix = Path.join(context.mc.home, "node")
    refute File.exists?(Path.join(prefix, "bin/npm"))
    bin = Path.join(context.mc.home, "codex-path")
    log = Path.join(context.mc.home, "codex-npm.log")
    fake_npm(Path.join(bin, "npm"), log, Path.dirname(File.read_link!(context.codex_link)))

    World.merge_settings(%{
      "providerInstances" => %{
        "codex" => %{
          "environment" => [
            %{"name" => "PATH", "value" => bin <> ":" <> System.get_env("PATH")}
          ]
        }
      }
    })

    context |> Map.put(:prefix, prefix) |> Map.put(:npm_log, log)
  end

  step "the update finds npm on Codex's PATH and installs the latest Codex", context do
    assert {:ok, %{"providers" => providers}} = context.reply

    assert File.read!(context.npm_log) ==
             "install -g --prefix #{context.prefix} @openai/codex@latest\n"

    codex = Enum.find(providers, &(&1["instanceId"] == "codex"))
    assert codex["version"] == "9.9.9"
    assert %{"status" => "succeeded"} = codex["updateState"]
    context
  end

  # --- periodic checks (`HalC2.ModelRefresh`) ------------------------------------------

  # A registry agent, run as the fake agent "acme".
  @checked "acpRegistry_acme"

  # Not a registry agent: what one answered is reused, and its failure is a warning
  # (`acp-registry.feature`).
  @periodic "cursor"

  step "an enabled provider is ready", context do
    ctx = Acp.publish(context) |> Acp.run_as(@periodic, "acme")
    Acp.control(ctx, "acme", %{"auth" => "file", "methods" => @login})
    File.write!(Path.join(Acp.dir(ctx), "acme.auth"), "signed in")
    Acp.put_instance(@periodic, %{"driver" => @periodic, "enabled" => true})
    HalC2.Acp.load()
    assert %{"status" => "ready", "models" => [_ | _]} = Acp.provider(@periodic)
    ctx
  end

  step "a periodic status check returns a non-authentication error", context do
    ctx = session_error(context, "the agent is busy")
    test = self()
    handler = "periodic-check-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:hal_c2, :model_refresh, :read],
      fn _event, %{next_ms: next}, read, _ -> send(test, {:periodic_check, next, read}) end,
      nil
    )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler) end)

    ExUnit.Callbacks.start_supervised!(
      {HalC2.ModelRefresh, interval: :timer.minutes(15), retry: :timer.minutes(1)}
    )

    Map.put(ctx, :periodic, full_check())
  end

  step "the provider stays marked ready and schedules a recheck in 30 seconds", context do
    assert {30_000, %{action: :full, held: [@periodic]}} = context.periodic
    # The check did ask the agent, and got its error.
    assert length(Acp.requests(context, "acme", "session/new")) >= 2
    assert %{"status" => "ready", "models" => [_ | _]} = entry = Acp.provider(@periodic)
    refute entry["message"]
    context
  end

  step "only if the recheck also fails does the provider become unavailable", context do
    # A recheck that passes leaves it ready, and the next failure is a first one again.
    session_error(context, nil)
    assert {_, %{action: :recheck, acp: [@periodic], held: []}} = tick()
    assert Acp.provider(@periodic)["status"] == "ready"

    session_error(context, "the agent is busy")
    assert {30_000, %{held: [@periodic]}} = full_check()
    assert Acp.provider(@periodic)["status"] == "ready"
    assert {_, %{action: :recheck, held: []}} = tick()
    assert %{"status" => "error", "message" => message} = Acp.provider(@periodic)
    assert message =~ "the agent is busy"
    context
  end

  step "an unauthenticated result still updates the provider status immediately", context do
    session_error(context, nil)
    full_check()
    assert Acp.provider(@periodic)["status"] == "ready"

    File.rm!(Path.join(Acp.dir(context), "acme.auth"))
    assert {_, %{action: :full, held: []}} = full_check()
    assert %{"auth" => %{"status" => "unauthenticated"}} = entry = Acp.provider(@periodic)
    refute entry["status"] == "ready"
    context
  end

  defp session_error(ctx, message),
    do: Acp.control(ctx, "acme", %{"sessionError" => message, "sessionErrorCode" => -32_603})

  # Fifteen minutes on: the next tick is a full read.
  defp full_check do
    :sys.replace_state(
      HalC2.ModelRefresh,
      &%{&1 | full_at: System.monotonic_time(:millisecond)}
    )

    tick()
  end

  # The next tick, now rather than when its clock comes round; what it read.
  defp tick do
    send(HalC2.ModelRefresh, :tick)
    assert_receive {:periodic_check, next_ms, read}, 30_000
    {next_ms, read}
  end

  # --- how an update ends, and what waits for it ------------------------------------------

  # The updater asks its question on the input it is given; the command would sit there
  # for the 30 seconds an update has here.
  step "a provider's update command stops to read an answer", context do
    World.put_app_env(:provider_update_minute, 1_000)

    context
    |> HalC2.Steps.Settings.Updates.install("Codex", "a global npm install")
    |> HalC2.Steps.Settings.Updates.check()
    |> npm_update(
      ~s(printf 'Replace the installed Codex? [y/N] '\nread answer || { echo "npm error no answer was given" >&2; exit 1; })
    )
  end

  step "the user updates the provider", context do
    {reply, context} =
      World.call_keeping(
        context,
        "server.updateProvider",
        %{"provider" => "codex"},
        "default",
        60_000
      )

    Map.put(context, :reply, reply)
  end

  step "the update fails with the command's own message", context do
    message = "Update command exited with code 1: npm error no answer was given"
    assert {:error, ^message, _} = context.reply
    assert %{"status" => "failed", "message" => ^message} = state = codex_update_state()
    assert state["output"] =~ "Replace the installed Codex?"
    context
  end

  step "it does not wait until it times out", context do
    %{"startedAt" => started, "finishedAt" => finished} = codex_update_state()
    [started, finished] = for at <- [started, finished], do: elem(DateTime.from_iso8601(at), 1)
    assert DateTime.diff(finished, started, :millisecond) < 30_000
    context
  end

  # One of each: Codex's updater fails, and Homebrew leaves Claude at the version it had.
  step "a provider's previous update ended as failed or unchanged", context do
    context =
      context
      |> Acp.ready()
      |> HalC2.Steps.Settings.Updates.install("Codex", "a global npm install")
      |> npm_update(~s(echo "npm error code EACCES" >&2\nexit 1))

    homebrew(
      context,
      "claude-code",
      :claude_command,
      "fake_claude.py",
      "%s (Claude Code)",
      "1.0.0"
    )

    brew_said(context, "claude-code", "9.9.9")
    {_, context} = World.call_keeping(context, "server.refreshProviders", %{}, "default", 60_000)

    context =
      for driver <- ["codex", "claudeAgent"], reduce: context do
        context ->
          update = %{"provider" => driver}

          {_, context} =
            World.call_keeping(context, "server.updateProvider", update, "default", 60_000)

          context
      end

    assert %{"status" => "failed"} = Acp.provider("codex")["updateState"]
    assert %{"status" => "unchanged"} = Acp.provider("claudeAgent")["updateState"]
    context
  end

  step "the provider is then updated outside HAL-C2 to the latest version", context do
    for version <- [
          "npm/lib/node_modules/@openai/codex/bin/version",
          "homebrew/claude-code.version"
        ],
        do: File.write!(Path.join(context.mc.home, version), "9.9.9")

    context
  end

  step "the user refreshes providers", context do
    {reply, context} =
      World.call_keeping(context, "server.refreshProviders", %{}, "default", 60_000)

    assert {:ok, %{"providers" => providers}} = reply
    Map.put(context, :providers, providers)
  end

  step "the stale update error or unchanged notice clears from the provider row", context do
    {opened, context} = opened_providers(context, "opened after")

    for providers <- [context.providers, opened], driver <- ["codex", "claudeAgent"] do
      provider = Enum.find(providers, &(&1["instanceId"] == driver))
      assert provider["versionAdvisory"]["status"] == "current"
      assert provider["updateState"] == nil
    end

    context
  end

  # Homebrew holds Claude's update, which will leave it at the version it has.
  step "a client is open on Settings while Claude updates", context do
    context = Acp.ready(context)

    homebrew(
      context,
      "claude-code",
      :claude_command,
      "fake_claude.py",
      "%s (Claude Code)",
      "1.0.0"
    )

    brew_said(context, "claude-code", "1.1.0")
    hold = held_install(context, "claude-code")
    {_, context} = opened_providers(context, "settings")
    update = Task.async(fn -> HalC2.ProviderUpdates.update(%{"provider" => "claudeAgent"}) end)
    {_, context} = shown_claude(context, "settings", &(&1["updateState"]["status"] == "running"))
    Map.merge(context, %{update: update, hold: hold})
  end

  step "the update finishes without changing Claude's version", context do
    release_to_reader(context.hold)
    assert {:ok, _} = Task.await(context.update, 30_000)
    context
  end

  step "the client stops showing Claude as updating", context do
    ended? = &(&1["updateState"]["status"] not in ["queued", "running"])
    {claude, context} = shown_claude(context, "settings", ended?)

    assert %{
             "status" => "unchanged",
             "message" =>
               "Update command completed, but HAL-C2 still detects an outdated provider version."
           } = claude["updateState"]

    Map.put(context, :claude, claude)
  end

  step "it shows what a client opened afterwards shows", context do
    # All but when each list was put together, which is stamped as it is read.
    unstamped = &Map.delete(&1, "checkedAt")
    {providers, context} = opened_providers(context, "opened after")
    opened = Enum.find(providers, &(&1["instanceId"] == "claudeAgent"))
    assert unstamped.(opened) == unstamped.(context.claude)

    # Nor is an older list still on its way to it: what comes with the next change says the same.
    HalC2.Settings.notify_providers()
    {claude, context} = shown_claude(context, "settings", fn _ -> true end)
    assert unstamped.(claude) == unstamped.(context.claude)
    context
  end

  # A Homebrew Codex whose update is held, run as the fake that logs what it is asked.
  step "a one-click update is currently installing for a provider", context do
    context = World.create_project(context, "shop")
    World.put_env("FAKE_CODEX_LOG", Path.join(context.mc.home, "codex-requests.log"))
    context = context |> homebrew_codex() |> World.providers()
    File.write!(Path.join(context.mc.home, "homebrew/codex.upgrade"), "0.2.0")
    hold = held_install(context, "codex")

    Acp.put_settings(
      &Map.put(&1, "textGenerationModelSelection", %{
        "instanceId" => "codex",
        "model" => "gpt-5.4-mini"
      })
    )

    {_, context} = opened_providers(context)
    update = Task.async(fn -> HalC2.ProviderUpdates.update(%{"provider" => "codex"}) end)
    running? = &(&1["updateState"]["status"] == "running")
    {_, context} = shown(context, "default", "codex", running?)
    Map.merge(context, %{update: update, hold: hold})
  end

  # Both ask for Codex while it is replaced, and each says it waits.
  step "a thread launch or text generation request targets that provider", context do
    test = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:hal_c2, :provider_updates, :wait],
        fn _event, _measurements, %{instance: instance}, _ -> send(test, {:waits, instance}) end,
        nil
      )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler) end)
    root = World.project(context).root
    launch = Task.async(fn -> World.launch_on(context, "Waiting", "codex", "hello") end)
    assert_receive {:waits, "codex"}, 15_000
    title = Task.async(fn -> HalC2.TextGeneration.thread_title(root, "name this") end)
    assert_receive {:waits, "codex"}, 15_000
    Map.merge(context, %{launch: launch, title: title})
  end

  step "it waits for the update to finish before starting the provider process", context do
    text_log = Path.join(Acp.dir(context), "text.log")
    refute "end codex" in brew_log(context)
    assert World.codex_requests(context, "turn/start") == []
    refute File.exists?(text_log)

    release_to_reader(context.hold)
    assert {:ok, _} = Task.await(context.update, 30_000)
    launched = Task.await(context.launch, 30_000)
    assert {:ok, %{"title" => _}} = Task.await(context.title, 30_000)
    World.await_runs(launched, "Waiting", ["completed"], 30_000)

    assert brew_log(context) == ["start codex", "end codex"]
    assert [_] = World.codex_requests(context, "turn/start")
    assert File.exists?(text_log)
    launched
  end

  # --- installs no updater here can replace -----------------------------------------------

  # Laid out as npm would, with an npm beside it: only the store says it cannot be updated.
  step "a provider CLI binary resides in the read-only Nix store", context do
    World.put_app_env(:nix_store, Path.join(context.mc.home, "nix/store/"))
    package = "nix/store/abc-codex-0.1.0/lib/node_modules/@openai/codex/bin"
    context = codex_at(context, "#{package}/codex.js", "nix-profile/bin/codex")
    npm = Path.join(context.mc.home, "nix/store/abc-codex-0.1.0/bin/npm")
    log = Path.join(context.mc.home, "updater.log")
    fake_npm(npm, log, Path.join(context.mc.home, package))
    Map.put(context, :updater_log, log)
  end

  step "HAL-C2 checks for updates to that provider", context do
    HalC2.Steps.Settings.Updates.check(context)
  end

  step "it does not offer an in-app update action that would fail on the read-only store",
       context do
    assert %{"status" => "behind_latest", "canUpdate" => false, "updateCommand" => nil} =
             HalC2.Steps.Settings.Updates.advisory(context, "Codex")

    no_update_runs(context, ["codex"])
  end

  # Codex as npm lays it out and Claude where its own updater would run, both under the
  # prefix of a `port` that says they are its own.
  step "an agent CLI binary is owned by MacPorts under {string}", %{args: [prefix]} = context do
    prefix = String.trim_leading(prefix, "/")
    package = "#{prefix}/lib/node_modules/@openai/codex/bin"
    context = codex_at(context, "#{package}/codex.js", "#{prefix}/bin/codex")
    in_home = &Path.join(context.mc.home, &1)
    log = in_home.("updater.log")
    fake_npm(in_home.("#{prefix}/bin/npm"), log, in_home.(package))

    claude = in_home.("#{prefix}/share/claude/versions/claude")
    File.mkdir_p!(Path.dirname(claude))

    File.write!(claude, """
    #!/bin/sh
    if [ "$1" = update ]; then echo "claude update" >> #{sh(log)}; fi
    echo "0.1.0 (Claude Code)"
    """)

    File.ln_s!(claude, in_home.("#{prefix}/bin/claude"))
    World.put_app_env(:claude_command, [in_home.("#{prefix}/bin/claude")])

    port = in_home.("#{prefix}/bin/port")

    File.write!(port, """
    #!/bin/sh
    [ "$1" = provides ] || exit 1
    echo "$2 is provided by: $(basename "$2" .js)-cli"
    """)

    for path <- [claude, port], do: File.chmod!(path, 0o755)
    Map.put(context, :updater_log, log)
  end

  # MacPorts is asked beside the check, and clients hear once it answered.
  step "the MC checks how to update that provider", context do
    :ok = HalC2.Settings.watch(self())

    {_, context} = World.call_keeping(context, "server.refreshProviders", %{}, "default", 60_000)
    ports_named(context)
  end

  step "it does not run npm or the CLI's built-in updater", context do
    no_update_runs(context, ["codex", "claudeAgent"])
  end

  step "it reports the install as managed by MacPorts with {string}",
       %{args: [command]} = context do
    {providers, context} = opened_providers(context, "opened after")

    for {driver, port} <- [{"codex", "codex-cli"}, {"claudeAgent", "claude-cli"}] do
      advisory = Enum.find(providers, &(&1["instanceId"] == driver))["versionAdvisory"]
      assert advisory["canUpdate"] == false
      assert advisory["updateCommand"] == "#{command} #{port}"
    end

    context
  end

  defp ports_named(context) do
    named? = &(Acp.provider(&1)["versionAdvisory"]["updateCommand"] != nil)

    if Enum.all?(["codex", "claudeAgent"], named?) do
      context
    else
      assert_receive {:hal_c2_providers_changed, _}, 15_000
      ports_named(context)
    end
  end

  # Asked to update them all the same, the MC refuses and starts no updater.
  defp no_update_runs(context, drivers) do
    context =
      for driver <- drivers, reduce: context do
        context ->
          update = %{"provider" => driver}

          {reply, context} =
            World.call_keeping(context, "server.updateProvider", update, "default", 60_000)

          assert {:error, _, _} = reply
          context
      end

    refute File.exists?(context.updater_log)
    context
  end

  # --- a sign-in the MC did not see -------------------------------------------------------

  # --- how long a check may take -----------------------------------------------------

  @probe_timeout "HAL_C2_PI_PROBE_TIMEOUT_MS"

  # Pi's check asks its version, then discovers its models over its RPC mode. The default
  # deadline is scaled down, so a discovery of a second is a slow machine's.
  step "a valid per-provider readiness timeout override is configured", context do
    World.put_app_env(:pi_discover_ms, 200)
    World.put_os_env(@probe_timeout, "60000")

    models = [%{"provider" => "fake", "id" => "slow", "name" => "Slow", "reasoning" => false}]
    slow = %{"models" => models, "commandDelays" => %{"get_available_models" => 1.0}}
    FakeAcp.install_pi(context, slow, enabled: true)
  end

  step "the MC runs that provider's readiness probe and nested discovery checks", context do
    Map.put(context, :checked, FakeAcp.probe("pi"))
  end

  step "the probe uses the configured override instead of the default deadline", context do
    assert %{"status" => "ready", "models" => models} = context.checked
    assert Enum.any?(models, &(&1["slug"] == "fake/slow")), inspect(models)
    context
  end

  step "unset, non-positive, fractional or overflowing override values fall back to the default timeout",
       context do
    for value <- [nil, "0", "-60000", "1500.5", "2147483648"] do
      World.put_os_env(@probe_timeout, value)
      # With no list from an earlier check to keep, one cut off offers Pi's default alone.
      :persistent_term.erase({HalC2.Acp, "pi", :pi_last_models})
      assert %{"models" => [%{"slug" => "default"}]} = FakeAcp.probe("pi"), inspect(value)
    end

    context
  end

  step "a provider's last probe reported a sign-in failure", context do
    ctx = Acp.publish(context) |> Acp.run_as(@checked, "acme")
    Acp.control(ctx, "acme", %{"auth" => "file", "methods" => @login})
    Acp.add_registry_instance(@checked, "acme")
    HalC2.Acp.load()
    assert %{"auth" => %{"status" => "unauthenticated"}} = Acp.provider(@checked)

    ExUnit.Callbacks.start_supervised!(
      {HalC2.ModelRefresh, interval: :timer.minutes(15), retry: :timer.minutes(1)}
    )

    ctx
  end

  step "the user signs in externally without changing the provider's saved settings", context do
    File.write!(Path.join(Acp.dir(context), "acme.auth"), "signed in")
    # Nothing told the MC.
    assert %{"auth" => %{"status" => "unauthenticated"}} = Acp.provider(@checked)
    context
  end

  step "settings are applied", context do
    test = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:hal_c2, :model_refresh, :sign_ins],
      fn _event, _measurements, %{again: again}, _ -> send(test, {:sign_ins, again}) end,
      nil
    )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler) end)
    asked = length(Acp.requests(context, "acme", "session/new"))
    saved = HalC2.Settings.settings()["providerInstances"]
    Acp.put_settings(&Map.put(&1, "enableProviderUpdateChecks", false))
    assert HalC2.Settings.settings()["providerInstances"] == saved
    assert_receive {:sign_ins, false}, 30_000
    Map.put(context, :asked, asked)
  end

  step "the MC re-probes that provider instead of reusing the failed sign-in snapshot",
       context do
    assert length(Acp.requests(context, "acme", "session/new")) > context.asked
    {providers, context} = opened_providers(context, "opened after")

    assert %{"status" => "ready", "models" => [_ | _]} =
             entry = Enum.find(providers, &(&1["instanceId"] == @checked))

    refute entry["auth"]["status"] == "unauthenticated"
    context
  end

  # Makes Homebrew hold its next upgrade of `name` until `release_to_reader/1`.
  defp held_install(context, name) do
    hold = Path.join(context.mc.home, "homebrew/#{name}.hold")
    {_, 0} = System.cmd("mkfifo", [hold])
    ExUnit.Callbacks.on_exit(fn -> release(hold) end)
    hold
  end

  defp shown_claude(context, client, fun), do: shown(context, client, "claudeAgent", fun)

  # The first entry of `instance` in the lists the MC sends `client` that `fun` accepts.
  defp shown(context, client, instance, fun) do
    entry = fn frame ->
      providers = frame["providers"] || frame["config"]["providers"] || []
      Enum.find(providers, &(&1["instanceId"] == instance))
    end

    {frame, ws} =
      Mc.await(
        World.client(context, client),
        &(&1["t"] in ["config", "config.providers"] and entry.(&1) != nil and fun.(entry.(&1)))
      )

    {entry.(frame), World.put_client(context, client, ws)}
  end

  # A policy for `driver` that supports every release and recommends `version`.
  defp recommending(driver, version),
    do: %{
      "driver" => driver,
      "halC2Range" => ">=0",
      "recommendedVersion" => version,
      "ranges" => [%{"range" => ">=0", "status" => "supported"}]
    }
end
