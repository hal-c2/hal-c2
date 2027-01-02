defmodule HalC2.Steps.Providers.Claude do
  @moduledoc """
  Steps for `features/providers/claude.feature`. Claude runs on `fake_claude.py` (see
  `HalC2.Test.Mc.World.fake_providers/2`), which plays scripted turns from trigger
  words in the message and logs what it was sent.
  """
  use Cucumber.StepDefinition
  import HalC2.Test.Shell, only: [sh: 1]
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Subprocess.Orphans
  alias HalC2.Test.{FakeSystemd, Mc}
  alias HalC2.Test.Mc.World

  @thread "Claude work"

  # The composer's option ids, by the names the scenarios use.
  @options %{
    "reasoning" => "effort",
    "fast mode" => "fastMode",
    "thinking" => "thinking",
    "context window" => "contextWindow"
  }

  # --- install and updates -----------------------------------------------------------

  step "the claude command is installed on the MC", context do
    context = World.fake_providers(context)
    assert System.find_executable(hd(Application.get_env(:hal_c2, :claude_command)))
    context
  end

  step "the claude command is not installed on the MC", context do
    context = World.fake_providers(context)
    World.put_app_env(:claude_command, ["hal-c2-test-no-claude"])
    World.reset_provider_caches()
    context
  end

  step "Claude is listed as ready with its installed version", context do
    assert %{"status" => "ready", "installed" => true, "version" => "2.1.0"} =
             claude(context.providers)

    context
  end

  step "the installed Claude is older than the latest published version", context do
    context |> World.fake_providers(claude_layout: :native) |> latest("claudeAgent", "9.9.9")
  end

  step "Claude shows that an update is available and how it will be installed", context do
    assert %{
             "status" => "behind_latest",
             "currentVersion" => "2.1.0",
             "latestVersion" => "9.9.9",
             "canUpdate" => true,
             "updateCommand" => command
           } = claude(context.providers)["versionAdvisory"]

    # Claude's own installer updates it.
    assert command =~ ~r{/bin/claude update$}
    context
  end

  step "Claude was installed by its own native installer and is outdated", context do
    context |> World.fake_providers(claude_layout: :native) |> latest("claudeAgent", "9.9.9")
  end

  step "the user updates Claude", context do
    {reply, context} =
      World.call(context, "server.updateProvider", %{"provider" => "claudeAgent"})

    Map.put(context, :reply, reply)
  end

  step "Claude updates itself and the new version is shown", context do
    assert {:ok, %{"providers" => providers}} = context.reply

    assert %{"version" => "9.9.9", "versionAdvisory" => %{"status" => "current"}} =
             claude(providers)

    {providers, context} = World.provider_list(context)
    assert claude(providers)["version"] == "9.9.9"
    context
  end

  step "the user opens the update details for Claude", context do
    {providers, context} = World.provider_list(context)

    {reply, context} =
      World.call(context, "server.updateProvider", %{"provider" => "claudeAgent"})

    context |> Map.put(:providers, providers) |> Map.put(:reply, reply)
  end

  step "the user is told to update Claude by hand", context do
    assert %{"canUpdate" => false, "updateCommand" => nil, "status" => "behind_latest"} =
             claude(context.providers)["versionAdvisory"]

    assert {:error, message, _} = context.reply
    assert message =~ "This installation cannot be updated from here."
    context
  end

  # The launcher sits where Claude's own installer puts its link, and logs what it is asked.
  step "Claude is run through a launcher script that is not Claude's native install",
       context do
    context = World.fake_providers(context)
    launcher = Path.join(Mc.tmp_dir(context.mc, "claude-launcher"), ".local/bin/claude")
    log = launcher <> ".log"
    File.mkdir_p!(Path.dirname(launcher))

    File.write!(launcher, """
    #!/bin/sh
    echo "$1" >> #{sh(log)}
    exec #{sh(context.fakes.claude)} "$@"
    """)

    File.chmod!(launcher, 0o755)
    World.put_app_env(:claude_command, [launcher])
    World.reset_provider_caches()
    context |> latest("claudeAgent", "9.9.9") |> Map.put(:launcher_log, log)
  end

  step "Claude's own updater is not offered", context do
    assert %{"canUpdate" => false, "updateCommand" => nil, "canInstallVersion" => false} =
             claude(context.providers)["versionAdvisory"]

    # Asked to update all the same, the MC ran nothing.
    asked = context.launcher_log |> File.read!() |> String.split()
    assert "--version" in asked
    refute "update" in asked
    context
  end

  # --- WinGet, release channels, and who really installed it --------------------------

  step "Claude was installed with WinGet", context do
    context = World.fake_providers(context)
    home = Mc.tmp_dir(context.mc, "claude-winget-home")

    context
    |> claude_at(
      home,
      Path.join([
        "AppData",
        "Local",
        "Microsoft",
        "WinGet",
        "Packages",
        "Anthropic.ClaudeCode",
        "claude"
      ])
    )
    |> latest("claudeAgent", "9.9.9")
  end

  step "a newer Claude is released", context do
    {providers, context} = World.provider_list(context)
    Map.put(context, :providers, providers)
  end

  step "Claude is reported out of date with the command to update it by hand", context do
    assert %{
             "status" => "behind_latest",
             "updateCommand" => "winget upgrade Anthropic.ClaudeCode"
           } =
             claude(context.providers)["versionAdvisory"]

    context
  end

  step "no Update action is offered", context do
    assert claude(context.providers)["versionAdvisory"]["canUpdate"] == false
    context
  end

  # The instance's Claude settings name the channel, in a config directory of
  # their own; the channel offers the installed 2.1.0.
  defp native_channel(context, channel) do
    context = World.fake_providers(context, claude_layout: :native)
    config = Mc.tmp_dir(context.mc, "claude-channel")

    File.write!(
      Path.join(config, "settings.json"),
      JSON.encode!(%{"autoUpdatesChannel" => channel})
    )

    World.put_os_env("CLAUDE_CONFIG_DIR", config)
    World.reset_provider_caches()
    channel_latest(context, channel, "2.1.0")
  end

  step "Claude was installed by its own native installer and follows the {string} channel",
       %{args: [channel]} = context do
    native_channel(context, channel)
  end

  step "Claude was installed by its own native installer", context do
    context |> World.fake_providers(claude_layout: :native) |> latest("claudeAgent", "9.9.9")
  end

  step "npm has published a newer Claude than the {string} channel offers",
       %{args: [_channel]} = context do
    # npm's last read is far ahead; it is not the native channel's to offer.
    :persistent_term.put(
      {HalC2.ProviderUpdates, "claudeAgent"},
      {"9.9.9", System.monotonic_time(:millisecond)}
    )

    context
  end

  step "the installed Claude is the newest the {string} channel offers",
       %{args: [_channel]} = context do
    {providers, context} = World.provider_list(context)
    Map.put(context, :providers, providers)
  end

  step "Claude is reported up to date", context do
    assert %{"status" => "current", "latestVersion" => "2.1.0"} =
             claude(context.providers)["versionAdvisory"]

    context
  end

  step "Claude's release channel does not answer or answers with something unreadable",
       context do
    # No channel read stands (the reset clears the seeded one), and test update
    # checks are off, so none arrives. npm's last read is still ahead.
    World.reset_provider_caches()

    :persistent_term.put(
      {HalC2.ProviderUpdates, "claudeAgent"},
      {"9.9.9", System.monotonic_time(:millisecond)}
    )

    context
  end

  step "the MC checks Claude for updates", context do
    {providers, context} = World.provider_list(context)
    Map.put(context, :providers, providers)
  end

  step "Claude's latest version is unknown", context do
    assert %{"status" => "unknown", "latestVersion" => nil} =
             claude(context.providers)["versionAdvisory"]

    context
  end

  step "Claude is not reported out of date against npm's releases", context do
    refute claude(context.providers)["versionAdvisory"]["status"] == "behind_latest"
    context
  end

  step "npm's global prefix is {string} of the user's home", %{args: [_prefix]} = context do
    context = World.fake_providers(context)
    Map.put(context, :npm_home, Mc.tmp_dir(context.mc, "claude-npm-local"))
  end

  step "the claude command in {string} links into npm's {string} package",
       %{args: [_bin, _package]} = context do
    home = context.npm_home

    real =
      Path.join([home, ".local", "lib", "node_modules", "@anthropic-ai", "claude-code", "cli.js"])

    File.mkdir_p!(Path.dirname(real))

    File.write!(real, """
    #!/bin/sh
    if [ "$1" = "--version" ]; then echo "2.1.0 (Claude Code)"; exit 0; fi
    exec python3 -u #{sh(Path.expand("../../support/fake_claude.py", __DIR__))} "$@"
    """)

    File.chmod!(real, 0o755)
    link = Path.join([home, ".local", "bin", "claude"])
    File.mkdir_p!(Path.dirname(link))
    File.ln_s!(real, link)
    npm = Path.join([home, ".local", "bin", "npm"])
    File.write!(npm, "#!/bin/sh\nexit 0\n")
    File.chmod!(npm, 0o755)
    World.put_os_env("HOME", home)
    World.put_app_env(:claude_command, [link])
    World.reset_provider_caches()
    context
  end

  # --- too old for a model, compatibility, who updates it ----------------------------

  # The gated manifest model needing the lowest version above `version` (every gated
  # model when the version cannot be read): the one the upgrade message names.
  defp lowest_gated(version) do
    gated =
      for model <- claude_manifest()["models"],
          min = get_in(model, ["adapter", "claudeCode", "minVersion"]),
          is_binary(min),
          version == nil or Version.compare(version, min) == :lt,
          do: {min, model}

    gated
    |> Enum.sort_by(fn {min, _} -> Version.parse!(min) end, Version)
    |> List.first()
  end

  step ~r/^the installed Claude "(?<version>[^"]+)" is older than the version a model requires$/,
       %{args: [version]} = context do
    context = World.fake_providers(context, claude_version: version)
    assert {min, _model} = lowest_gated(version)
    Map.merge(context, %{gated_min: min, gated_from: version})
  end

  step "the installed Claude does not report its version", context do
    context = World.fake_providers(context, claude_version: "not-a-version")
    assert {min, _model} = lowest_gated(nil)
    Map.merge(context, %{gated_min: min, gated_from: nil})
  end

  step ~r/^the installed Claude Code CLI is version (?<version>[\d.]+)$/,
       %{args: [version]} = context do
    World.fake_providers(context, claude_version: version)
  end

  # The provider's own notice: clients show it above the models they offer.
  step ~r/^"(?<name>[^"]+)" is listed under the notice to update Claude Code to v(?<min>[\d.]+) or newer rather than as a selectable model$/,
       %{args: [name, min]} = context do
    assert claude(context.providers)["message"] =~
             "is too old for #{name}. Upgrade to v#{min} or newer to access it."

    refute Enum.any?(context.models, &(&1["name"] == name))

    # From that version on it is an ordinary model, and the notice no longer names it.
    File.write!(Path.join(context.fakes.dir, "claude.version"), min)
    World.reset_provider_caches()
    {providers, context} = World.provider_list(context)
    assert Enum.any?(claude(providers)["models"], &(&1["name"] == name))
    refute to_string(claude(providers)["message"]) =~ name
    context
  end

  step "Claude shows {string} that model", %{args: [prefix]} = context do
    {_min, model} = lowest_gated(context.gated_from)

    assert claude(context.providers)["message"] ==
             "#{prefix} #{model["name"]}. " <>
               "Upgrade to v#{context.gated_min} or newer to access it."

    context
  end

  step "Claude shows {string} the model needing the lowest version",
       %{args: [prefix]} = context do
    {_min, model} = lowest_gated(context.gated_from)
    assert claude(context.providers)["message"] =~ "#{prefix} #{model["name"]}."
    context
  end

  step "is told to upgrade to the version the model requires or newer", context do
    assert claude(context.providers)["message"] =~
             "Upgrade to v#{context.gated_min} or newer to access it."

    context
  end

  step "is told to upgrade to that version or newer", context do
    assert claude(context.providers)["message"] =~
             "Upgrade to v#{context.gated_min} or newer to access it."

    context
  end

  step "Claude Code version {string} is installed", %{args: [version]} = context do
    World.fake_providers(context, claude_version: version)
  end

  step "the MC checks Claude Code", context do
    {providers, context} = World.provider_list(context)
    Map.put(context, :providers, providers)
  end

  step "Claude Code is reported as {string} for this HAL-C2 release",
       %{args: [status]} = context do
    assert %{"status" => ^status} = claude(context.providers)["compatibilityAdvisory"]
    context
  end

  # A fake `claude` where an installer would put it, in a home of its own. It answers
  # `--version` and treats every other call (including `update`) as done.
  defp claude_at(context, home, relative) do
    path = Path.join(home, relative)
    File.mkdir_p!(Path.dirname(path))

    File.write!(path, """
    #!/bin/sh
    if [ "$1" = "--version" ]; then echo "2.1.0 (Claude Code)"; exit 0; fi
    if [ "$1" = "update" ]; then exit 0; fi
    exec python3 -u #{sh(Path.expand("../../support/fake_claude.py", __DIR__))} "$@"
    """)

    File.chmod!(path, 0o755)
    World.put_os_env("HOME", home)
    World.put_app_env(:claude_command, [path])
    World.reset_provider_caches()
    Map.put(context, :claude_home, home)
  end

  # As Claude's own installer leaves it: a link there to the version under
  # `.local/share/claude`. A script of its own there is a launcher, updated by hand
  # ("Claude behind a launcher the MC cannot trace can only be updated by hand").
  step "the claude command lives in {string} of the user's home",
       %{args: [folder]} = context do
    context = World.fake_providers(context)
    home = Mc.tmp_dir(context.mc, "claude-home")
    context = claude_at(context, home, ".local/share/claude/versions/2.1.0")
    link = Path.join([home, folder, "claude"])
    File.mkdir_p!(Path.dirname(link))
    File.ln_s!(Path.join(home, ".local/share/claude/versions/2.1.0"), link)
    World.put_app_env(:claude_command, [link])
    context
  end

  step "the claude command lives under {string} of the user's home",
       %{args: [folder]} = context do
    context = World.fake_providers(context)
    home = Mc.tmp_dir(context.mc, "claude-home")
    claude_at(context, home, Path.join([folder, "versions", "2.1.0", "claude"]))
  end

  step "the claude command lives in an npm global install", context do
    context = World.fake_providers(context)
    home = Mc.tmp_dir(context.mc, "claude-npm-home")
    prefix = Path.join(home, "npm")
    # npm itself is a fake in the prefix, so looking at the update runs nothing real.
    File.mkdir_p!(Path.join(prefix, "bin"))
    npm = Path.join([prefix, "bin", "npm"])
    File.write!(npm, "#!/bin/sh\nexit 0\n")
    File.chmod!(npm, 0o755)

    claude_at(
      context,
      home,
      Path.join(["npm", "lib", "node_modules", "@anthropic-ai", "claude-code", "cli.js"])
    )
  end

  # "the user opens Claude's update details" is the ProviderSetup steps'; it leaves
  # the entry at `context.claude`.
  step "the update command is Claude's own {string}", %{args: [command]} = context do
    assert context.claude["versionAdvisory"]["updateCommand"] =~ ~r{/claude update$}
    assert command == "claude update"
    context
  end

  step "the update command is npm installing {string}", %{args: [package]} = context do
    assert context.claude["versionAdvisory"]["updateCommand"] =~ "npm install -g --prefix"
    assert context.claude["versionAdvisory"]["updateCommand"] =~ package
    context
  end

  # --- models and account ------------------------------------------------------------

  step ~r/^the user opens the model picker for (?:Claude|a Claude thread)$/, context do
    {providers, context} = World.provider_list(context)
    Map.merge(context, %{providers: providers, models: claude(providers)["models"]})
  end

  step "the manifest's Claude models are offered in its order", context do
    offered = Enum.map(context.models, & &1["slug"])
    catalog = Enum.map(claude_manifest()["models"], & &1["slug"])
    assert offered != [] and offered == Enum.filter(catalog, &(&1 in offered))
    context
  end

  step "models the manifest marks as legacy are labelled legacy", context do
    legacy = for m <- claude_manifest()["models"], m["status"] == "legacy", do: m["slug"]
    assert Enum.any?(context.models, & &1["isLegacy"])

    for model <- context.models,
        do: assert(model["isLegacy"] == model["slug"] in legacy, model["slug"])

    context
  end

  # Models as Claude Code 2.1.293 lists them at `initialize`: a `default` row naming the
  # model it resolves to, aliases with their canonical ids, a model the manifest does
  # not know (the made-up Nova 1), and one it gates on a newer Claude Code than the
  # fake's 2.1.0 (Opus 5.5).
  @listed [
    %{
      "value" => "default",
      "resolvedModel" => "claude-opus-5-5",
      "displayName" => "Default (recommended)",
      "description" => "Opus 5.5 · Best for everyday, complex tasks",
      "supportsEffort" => true,
      "supportedEffortLevels" => ~w(low medium high xhigh max),
      "supportsAdaptiveThinking" => true,
      "supportsFastMode" => true,
      "supportsAutoMode" => true
    },
    %{
      "value" => "opus",
      "resolvedModel" => "claude-opus-5-5",
      "displayName" => "Opus 5.5",
      "description" => "For complex work and everyday tasks",
      "supportsEffort" => true,
      "supportedEffortLevels" => ~w(low medium high xhigh max),
      "supportsAdaptiveThinking" => true,
      "supportsFastMode" => true,
      "supportsAutoMode" => true
    },
    %{
      "value" => "sonnet",
      "resolvedModel" => "claude-sonnet-5-5",
      "displayName" => "Sonnet 5.5",
      "description" => "Most efficient for simpler tasks",
      "supportsEffort" => true,
      "supportedEffortLevels" => ~w(low medium high xhigh max),
      "supportsAdaptiveThinking" => true,
      "supportsAutoMode" => true
    },
    %{
      "value" => "claude-sonnet-4-6",
      "resolvedModel" => "claude-sonnet-4-6",
      "displayName" => "Sonnet 4.6",
      "description" => "Efficient for routine tasks",
      "supportsEffort" => true,
      "supportedEffortLevels" => ~w(low medium high max),
      "supportsAdaptiveThinking" => true,
      "supportsAutoMode" => true
    },
    %{
      "value" => "claude-nova-1",
      "resolvedModel" => "claude-nova-1",
      "displayName" => "Nova 1",
      "supportsEffort" => true,
      "supportedEffortLevels" => ~w(low medium high xhigh max)
    }
  ]

  step "the installed Claude lists its models", context do
    context = World.fake_providers(context)
    System.put_env("FAKE_CLAUDE_MODELS", JSON.encode!(@listed))
    context
  end

  step "the installed Claude does not list its models", context do
    # The fake answers `initialize` without models, as a Claude Code too old to list them.
    World.fake_providers(context)
  end

  # The model's options as the thread's model picker offers them, and what it launches with.
  # The older models Claude Code lists next to `@listed`.
  @listed_older [
    %{
      "value" => "claude-haiku-5-5",
      "resolvedModel" => "claude-haiku-5-5",
      "displayName" => "Haiku 5.5",
      "supportsEffort" => true,
      "supportedEffortLevels" => ~w(low medium high xhigh max)
    },
    %{
      "value" => "claude-sonnet-5",
      "resolvedModel" => "claude-sonnet-5",
      "displayName" => "Sonnet 5",
      "supportsEffort" => true,
      "supportedEffortLevels" => ~w(low medium high xhigh max)
    },
    %{
      "value" => "claude-opus-4-6",
      "resolvedModel" => "claude-opus-4-6",
      "displayName" => "Opus 4.6",
      "supportsEffort" => true,
      "supportedEffortLevels" => ~w(low medium high max)
    },
    %{
      "value" => "claude-opus-4-5",
      "resolvedModel" => "claude-opus-4-5",
      "displayName" => "Opus 4.5",
      "supportsEffort" => true,
      "supportedEffortLevels" => ~w(low medium high)
    },
    %{
      "value" => "claude-haiku-4-5",
      "resolvedModel" => "claude-haiku-4-5",
      "displayName" => "Haiku 4.5"
    }
  ]

  step ~r/^the user opens the options for (?<name>(?:Opus|Sonnet|Haiku) [\d.]+)$/,
       %{args: [name]} = context do
    context = World.fake_providers(context, claude_version: "999.0.0")
    System.put_env("FAKE_CLAUDE_MODELS", JSON.encode!(@listed ++ @listed_older))
    ExUnit.Callbacks.on_exit(fn -> System.delete_env("FAKE_CLAUDE_MODELS") end)
    :ok = HalC2.Claude.Provider.load()
    {providers, context} = World.provider_list(context)
    model = Enum.find(claude(providers)["models"], &(&1["name"] == name))
    assert model, "#{name} is not offered"

    Map.merge(context, %{
      window_model: model,
      window_launch: HalC2.Claude.Provider.launch(model["slug"], %{}),
      option_descriptor: descriptor(model, "contextWindow")
    })
  end

  step "there is no context window option and it runs {word}", %{args: [window]} = context do
    refute descriptor(context.window_model, "contextWindow")
    assert context.window_launch.context_window == window_tokens(window)
    # A fixed 1M window still launches with the CLI's 1M suffix.
    assert String.ends_with?(context.window_launch.model, "[1m]") == (window == "1M")
    context
  end

  defp window_tokens("1M"), do: 1_000_000
  defp window_tokens("200k"), do: 200_000

  step "a thread on Opus 5.5, picked as {string}, that saved a 200k context window",
       %{args: [picked]} = context do
    context = World.providers(context)
    System.put_env("FAKE_CLAUDE_MODELS", JSON.encode!(@listed))
    ExUnit.Callbacks.on_exit(fn -> System.delete_env("FAKE_CLAUDE_MODELS") end)
    :ok = HalC2.Claude.Provider.load()

    selection = %{
      "instanceId" => "claudeAgent",
      "model" => picked,
      "options" => [%{"id" => "contextWindow", "value" => "200k"}]
    }

    Map.put(context, :saved_selection, selection)
  end

  step "the user sends it a message", context do
    context =
      World.launch_on(context, @thread, "claudeAgent", "report your usage", %{
        "modelSelection" => context.saved_selection
      })

    World.await_runs(context, @thread, ["completed"])
    if context[:fakes], do: Map.put(context, :argv, last_argv(context)), else: context
  end

  step "Claude is started as {string} and the context meter is out of 1,000,000 tokens",
       %{args: [started]} = context do
    # The first start is the CLI probe; the turn is the last.
    argv = List.last(World.claude_starts(context))
    assert ["--model", started] in pairs(argv)
    assert context_usage(context)["maxTokens"] == 1_000_000
    context
  end

  step "the MC has read the Claude model list", context do
    :ok = HalC2.Claude.Provider.load()
    {providers, context} = World.provider_list(context)
    Map.put(context, :models, claude(providers)["models"])
  end

  step "Claude Code's models are offered in its order with its default marked", context do
    # The `default` row is the model it resolves to, marked as the default.
    assert [
             %{"slug" => "opus", "name" => "Opus 5.5", "isDefault" => true},
             %{"slug" => "sonnet", "name" => "Sonnet 5.5", "isDefault" => false},
             %{"slug" => "claude-sonnet-4-6", "name" => "Sonnet 4.6", "isDefault" => false},
             %{"slug" => "claude-nova-1", "name" => "Nova 1", "isDefault" => false}
           ] = context.models

    context
  end

  step "a thread saved on a model's full id shows the model that covers it", context do
    assert ["claude-opus-5-5", "default"] == listed_model(context, "opus")["aliases"]
    assert ["claude-sonnet-5-5"] == listed_model(context, "sonnet")["aliases"]
    context
  end

  step "{string} names {string} as the model it runs", %{args: [slug, resolved]} = context do
    assert resolved == listed_model(context, slug)["resolvedModel"]
    context
  end

  step "a model Claude Code lists by its own id names no other", context do
    refute Map.has_key?(listed_model(context, "claude-sonnet-4-6"), "resolvedModel")
    context
  end

  step "a listed model the manifest knows offers Claude Code's reasoning levels and ultrathink",
       context do
    # Sonnet 4.6's manifest profile runs "max" as "high"; this Claude Code runs it itself.
    assert ~w(low medium high max ultrathink) ==
             choices(listed_model(context, "claude-sonnet-4-6"), "effort")

    assert ~w(low medium high xhigh max ultrathink) ==
             choices(listed_model(context, "opus"), "effort")

    assert descriptor(listed_model(context, "opus"), "ultracode")
    assert descriptor(listed_model(context, "opus"), "fastMode")
    # The CLI's `opus` alias resolves to Opus 5.5, whose 1M window is fixed.
    refute descriptor(listed_model(context, "opus"), "contextWindow")
    assert descriptor(listed_model(context, "claude-sonnet-4-6"), "contextWindow")
    context
  end

  step "a listed model the manifest does not know offers only Claude Code's reasoning levels",
       context do
    model = listed_model(context, "claude-nova-1")
    assert ~w(low medium high xhigh max) == choices(model, "effort")
    assert [%{"id" => "effort"}] = model["capabilities"]["optionDescriptors"]
    context
  end

  step "the installed Claude lists a model the manifest gates on a newer version", context do
    context = World.fake_providers(context)
    System.put_env("FAKE_CLAUDE_MODELS", JSON.encode!(@listed))
    min = Enum.find(claude_manifest()["models"], &(&1["slug"] == "claude-opus-5-5"))
    assert Version.compare("2.1.0", min["adapter"]["claudeCode"]["minVersion"]) == :lt
    :ok = HalC2.Claude.Provider.load()
    Map.put(context, :gated, "claude-opus-5-5")
  end

  step "the user sends a message to Claude on that model", context do
    context =
      World.launch_on(context, @thread, "claudeAgent", "hello", %{"model" => context.gated})

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "Claude answers it on that model", context do
    # The turn's start, after the one that read the model list.
    argv = List.last(for %{"argv" => argv} <- World.provider_log(context, "claude"), do: argv)
    assert Enum.any?(pairs(argv), &match?(["--model", "claude-opus-5-5" <> _], &1))
    assert "--strict-mcp-config" not in argv
    context
  end

  step "the installed Claude is older than a model requires", context do
    {providers, context} = World.provider_list(context)
    version = claude(providers)["version"]

    gated =
      Enum.find(claude_manifest()["models"], fn m ->
        min = get_in(m, ["adapter", "claudeCode", "minVersion"])
        min && Version.compare(version, min) == :lt
      end)

    assert gated, "the fake Claude (#{version}) is new enough for every manifest model"
    Map.put(context, :gated, gated["slug"])
  end

  # The picker leaves the model out; a thread already on it (or a default naming it)
  # still picks it.
  # Pi's feature has a step of the same words, for the model its fake offers.
  step "the user picks that model", context do
    if Path.basename(context[:feature_file] || "") == "pi.feature" do
      HalC2.Steps.Providers.PiRest.pick_model(context)
    else
      context =
        World.launch_on(context, @thread, "claudeAgent", "hello", %{"model" => context.gated})

      World.await_runs(context, @thread, ["failed"])
      context
    end
  end

  step "the user is told which Claude version the model needs", context do
    model = Enum.find(claude_manifest()["models"], &(&1["slug"] == context.gated))
    min = get_in(model, ["adapter", "claudeCode", "minVersion"])

    assert [%{"lastError" => error}] =
             StreamState.list(World.stream(context, @thread), "provider-session")

    assert error ==
             "Claude Code v2.1.0 is too old for #{model["name"]}. Upgrade to v#{min} or newer to access it."

    # Claude was never started for the turn.
    refute Enum.any?(World.provider_log(context, "claude"), &Map.has_key?(&1, "in"))
    context
  end

  step "that model is not offered", context do
    refute Enum.any?(context.models, &(&1["slug"] == context.gated))
    context
  end

  step "the installed Claude can run every model in the manifest", context do
    World.fake_providers(context, claude_version: "999.0.0")
  end

  step ~r/^the user opens the options for a Claude model that supports (?<option>.+)$/,
       %{args: [option]} = context do
    {providers, context} = World.provider_list(context)
    id = @options[option]
    model = Enum.find(claude(providers)["models"], &descriptor(&1, id))
    assert model, "no Claude model offers #{option}"
    # Its choices are checked by the Codex steps' "the user can choose".
    Map.put(context, :option_descriptor, descriptor(model, id))
  end

  step ~r/^the user sends a message to Claude on a model with (?<option>.+) set to "(?<value>[^"]+)"$/,
       %{args: [option, value]} = context do
    id = @options[option]
    {providers, context} = World.provider_list(context)

    model =
      Enum.find(claude(providers)["models"], fn model ->
        case descriptor(model, id) do
          %{"type" => "boolean"} -> value in ["on", "off"]
          %{"options" => options} -> Enum.any?(options, &(&1["id"] == value))
          nil -> false
        end
      end)

    assert model, "no Claude model offers #{option} #{value}"
    value = Map.get(%{"on" => true, "off" => false}, value, value)

    selection = %{
      "instanceId" => "claudeAgent",
      "model" => model["slug"],
      "options" => [%{"id" => id, "value" => value}]
    }

    context =
      World.launch_on(context, @thread, "claudeAgent", "hello", %{"modelSelection" => selection})

    World.await_runs(context, @thread, ["completed"])
    assert [argv] = for(%{"argv" => argv} <- World.provider_log(context, "claude"), do: argv)
    Map.merge(context, %{argv: argv, model: model["slug"]})
  end

  step "a Claude thread uses a model that is not in HAL-C2's model list", context do
    context |> World.fake_providers() |> Map.put(:model, "claude-unlisted-9")
  end

  step "the user chooses {string} effort and sends a message", %{args: [effort]} = context do
    selection = %{
      "instanceId" => "claudeAgent",
      "model" => context.model,
      "options" => [%{"id" => "effort", "value" => effort}]
    }

    context =
      World.launch_on(context, @thread, "claudeAgent", "hello", %{"modelSelection" => selection})

    World.await_runs(context, @thread, ["completed"])
    assert [argv] = for(%{"argv" => argv} <- World.provider_log(context, "claude"), do: argv)
    Map.put(context, :argv, argv)
  end

  step "Claude runs the turn with {string} effort", %{args: [effort]} = context do
    assert ["--model", context.model] in pairs(context.argv)
    assert ["--effort", effort] in pairs(context.argv)
    context
  end

  step "Claude is started with the effort {string}", %{args: [effort]} = context do
    assert ["--effort", effort] in pairs(context.argv)
    context
  end

  step ~r/^Claude is started with the effort "(?<effort>[^"]+)" and the setting "(?<key>[^"]+)" (?<value>on|off)$/,
       %{args: [effort, key, value]} = context do
    assert ["--effort", effort] in pairs(context.argv)
    assert settings(context)[key] == (value == "on")
    context
  end

  step "Claude is started with no effort, and the message asks it to ultrathink", context do
    refute "--effort" in context.argv

    assert ["Ultrathink:\nhello"] =
             for(
               %{"in" => %{"type" => "user", "message" => %{"content" => text}}} <-
                 World.provider_log(context, "claude"),
               do: text
             )

    context
  end

  step ~r/^Claude is started with the setting "(?<key>[^"]+)" (?<value>on|off)$/,
       %{args: [key, value]} = context do
    assert settings(context)[key] == (value == "on")
    context
  end

  step "Claude is started with a model id ending in {string}", %{args: [suffix]} = context do
    assert ["--model", context.model <> suffix] in pairs(context.argv)
    context
  end

  step "the Claude CLI is signed in with a subscription", context do
    # The fake reports me@example.com on a Max subscription when it starts.
    World.fake_providers(context)
  end

  step "Claude's usage has been checked", context do
    Mc.ensure(HalC2.ProviderUsageLimits)
    :ok = HalC2.ProviderUsageLimits.refresh(["claudeAgent"])
    # The account arrives as a cast the probe sent; this call lands after it.
    :sys.get_state(HalC2.ProviderUsageLimits)
    {providers, context} = World.provider_list(context)
    Map.put(context, :providers, providers)
  end

  step "Claude shows the account's email and plan", context do
    assert %{"email" => "me@example.com", "type" => "max", "label" => label} =
             claude(context.providers)["auth"]

    assert label =~ "Max"
    context
  end

  # --- a status check that fails (#1372) ------------------------------------------------

  step "Claude showed the account's email and its commands", context do
    World.put_os_env("FAKE_CLAUDE_COMMANDS", ~s(["review-pr"]))
    World.put_os_env("FAKE_CLAUDE_EXIT_AT_START", nil)
    # New enough for every model, so the entry has nothing else to say.
    context = World.fake_providers(context, claude_version: "2.1.400")
    claude_account(context, "personal", "org-a")
    context = context |> check_claude() |> shows_last_known()
    refute claude(context.providers)["message"]
    Map.put(context, :checked_at, claude_limits_at())
  end

  step("the next check of Claude's status fails", context, do: fail_claude_check(context))

  step "Claude still shows that account and those commands", context do
    entry = context |> shows_last_known() |> Map.fetch!(:providers) |> claude()
    # As last known: from the check before, not as one that just went well.
    assert entry["status"] == "ready"
    assert entry["message"] =~ "Claude's last status check failed."
    assert entry["checkedAt"] == context.checked_at
    context
  end

  step "the following refresh checks Claude again", context do
    before = claude_checks(context)
    context = context |> check_claude() |> shows_last_known()
    assert claude_checks(context) > before
    refute claude(context.providers)["message"]
    context
  end

  step "a change of that Claude's home folder, sign-in settings or configured organization drops the old account and shows the failure",
       context do
    home = System.get_env("CLAUDE_CONFIG_DIR")

    for change <- [
          fn -> claude_account(context, "work", "org-a") end,
          fn -> World.put_os_env("ANTHROPIC_API_KEY", "sk-ant-other") end,
          fn -> claude_account(context, "personal", "org-b") end
        ] do
      change.()
      entry = context |> fail_claude_check() |> Map.fetch!(:providers) |> claude()
      assert %{"status" => "unknown"} = auth = entry["auth"]
      refute Map.has_key?(auth, "email")
      assert entry["status"] == "warning"
      assert entry["message"] == "Claude Agent CLI failed while checking account status."
      refute "review-pr" in Enum.map(entry["slashCommands"], & &1["name"])

      # As it was, for the next change.
      World.put_os_env("ANTHROPIC_API_KEY", nil)
      World.put_os_env("CLAUDE_CONFIG_DIR", home)
      claude_account(context, "personal", "org-a")
      context |> check_claude() |> shows_last_known()
    end

    context
  end

  # A Claude folder of the scenario's own signed in as `who`, of `organization`.
  defp claude_account(context, who, organization) do
    folder = Path.join(context.mc.home, "claude-#{who}")
    File.mkdir_p!(folder)
    account = %{"emailAddress" => "#{who}@example.com", "organizationUuid" => organization}
    File.write!(Path.join(folder, ".claude.json"), JSON.encode!(%{"oauthAccount" => account}))
    World.put_os_env("CLAUDE_CONFIG_DIR", folder)
    context
  end

  defp check_claude(context) do
    Mc.ensure(HalC2.ProviderUsageLimits)
    :ok = HalC2.ProviderUsageLimits.refresh(["claudeAgent"])
    # What the check tells arrives as casts; this call lands after them.
    :sys.get_state(HalC2.ProviderUsageLimits)
    {providers, context} = World.provider_list(context)
    Map.put(context, :providers, providers)
  end

  defp fail_claude_check(context) do
    World.put_os_env("FAKE_CLAUDE_EXIT_AT_START", "could not check the account")
    context = check_claude(context)
    World.put_os_env("FAKE_CLAUDE_EXIT_AT_START", nil)
    context
  end

  defp shows_last_known(context) do
    entry = claude(context.providers)
    assert %{"email" => "personal@example.com"} = entry["auth"]
    assert "review-pr" in Enum.map(entry["slashCommands"], & &1["name"])
    context
  end

  defp claude_limits_at, do: HalC2.ProviderUsageLimits.get("claudeAgent")["checkedAt"]

  # How many times Claude was asked who is signed in.
  defp claude_checks(context) do
    context.fakes.logs["claude"]
    |> File.stream!()
    |> Enum.count(
      &match?(%{"in" => %{"request" => %{"subtype" => "initialize"}}}, JSON.decode!(&1))
    )
  end

  # --- plan names, sign-in state, custom endpoints ------------------------------------

  step "the Claude CLI is signed in with the {string} subscription",
       %{args: [subscription]} = context do
    World.put_os_env("FAKE_CLAUDE_SUBSCRIPTION", subscription)
    World.fake_providers(context)
  end

  step "Claude shows the plan as {string}", %{args: [plan]} = context do
    assert %{"label" => ^plan} = claude(context.providers)["auth"]
    context
  end

  # No key or token anywhere Claude would read one, and `claude auth status`
  # itself says nobody is signed in.
  defp signed_out(context) do
    World.put_os_env("ANTHROPIC_API_KEY", nil)
    World.put_os_env("ANTHROPIC_AUTH_TOKEN", nil)
    World.put_os_env("ANTHROPIC_BASE_URL", nil)
    World.put_os_env("FAKE_CLAUDE_AUTH_STATUS", ~s({"loggedIn":false,"authMethod":"none"}))
    World.reset_provider_caches()
    context
  end

  step "the Claude CLI on the MC reports no account, no API key and no token", context do
    context |> World.fake_providers() |> signed_out()
  end

  step "the Claude CLI is not signed in", context do
    context |> World.fake_providers() |> signed_out()
  end

  step "the Claude CLI on the MC uses an API key", context do
    World.put_os_env("ANTHROPIC_API_KEY", "sk-ant-test")
    context |> World.fake_providers() |> Map.put(:auth_checked, true)
  end

  step "the Claude CLI on the MC runs through Bedrock or Vertex", context do
    World.put_os_env("CLAUDE_CODE_USE_BEDROCK", "1")
    World.fake_providers(context)
  end

  step "the Claude CLI on the MC is too old to report its account", context do
    World.put_os_env("FAKE_CLAUDE_AUTH_STATUS", "unknown")
    World.fake_providers(context, claude_version: "1.0.44")
  end

  step "the user looks at Claude in the provider settings", context do
    {providers, context} = World.provider_list(context)
    Map.put(context, :providers, providers)
  end

  # The sign-in read lands in the background and re-announces the providers;
  # wait for the announcement that carries `status`, and keep its list.
  defp await_claude_auth(context, status, instance \\ "claudeAgent") do
    if get_in(claude(context[:providers] || [], instance), ["auth", "status"]) == status do
      context
    else
      id = System.unique_integer([:positive])
      # A connection of its own: the default one already holds a config
      # subscription, and a second on it gets no first frame.
      name = "claude-auth-#{id}"

      client =
        Mc.sub(World.client(context, name), id, %{
          "type" => "config",
          "mc" => Atom.to_string(node())
        })

      # The first frame is the whole config; re-announcements carry only the
      # providers (`config.providers`).
      providers_of = fn
        %{"t" => "config", "config" => %{"providers" => providers}} -> providers
        %{"t" => "config.providers", "providers" => providers} -> providers
        _ -> nil
      end

      settled = fn frame ->
        frame["id"] == id and
          get_in(claude(providers_of.(frame) || [], instance), ["auth", "status"]) == status
      end

      {frame, client} = Mc.await(client, settled, 10_000)

      context
      |> World.put_client(name, client)
      |> Map.put(:providers, providers_of.(frame))
    end
  end

  step "Claude is shown as not signed in, with {string} as the fix",
       %{args: [fix]} = context do
    context = await_claude_auth(context, "unauthenticated")
    assert %{"status" => "unauthenticated"} = claude(context.providers)["auth"]
    assert claude(context.providers)["message"] =~ fix
    context
  end

  step "Claude is shown as signed in", context do
    context = await_claude_auth(context, "authenticated")
    assert %{"status" => "authenticated"} = claude(context.providers)["auth"]
    assert claude(context.providers)["status"] == "ready"
    context
  end

  step "the user signs in with Claude and refreshes the providers", context do
    World.put_os_env("FAKE_CLAUDE_AUTH_STATUS", ~s({"loggedIn":true,"authMethod":"claude.ai"}))

    {result, context} =
      World.call!(context, "server.refreshProviders", %{"instanceId" => "claudeAgent"})

    Map.put(context, :providers, result["providers"])
  end

  step "the user is told to update Claude Code to use that model", context do
    {providers, context} = World.provider_list(context)
    {min, model} = lowest_gated(claude(providers)["version"])
    assert claude(providers)["message"] =~ "is too old for #{model["name"]}"
    assert claude(providers)["message"] =~ "Upgrade to v#{min} or newer"
    Map.put(context, :providers, providers)
  end

  step "the sign-in hint is still shown", context do
    context = await_claude_auth(context, "unauthenticated")
    assert %{"status" => "unauthenticated"} = claude(context.providers)["auth"]
    assert claude(context.providers)["message"] =~ "claude auth login"
    context
  end

  # The built-in instance's own variables, as Settings > Providers writes them.
  defp instance_env(context, vars) do
    write_settings(context, fn settings ->
      put_in(settings, [Access.key("providerInstances", %{}), "claudeAgent"], %{
        "driver" => "claudeAgent",
        "enabled" => true,
        "environment" =>
          Enum.map(vars, fn {name, value} ->
            %{"name" => name, "value" => value, "sensitive" => true}
          end)
      })
    end)
  end

  step "a Claude instance whose environment sets a custom ANTHROPIC_BASE_URL and key",
       context do
    context
    |> World.fake_providers()
    |> instance_env(%{
      "ANTHROPIC_BASE_URL" => "https://router.test/api",
      "ANTHROPIC_API_KEY" => "[REDACTED]"
    })
  end

  # The provider entries the MC serves, read in-process: a check whose version
  # probe takes 15 seconds outlasts a socket frame's wait.
  step "the MC checks Claude", context do
    Map.put(context, :providers, HalC2.Environment.providers())
  end

  step "Claude is reported ready", context do
    assert %{"status" => "ready", "auth" => %{"status" => "authenticated"}} =
             claude(context.providers)

    context
  end

  step "the user is not asked to sign in", context do
    refute (claude(context.providers)["message"] || "") =~ "claude auth login"
    context
  end

  step "Claude's settings file sets ANTHROPIC_BASE_URL and ANTHROPIC_AUTH_TOKEN in its env",
       context do
    context = World.fake_providers(context)
    config = Mc.tmp_dir(context.mc, "claude-proxy")

    File.write!(
      Path.join(config, "settings.json"),
      JSON.encode!(%{
        "env" => %{
          "ANTHROPIC_BASE_URL" => "https://proxy.test",
          "ANTHROPIC_AUTH_TOKEN" => "[REDACTED]"
        }
      })
    )

    # The proxy login is what `initialize` reports: an auth token, no subscription.
    World.put_os_env("CLAUDE_CONFIG_DIR", config)
    World.put_os_env("FAKE_CLAUDE_TOKEN_SOURCE", "ANTHROPIC_AUTH_TOKEN")
    World.reset_provider_caches()
    Mc.ensure(HalC2.ProviderUsageLimits)
    :ok = HalC2.ProviderUsageLimits.refresh(["claudeAgent"])
    :sys.get_state(HalC2.ProviderUsageLimits)
    context
  end

  # Claude Code asks the gateway once it has answered, and lists what it was told from its
  # next start on; the FIFO reads "saved" once it has the answer.
  step "Claude Code runs through a gateway with model discovery on, set in Claude's settings",
       context do
    context = World.fake_providers(context)
    config = Mc.tmp_dir(context.mc, "claude-gateway")
    fifo = Path.join(config, "gateway")
    {_, 0} = System.cmd("mkfifo", [fifo])

    File.write!(
      Path.join(config, "settings.json"),
      JSON.encode!(%{
        "env" => %{
          "ANTHROPIC_BASE_URL" => "https://gateway.test",
          "ANTHROPIC_AUTH_TOKEN" => "[REDACTED]",
          "CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY" => "1"
        }
      })
    )

    effort = &%{"supportsEffort" => true, "supportedEffortLevels" => &1}

    own = [
      Map.merge(effort.(~w(low medium high)), %{
        "value" => "default",
        "displayName" => "Default (recommended)",
        "resolvedModel" => "claude-relay-1",
        "supportsFastMode" => true
      })
    ]

    gateway = [
      Map.merge(effort.(~w(low medium high)), %{
        "value" => "claude-relay-1",
        "displayName" => "Relay 1",
        "supportsFastMode" => true
      }),
      Map.merge(effort.(~w(low max)), %{"value" => "claude-relay-2", "displayName" => "Relay 2"})
    ]

    World.put_os_env("CLAUDE_CONFIG_DIR", config)
    World.put_os_env("FAKE_CLAUDE_MODELS", JSON.encode!(own))
    World.put_os_env("FAKE_CLAUDE_GATEWAY_MODELS", JSON.encode!(gateway))
    World.put_os_env("FAKE_CLAUDE_GATEWAY_FIFO", fifo)
    World.reset_provider_caches()
    Map.put(context, :gateway, %{config: config, fifo: fifo, rows: gateway})
  end

  step "Claude Code has never fetched the gateway's models", context do
    refute File.exists?(Path.join(context.gateway.config, "cache"))
    context
  end

  step "the MC checks Claude and then checks it again", %{gateway: gateway} = context do
    seconds = to_string(div(HalC2.Test.Wait.ms(), 1000))
    saved = Task.async(fn -> System.cmd("timeout", [seconds, "head", "-c5", gateway.fifo]) end)

    first = refreshed_claude_models()
    refute Enum.any?(first, &(&1["name"] in ["Relay 1", "Relay 2"]))
    assert {"saved", 0} = Task.await(saved, :infinity)

    # The second check asks the gateway again; nothing reads what that one is told.
    World.put_os_env("FAKE_CLAUDE_GATEWAY_FIFO", nil)
    Map.put(context, :claude_models, refreshed_claude_models())
  end

  step "the gateway's models the manifest does not know are offered as ordinary models",
       context do
    for %{"value" => slug, "displayName" => name} <- context.gateway.rows do
      assert [%{"slug" => ^slug, "isCustom" => false, "isLegacy" => false}] =
               Enum.filter(context.claude_models, &(&1["name"] == name))
    end

    context
  end

  step "each offers the effort levels Claude Code reports for it, with {string} first and no fast mode",
       %{args: [first]} = context do
    for %{"value" => slug, "supportedEffortLevels" => levels} <- context.gateway.rows do
      model = Enum.find(context.claude_models, &(&1["slug"] == slug))
      # Effort is all it offers, so no fast mode either.
      assert [%{"id" => "effort", "options" => [default | rest]}] =
               model["capabilities"]["optionDescriptors"]

      assert %{"label" => ^first, "isDefault" => true} = default
      assert Enum.map(rest, & &1["id"]) == levels
      refute Enum.any?(rest, & &1["isDefault"])
    end

    context
  end

  step "Claude Code's {string} pointer is not offered as a model", %{args: [pointer]} = context do
    refute Enum.any?(context.claude_models, &(&1["slug"] == pointer))
    # What it points at is the default instead.
    assert [%{"slug" => "claude-relay-1"}] = Enum.filter(context.claude_models, & &1["isDefault"])
    context
  end

  # As Settings' refresh of the providers asks.
  defp refreshed_claude_models do
    {:ok, %{"providers" => providers}} =
      HalC2.Environment.refresh_providers(%{
        "instanceId" => "claudeAgent",
        "refreshModels" => true
      })

    claude(providers)["models"]
  end

  # --- what a session's MCP servers leave running --------------------------------------

  # Each wrapper starts a child and says so. The child holds a FIFO open, so its end is
  # read as the FIFO's. One session is closed, another's thread deleted, a third stays,
  # and the user runs the same server beside HAL-C2.
  step "a Claude session runs a plugin MCP server through a wrapper that starts a child process",
       context do
    context = context |> World.fake_providers() |> World.create_project("Demo")
    dir = Mc.tmp_dir(context.mc, "plugin-server")
    wrapper = Path.join(dir, "server.sh")

    File.write!(wrapper, """
    sleep 300 3>"$1" </dev/null >/dev/null 2>&1 &
    echo $! >"$1.pid"
    echo ready
    exec cat >/dev/null
    """)

    names = ~w(closed deleted kept users)
    children = Map.new(names, &{&1, plugin_child(dir, &1)})

    context =
      Enum.reduce(~w(closed deleted kept), context, fn name, context ->
        context =
          context
          |> World.create_thread(name, "Demo", %{
            "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "claude-sonnet-4-6"}
          })
          |> World.dispatch_message(
            name,
            "start plugin server sh #{wrapper} #{children[name].fifo}"
          )

        assert {:ok, _} = context.reply
        World.await_runs(context, name, ["completed"])
        context
      end)

    port =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :binary,
        args: [wrapper, children["users"].fifo]
      ])

    assert_receive {^port, {:data, "ready" <> _}}, HalC2.Test.Wait.ms()

    children =
      Map.new(children, fn {name, child} ->
        pid = (child.fifo <> ".pid") |> File.read!() |> String.trim() |> String.to_integer()
        refute Orphans.gone?(pid)
        {name, Map.put(child, :pid, pid)}
      end)

    # The pids are this test's own, taken as they started.
    ExUnit.Callbacks.on_exit(fn ->
      for {_, %{pid: pid}} <- children,
          not Orphans.gone?(pid),
          do: System.cmd("kill", ["-KILL", to_string(pid)], stderr_to_stdout: true)
    end)

    Map.put(context, :plugin_children, children)
  end

  step "the session is closed or its thread is deleted", context do
    id = World.thread_id(context, "closed")

    closed =
      World.command(context, %{
        "type" => "provider-session.detach",
        "threadId" => id,
        "providerSessionId" => "provider-session:claudeAgent:#{id}"
      })

    assert {:ok, _} = closed.reply

    deleted =
      World.command(closed, %{
        "type" => "thread.delete",
        "threadId" => World.thread_id(context, "deleted")
      })

    assert {:ok, _} = deleted.reply
    deleted
  end

  step "the MCP server's child process stops too", %{plugin_children: children} = context do
    for name <- ~w(closed deleted) do
      assert Task.await(children[name].ended, :infinity) == {"", 0},
             "the child of the #{name} session's server still runs"

      assert Orphans.gone?(children[name].pid)
    end

    # Another session's server and the user's own are none of theirs.
    for name <- ~w(kept users), do: refute(Orphans.gone?(children[name].pid), name)
    context
  end

  # The FIFO a plugin server's child holds open, and the task that ends as the child does.
  defp plugin_child(dir, name) do
    fifo = Path.join(dir, name)
    {_, 0} = System.cmd("mkfifo", [fifo])
    # The child has the scenario's turns to start in, and then its time to end.
    seconds = to_string(div(3 * HalC2.Test.Wait.ms(), 1000))
    %{fifo: fifo, ended: Task.async(fn -> System.cmd("timeout", [seconds, "cat", fifo]) end)}
  end

  step "the MC's own environment sets neither", context do
    World.put_os_env("ANTHROPIC_BASE_URL", nil)
    World.put_os_env("ANTHROPIC_AUTH_TOKEN", nil)
    context
  end

  step "Claude is reported ready with {string}", %{args: [label]} = context do
    assert %{"status" => "ready", "auth" => %{"status" => "authenticated", "label" => ^label}} =
             claude(context.providers)

    context
  end

  step "the Claude account has a monthly spending limit, 40 percent used", context do
    World.put_os_env("FAKE_CLAUDE_MONTHLY", "40")
    World.fake_providers(context)
  end

  step "Claude shows a monthly window at 40 percent with its reset date", context do
    {providers, context} = World.provider_list(context)
    windows = claude(providers)["usageLimits"]["windows"]

    assert %{"kind" => "monthly", "usedPercent" => 40.0, "resetsAt" => resets} =
             Enum.find(windows, &(&1["kind"] == "monthly"))

    assert resets =~ "2026-10-01"
    context
  end

  # The first `--version` takes the 15 seconds; the deadline is what is under
  # test, so later probes of the same check answer at once.
  step "Claude takes 15 seconds to report its version", context do
    context = World.fake_providers(context)
    marker = Path.join(Mc.tmp_dir(context.mc, "slow-version"), "reported")

    claude_script(
      context,
      "claude",
      """
      #!/bin/sh
      if [ "$1" = "--version" ]; then
        if [ ! -e #{sh(marker)} ]; then touch #{sh(marker)}; sleep 15; fi
        echo "2.1.0 (Claude Code)"; exit 0
      fi
      exec python3 -u #{sh(Path.expand("../../support/fake_claude.py", __DIR__))} "$@"
      """
    )
  end

  step "Claude is not reported as failing to run", context do
    assert %{"status" => "ready", "version" => "2.1.0"} = claude(context.providers)
    context
  end

  # --- turns ---------------------------------------------------------------------------

  step "the user sends a message to Claude", context do
    fields =
      case context[:model_selection] do
        nil -> %{}
        selection -> %{"modelSelection" => selection}
      end

    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "hello", fields)

    # A signed-out CLI fails the turn; the steps after this one say which it should be.
    World.await_value(context, @thread, fn state ->
      match?([%{"status" => s}] when s in ["completed", "failed"], StreamState.list(state, "run"))
    end)

    context
  end

  step "a Claude thread has answered on {string}", %{args: [model]} = context do
    # `providers/1` logs each start of the fake CLI (`claude_starts/1`).
    context =
      context
      |> World.providers()
      |> World.launch_on(@thread, "claudeAgent", "hello", %{"model" => model})

    World.await_runs(context, @thread, ["completed"])
    context
  end

  # The fake answers "what model are you?" with the model its session runs now.
  step "the user sends the next message on {string}", %{args: [model]} = context do
    selection = %{"instanceId" => "claudeAgent", "model" => model}

    context =
      World.send_turn(context, @thread, "what model are you?", %{"modelSelection" => selection})

    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  step "Claude answers it on {string}", %{args: [model]} = context do
    # The model's default context window may add a suffix, such as "[1m]".
    assert Enum.any?(World.replies(context, @thread), &(&1 =~ "I am " <> model))
    context
  end

  step "the conversation continues in the same Claude process", context do
    assert [_] = World.claude_starts(context)
    context
  end

  # Upstream #34498. The user picks another Claude model as Claude finishes its turn: the
  # fake ends the turn as the change arrives, then confirms the change, as Claude Code
  # does, with a replayed "Set model to" frame that comes after the turn's result.
  step "Claude confirmed a model change and has no background work", context do
    high = [%{"id" => "effort", "value" => "high"}]

    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "finish as the model changes", %{
        "model" => "claude-opus-4-6",
        "modelSelection" => %{
          "instanceId" => "claudeAgent",
          "model" => "claude-opus-4-6",
          "options" => high
        }
      })

    World.await_provider_log(context, "claude", &match?(%{"in" => %{"type" => "user"}}, &1))
    # The runtime takes the change live (`select/3` waits for that), and the fake sent
    # the result and the confirmation before its answer; a second look at the runtime
    # finds both handled.
    context = select(context, "claude-sonnet-5", high)
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    state = :sys.get_state(runtime)

    assert Enum.any?(flag_changes(context), &(&1["model"] == "claude-sonnet-5[1m]"))
    assert state.turn == nil
    refute Enum.any?(state.work, fn {_, work} -> work.background end)
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the user sends the next message to another provider", context do
    World.send_turn(context, @thread, "hello from codex", %{
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
    })
  end

  # The confirmation started no run of its own: Codex takes the thread at once, and no
  # Claude run is left for the user to stop first.
  step "the new provider starts without requiring a force stop", context do
    state = World.await_idle(context, @thread)

    assert [
             %{"status" => "completed"},
             %{"status" => "completed", "providerInstanceId" => "codex"}
           ] =
             state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])

    assert "Hello from codex" in World.replies(context, @thread)
    context
  end

  # --- composer ------------------------------------------------------------------------

  step "Claude reports the skill {string} and the command {string}",
       %{args: [skill, command]} = context do
    context = World.fake_providers(context)
    # Claude Code lists skills among the slash commands its initialize reply names.
    System.put_env(
      "FAKE_CLAUDE_COMMANDS",
      JSON.encode!([skill, String.trim_leading(command, "/")])
    )

    ExUnit.Callbacks.on_exit(fn -> System.delete_env("FAKE_CLAUDE_COMMANDS") end)
    Mc.ensure(HalC2.ProviderUsageLimits)
    :ok = HalC2.ProviderUsageLimits.refresh(["claudeAgent"])
    :sys.get_state(HalC2.ProviderUsageLimits)
    Map.put(context, :composer_instance, "claudeAgent")
  end

  step ~r/^the user types a slash in (?:the composer|a (?<provider>Codex) thread)$/,
       %{args: args} = context do
    instance = if args == ["Codex"], do: "codex", else: context.composer_instance
    {providers, context} = World.provider_list(World.fake_providers(context))

    Map.put(
      context,
      :slash_commands,
      Enum.find(providers, &(&1["instanceId"] == instance))["slashCommands"]
    )
  end

  step ~r/^"(?<a>[^"]+)" and "(?<b>[^"]+)" are offered$/, %{args: names} = context do
    offered = Enum.map(context.slash_commands, & &1["name"])
    for name <- names, do: assert(String.trim_leading(name, "/") in offered)
    context
  end

  step "the Claude CLI on the MC is not signed in", context do
    System.put_env("FAKE_CLAUDE_SIGNED_OUT", "1")
    ExUnit.Callbacks.on_exit(fn -> System.delete_env("FAKE_CLAUDE_SIGNED_OUT") end)
    context
  end

  step "the turn fails saying to run the Claude sign-in command on that machine", context do
    state = World.await_runs(context, @thread, ["failed"])
    [session] = StreamState.list(state, "provider-session")
    assert session["lastError"] =~ "run `claude auth login` on this environment's machine"
    context
  end

  step "the answer appears as it is written", context do
    message =
      Enum.find(
        StreamState.list(World.stream(context, @thread), "message"),
        &(&1["role"] == "assistant")
      )

    assert %{"text" => "Hello from claude", "streaming" => false} = message

    # The message is shown streaming, empty, before any of its text is written.
    patches =
      for e <- World.stream_events(context, @thread), e.entity == message["id"], do: e.patch

    assert [created | later] = patches
    assert %{"s" => %{"streaming" => true, "text" => ""}} = created
    assert Enum.any?(later, &match?(%{"a" => %{"text" => _}}, &1))
    context
  end

  step "Claude's thinking is shown separately", context do
    items = StreamState.list(World.stream(context, @thread), "turn-item")
    assert Enum.any?(items, &(&1["type"] == "reasoning" and &1["text"] == "Let me look."))
    refute Enum.any?(items, &(&1["type"] == "assistant_message" and &1["text"] =~ "Let me look."))
    context
  end

  step ~r/^Claude uses the (?<tool>\w+) tool$/, %{args: [tool]} = context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "use #{tool}")

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step ~r/^the timeline shows a (?<kind>file change|command|web) step$/,
       %{args: [kind]} = context do
    type =
      %{"file change" => "file_change", "command" => "command_execution", "web" => "web_search"}[
        kind
      ]

    items = StreamState.list(World.stream(context, @thread), "turn-item")
    assert Enum.any?(items, &(&1["type"] == type and &1["status"] == "completed")), inspect(items)
    context
  end

  step "a Claude turn is running", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "wait for me")

    World.await_running(context, @thread)
    World.await_provider_log(context, "claude", &(get_in(&1, ["in", "type"]) == "user"))
    context
  end

  step "Claude receives the message during the running turn", context do
    World.await_provider_log(context, "claude", &(get_in(&1, ["in", "priority"]) == "now"))
    state = World.await_runs(context, @thread, ["completed"])

    assert Enum.any?(
             StreamState.list(state, "message"),
             &(&1["role"] == "assistant" and &1["text"] =~ "steered: ")
           )

    context
  end

  step "a Claude turn has finished", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "claudeAgent", "hello")

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "Claude answers a finished background task by itself", context do
    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-wake",
        "content" => [%{"type" => "text", "text" => "The build passed"}]
      }
    })

    context
  end

  step "the thread shows a running run that Claude started, with Claude's answer", context do
    World.await_value(context, @thread, fn state ->
      runs = state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])
      messages = StreamState.get(state, "message")

      match?([%{"status" => "completed"}, %{"status" => "running"}], runs) and
        messages[List.last(runs)["userMessageId"]]["creationSource"] == "provider" and
        Enum.any?(
          Map.values(messages),
          &(&1["runId"] == List.last(runs)["id"] and &1["text"] == "The build passed")
        )
    end)

    context
  end

  step "the timeline shows that run began with Claude's background work, not a message someone sent",
       context do
    state = World.stream(context, @thread)
    run = state |> StreamState.list("run") |> Enum.max_by(& &1["ordinal"])
    run_id = run["id"]

    assert %{
             "type" => "notification",
             "runId" => ^run_id,
             "source" => %{"kind" => "background_task"},
             "outcome" => "updated",
             "summary" => "Background activity updated"
           } =
             item = StreamState.get(state, "turn-item")["turn-item:user:#{run["userMessageId"]}"]

    refute Map.has_key?(item, "text")

    assert [] ==
             for(
               %{"type" => "user_message", "createdBy" => "agent"} = item <-
                 StreamState.list(state, "turn-item"),
               do: item
             )

    context
  end

  step "Claude finishes that work", context do
    claude_says(context, %{"type" => "result", "subtype" => "success"})
    context
  end

  step "that run completes and the user's run stays completed", context do
    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  # The fake's "in the background" turn starts a subagent with the Agent tool (tool use
  # agent-1, task task-agent-1); the task then says what it does and ends.
  step "Claude starts a subagent", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "survey in the background")

    World.await_runs(context, @thread, ["completed"])
    task = %{"type" => "system", "task_id" => "task-agent-1", "tool_use_id" => "agent-1"}

    claude_says(
      context,
      Map.merge(task, %{"subtype" => "task_progress", "summary" => "Reading lib"})
    )

    claude_says(
      context,
      Map.merge(task, %{
        "subtype" => "task_notification",
        "status" => "completed",
        "summary" => "lib has three modules"
      })
    )

    Map.merge(context, %{
      thread: @thread,
      subagent_prompt: "List what is in the repo",
      subagent_answer: "lib has three modules"
    })
  end

  step "Claude starts a monitor in the thread", context do
    # The MC's services run from the start, as they do in the MC: one first started by
    # the next message (`World.send_turn/3`) would change that turn's launch, and the
    # new process would end the monitor.
    context =
      context
      |> World.fake_providers()
      |> World.providers()
      |> World.launch_on(@thread, "claudeAgent", "start a monitor")

    World.await_runs(context, @thread, ["completed"])
    Map.put(context, :thread, @thread)
  end

  # The sidebar row lists background work once the thread's runs have settled
  # (`HalC2.Projection.BackgroundWork`); while a later run is active, the clients' Agents
  # list shows the monitor from its own item, still live under the run that started it.
  step "the thread lists the monitor as background work", context do
    id = World.thread_id(context, @thread)
    state = World.stream(context, @thread)

    active =
      for %{"status" => s} = run <- StreamState.list(state, "run"),
          s in ~w(preparing starting running),
          do: run["id"]

    if active == [] do
      await_monitor(id)
    else
      assert [monitor] =
               for(
                 %{"type" => "dynamic_tool", "toolName" => "Monitor"} = item <-
                   StreamState.list(state, "turn-item"),
                 do: item
               )

      assert monitor["status"] in ~w(pending running waiting)
      refute monitor["runId"] in active
    end

    context
  end

  step "the user sends another message and its turn is running", context do
    # The monitor is background work before the next message lands.
    await_monitor(World.thread_id(context, @thread))

    # On the fakes the first turn started (`send_turn/3` would start the MC's MCP server
    # too, a new launch that ends the monitor with the CLI that runs it).
    context = World.post_message(context, @thread, "wait for me")
    World.await_running(context, @thread)
    context
  end

  # The row lists it as a monitor, named by what Claude says it watches.
  defp await_monitor(thread_id) do
    World.await_row(
      thread_id,
      &match?(
        [%{"taskId" => "mon-1", "taskType" => "monitor", "description" => "Watch the dev log"}],
        &1["runningBackgroundTasks"]
      )
    )
  end

  step "the monitor is not shown as a command", context do
    items = World.entities(context, @thread, "turn-item")
    assert [] = Enum.filter(items, &(&1["type"] == "command_execution"))

    assert [%{"type" => "dynamic_tool", "toolName" => "Monitor", "status" => "running"}] =
             Enum.filter(items, &(get_in(&1, ["nativeItemRef", "nativeId"]) == "mon-1"))

    # It stops being background work when Claude reports it ended.
    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-mon-1",
      "tool_use_id" => "mon-1",
      "status" => "completed",
      "summary" => "Monitor ended"
    })

    World.await_row(World.thread_id(context, @thread), &(&1["runningBackgroundTasks"] == []))
    context
  end

  # --- a foreground fork --------------------------------------------------------------

  # Claude Code's frames for `Agent` with subagent_type "fork" in the foreground: the
  # fork's own stream opens with a placeholder result for its launch call.
  step "Claude starts a fork of itself in the foreground", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "wait while you fork")

    World.await_running(context, @thread)

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-fork",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "fork-1",
            "name" => "Agent",
            "input" => %{
              "description" => "Fork to check the tests",
              "prompt" => "Check the tests",
              "subagent_type" => "fork",
              "run_in_background" => false
            }
          }
        ]
      }
    })

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_started",
      "task_id" => "task-fork-1",
      "tool_use_id" => "fork-1",
      "description" => "Fork to check the tests",
      "subagent_type" => "fork",
      "task_type" => "local_agent",
      "is_backgrounded" => false
    })

    claude_says(context, %{
      "type" => "user",
      "parent_tool_use_id" => "fork-1",
      "message" => %{
        "role" => "user",
        "content" => [
          %{
            "type" => "tool_result",
            "tool_use_id" => "fork-1",
            "content" => "Fork started — that fork is you."
          }
        ]
      }
    })

    flush_runtime(context)
  end

  step "the fork shows as working until it ends", context do
    assert [%{"status" => "running", "result" => nil}] =
             World.entities(context, @thread, "subagent")

    claude_says(context, %{
      "type" => "assistant",
      "parent_tool_use_id" => "fork-1",
      "message" => %{
        "id" => "m-fork-says",
        "content" => [%{"type" => "text", "text" => "FORK-DONE"}]
      }
    })

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-fork-1",
      "tool_use_id" => "fork-1",
      "status" => "completed",
      "summary" => "FORK-DONE"
    })

    claude_says(context, %{
      "type" => "user",
      "message" => %{
        "role" => "user",
        "content" => [
          %{
            "type" => "tool_result",
            "tool_use_id" => "fork-1",
            "content" => "[Subagent hand-back] FORK-DONE"
          }
        ]
      }
    })

    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "its result is what the fork answers, not the note that it started", context do
    assert [%{"status" => "completed", "result" => result} = subagent] =
             World.entities(context, @thread, "subagent")

    assert result =~ "FORK-DONE"
    child = HalC2.Streams.Server.state(HalC2.Streams.ensure(subagent["childThreadId"]))

    refute Enum.any?(
             StreamState.list(child, "turn-item"),
             &(inspect(&1, limit: :infinity) =~ "Fork started")
           )

    context
  end

  # --- a resumed subagent ----------------------------------------------------------------

  # The subagent of the fake's "in the background" turn finished; then the runtime that
  # knew it is gone, as after a restart of the MC, and in the next turn Claude sends
  # the subagent (its task id) another message.
  step "Claude resumed a subagent after the MC restarted", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "survey in the background")

    World.await_runs(context, @thread, ["completed"])
    task = %{"type" => "system", "task_id" => "task-agent-1", "tool_use_id" => "agent-1"}

    claude_says(
      context,
      Map.merge(task, %{
        "subtype" => "task_notification",
        "status" => "completed",
        "summary" => "lib has three modules"
      })
    )

    World.await_value(context, @thread, fn state ->
      Enum.any?(StreamState.list(state, "subagent"), &(&1["status"] == "completed"))
    end)

    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    ref = Process.monitor(runtime)
    Process.exit(runtime, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000

    context = World.post_message(context, @thread, "wait and resume it")
    World.await_running(context, @thread)

    World.await_provider_log(
      context,
      "claude",
      &(get_in(&1, ["in", "message", "content"]) == "wait and resume it")
    )

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-send",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "send-1",
            "name" => "SendMessage",
            "input" => %{"to" => "task-agent-1", "message" => "Also check the tests"}
          }
        ]
      }
    })

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_started",
      "task_id" => "task-agent-1",
      "tool_use_id" => "send-1",
      "description" => "Survey the repo",
      "task_type" => "local_agent",
      "is_backgrounded" => true
    })

    claude_says(context, %{
      "type" => "user",
      "message" => %{
        "role" => "user",
        "content" => [
          %{"type" => "tool_result", "tool_use_id" => "send-1", "content" => "Message delivered"}
        ]
      }
    })

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-agent-1",
      "tool_use_id" => "send-1",
      "status" => "completed",
      "summary" => "The tests pass"
    })

    claude_says(context, %{"type" => "result", "subtype" => "success"})
    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  # A turn the MC never saw start a subagent (Claude's own session started it, say,
  # before the thread came to the MC); the next turn sends that subagent a message.
  step "the MC missed the launch of a Claude subagent", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "hello")

    World.await_runs(context, @thread, ["completed"])
    assert [] = World.entities(context, @thread, "subagent")
    context
  end

  step "Claude resumes that subagent", context do
    context = World.post_message(context, @thread, "wait and resume it")
    World.await_running(context, @thread)

    World.await_provider_log(
      context,
      "claude",
      &(inspect(get_in(&1, ["in", "message", "content"])) =~ "wait and resume it")
    )

    send_to_subagent(context, "send-1", "Also check the tests", "Check the tests")
    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  step "the subagent gets its own child thread", context do
    state = World.stream(context, @thread)
    assert [subagent] = StreamState.list(state, "subagent")
    assert %{"status" => "completed", "result" => "The tests pass"} = subagent
    assert subagent["nativeTaskId"] == "task-agent-7"
    child = HalC2.Streams.Server.state(HalC2.Streams.ensure(subagent["childThreadId"]))
    assert %{"title" => title} = StreamState.get(child, "thread")[subagent["childThreadId"]]
    assert title =~ "Check the tests"

    assert [{"user_message", "Also check the tests"}, {"assistant_message", "The tests pass"}] =
             child
             |> StreamState.list("turn-item")
             |> Enum.sort_by(& &1["ordinal"])
             |> Enum.filter(&(&1["type"] in ["user_message", "assistant_message"]))
             |> Enum.map(&{&1["type"], &1["text"]})

    # The message is the subagent's, not a tool call of the parent's.
    refute Enum.any?(StreamState.list(state, "turn-item"), &(&1["toolName"] == "SendMessage"))
    Map.put(context, :subagent, subagent)
  end

  # Resumed again, under another description: the child thread it has is kept as it is.
  step "an existing child thread keeps its title and model", context do
    child_id = context.subagent["childThreadId"]

    read = fn ->
      HalC2.Streams.Server.state(HalC2.Streams.ensure(child_id))
      |> StreamState.get("thread")
      |> Map.get(child_id)
    end

    before = read.()
    context = World.post_message(context, @thread, "wait and resume it again")
    World.await_running(context, @thread)

    World.await_provider_log(
      context,
      "claude",
      &(inspect(get_in(&1, ["in", "message", "content"])) =~ "wait and resume it again")
    )

    send_to_subagent(context, "send-2", "And the docs", "Something else entirely")
    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed", "completed", "completed"])

    assert [subagent] = World.entities(context, @thread, "subagent")
    assert subagent["childThreadId"] == child_id
    assert subagent["title"] == context.subagent["title"]
    assert subagent["model"] == context.subagent["model"]
    after_resume = read.()
    assert after_resume["title"] == before["title"]
    assert after_resume["modelSelection"] == before["modelSelection"]
    context
  end

  # A subagent a scenario left running (`:open_subagent`) is only looked at.
  step "the user opens the subagent's thread", context do
    case context[:open_subagent] do
      nil ->
        resumed_subagent(context)

      child ->
        Map.put(context, :child, HalC2.Streams.Server.state(HalC2.Streams.ensure(child)))
    end
  end

  defp resumed_subagent(context) do
    state = World.stream(context, @thread)
    # Still the one subagent, and its one thread.
    assert [%{"status" => "completed", "result" => "The tests pass"} = subagent] =
             StreamState.list(state, "subagent")

    child = HalC2.Streams.Server.state(HalC2.Streams.ensure(subagent["childThreadId"]))

    messages =
      child
      |> StreamState.list("turn-item")
      |> Enum.filter(&(&1["type"] in ["user_message", "assistant_message"]))
      |> Enum.sort_by(& &1["ordinal"])
      |> Enum.map(&{&1["type"], &1["text"]})

    Map.put(context, :child_messages, messages)
  end

  step "the thread shows the message that resumed it", context do
    assert [
             {"user_message", "List what is in the repo"},
             {"assistant_message", "lib has three modules"},
             {"user_message", "Also check the tests"},
             {"assistant_message", "The tests pass"}
           ] = context.child_messages

    context
  end

  step "the parent thread does not", context do
    state = World.stream(context, @thread)

    refute Enum.any?(
             StreamState.list(state, "message"),
             &((&1["text"] || "") =~ "Also check the tests")
           )

    refute Enum.any?(
             StreamState.list(state, "turn-item"),
             &(inspect(&1, limit: :infinity) =~ "Also check the tests")
           )

    # The message is not a tool call of the parent's either.
    refute Enum.any?(StreamState.list(state, "turn-item"), &(&1["toolName"] == "SendMessage"))
    context
  end

  # The fake's "in the background" turn leaves its subagent (task task-agent-1) running;
  # the MC restarts under it.
  step "a Claude subagent was working when the MC restarted", context do
    context =
      context
      |> World.fake_providers()
      # So the user's message is what resumes the subagent, not HAL-C2's own.
      |> World.update_settings(%{"continueThreadsAfterServerUpdate" => false})
      |> World.launch_on(@thread, "claudeAgent", "survey in the background")

    World.await_runs(context, @thread, ["completed"])

    World.await_value(context, @thread, fn state ->
      match?([%{"status" => "running"}], StreamState.list(state, "subagent"))
    end)

    # The runtimes go as the MC stops, which leaves their work to the next boot's recovery.
    HalC2.Orchestration.Recovery.leaving(true)

    try do
      %{
        context
        | mc: Mc.restart(context.mc, fn -> HalC2.Orchestration.Recovery.leaving(false) end),
          clients: %{}
      }
    after
      HalC2.Orchestration.Recovery.leaving(false)
    end
  end

  step "recovery marked it cancelled", context do
    state = World.stream(context, @thread)
    assert [%{"status" => "interrupted"} = subagent] = StreamState.list(state, "subagent")
    assert %{"status" => "interrupted"} = item = subagent_item(state, subagent)
    assert HalC2.Orchestration.Recovery.cut_off?(item)
    assert World.row(context, @thread)["pendingBackgroundTasks"] == []
    Map.put(context, :subagent, subagent)
  end

  step "the user's next message makes Claude resume the subagent", context do
    context = World.post_message(context, @thread, "wait and resume it")
    World.await_running(context, @thread)

    World.await_provider_log(
      context,
      "claude",
      &(inspect(get_in(&1, ["in", "message", "content"])) =~ "wait and resume it")
    )

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-send",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "send-1",
            "name" => "SendMessage",
            "input" => %{"to" => "task-agent-1", "message" => "Also check the tests"}
          }
        ]
      }
    })

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_started",
      "task_id" => "task-agent-1",
      "tool_use_id" => "send-1",
      "description" => "Survey the repo",
      "task_type" => "local_agent",
      "is_backgrounded" => true
    })

    claude_says(context, %{
      "type" => "user",
      "message" => %{
        "role" => "user",
        "content" => [
          %{"type" => "tool_result", "tool_use_id" => "send-1", "content" => "Message delivered"}
        ]
      }
    })

    flush_runtime(context)
  end

  step "the subagent's thread shows it running again, not cancelled", context do
    state = World.stream(context, @thread)

    assert [%{"status" => "running", "completedAt" => nil} = subagent] =
             StreamState.list(state, "subagent")

    assert subagent["childThreadId"] == context.subagent["childThreadId"]
    assert %{"status" => "running"} = item = subagent_item(state, subagent)
    refute HalC2.Orchestration.Recovery.cut_off?(item)
    assert %{"status" => "running"} = StreamState.get(state, "node")[subagent["id"]]
    context
  end

  # The parent's turn ends with the resumed subagent still at work in the background.
  step "its resume prompt, tool calls and final answer appear in its own thread", context do
    sidechain = &Map.put(&1, "parent_tool_use_id", "send-1")

    claude_says(
      context,
      sidechain.(%{
        "type" => "assistant",
        "message" => %{
          "id" => "m-sub-1",
          "content" => [
            %{
              "type" => "tool_use",
              "id" => "sub-bash-1",
              "name" => "Bash",
              "input" => %{"command" => "mix test"}
            }
          ]
        }
      })
    )

    claude_says(
      context,
      sidechain.(%{
        "type" => "user",
        "message" => %{
          "role" => "user",
          "content" => [
            %{
              "type" => "tool_result",
              "tool_use_id" => "sub-bash-1",
              "content" => "12 tests, 0 failures"
            }
          ]
        }
      })
    )

    claude_says(
      context,
      sidechain.(%{
        "type" => "assistant",
        "message" => %{
          "id" => "m-sub-2",
          "content" => [%{"type" => "text", "text" => "The tests pass"}]
        }
      })
    )

    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed", "completed"])

    child = HalC2.Streams.Server.state(HalC2.Streams.ensure(context.subagent["childThreadId"]))
    items = Enum.sort_by(StreamState.list(child, "turn-item"), & &1["ordinal"])

    assert [
             {"user_message", "List what is in the repo"},
             {"user_message", "Also check the tests"},
             {"assistant_message", "The tests pass"}
           ] =
             for(
               %{"type" => type} = item <- items,
               type in ["user_message", "assistant_message"],
               do: {type, item["text"]}
             )

    assert %{"status" => "completed", "output" => "12 tests, 0 failures"} =
             Enum.find(items, &(&1["input"] == "mix test"))

    context
  end

  step "the subagent's thread and the parent's waiting list agree on its state", context do
    assert [%{"status" => "running"}] =
             StreamState.list(World.stream(context, @thread), "subagent")

    World.await_row(
      World.thread_id(context, @thread),
      &match?(
        [%{"taskType" => "subagent", "description" => "Survey the repo"}],
        &1["pendingBackgroundTasks"]
      )
    )

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-agent-1",
      "tool_use_id" => "send-1",
      "status" => "completed",
      "summary" => "The tests pass"
    })

    # The row shows nothing pending while a run is active too, so it is no receipt that
    # the runtime has ended the subagent.
    flush_runtime(context)
    World.await_row(World.thread_id(context, @thread), &(&1["pendingBackgroundTasks"] == []))

    assert [%{"status" => "completed", "result" => "The tests pass"} = subagent] =
             StreamState.list(World.stream(context, @thread), "subagent")

    refute HalC2.Orchestration.Recovery.cut_off?(
             subagent_item(World.stream(context, @thread), subagent)
           )

    context
  end

  defp subagent_item(state, subagent),
    do: StreamState.get(state, "turn-item")["turn-item:subagent:#{subagent["id"]}"]

  # --- several accounts ------------------------------------------------------------------

  @work "claude-work"

  # The built-in instance keeps the MC's own Claude config directory; the second
  # instance names another in its variables.
  step "the user adds a second Claude instance with its own config directory", context do
    context = World.fake_providers(context)
    personal = Mc.tmp_dir(context.mc, "claude-personal")
    work = Mc.tmp_dir(context.mc, "claude-work")
    World.put_os_env("CLAUDE_CONFIG_DIR", personal)
    World.put_os_env("FAKE_SESSIONS", "1")

    context =
      write_settings(context, fn settings ->
        put_in(settings, [Access.key("providerInstances", %{}), @work], %{
          "driver" => "claudeAgent",
          "enabled" => true,
          "displayName" => "Claude (work)",
          "environment" => [
            %{"name" => "CLAUDE_CONFIG_DIR", "value" => work, "sensitive" => false}
          ]
        })
      end)

    {providers, context} = World.provider_list(context)
    assert %{"driver" => "claudeAgent"} = Enum.find(providers, &(&1["instanceId"] == @work))
    assert claude(providers)
    Map.merge(context, %{claude_dirs: %{"claudeAgent" => personal, @work => work}})
  end

  # `claude auth login` with that directory leaves the login in it.
  step "the user signs in to the CLI with that config directory", context do
    File.write!(
      Path.join(context.claude_dirs[@work], ".claude.json"),
      JSON.encode!(%{"oauthAccount" => %{"emailAddress" => "work@example.com"}})
    )

    context
  end

  step "each instance uses its own account and history", context do
    context = World.launch_on(context, "Personal", "claudeAgent", "hello from home")
    World.await_runs(context, "Personal", ["completed"])
    context = World.launch_on(context, "Work", @work, "hello from work")
    World.await_runs(context, "Work", ["completed"])

    starts =
      for %{"argv" => _, "account" => account, "env" => env} <-
            World.provider_log(context, "claude"),
          do: {env["CLAUDE_CONFIG_DIR"], account}

    assert {context.claude_dirs["claudeAgent"], "me@example.com"} in starts
    assert {context.claude_dirs[@work], "work@example.com"} in starts

    # Each conversation is kept under its own instance's directory only.
    history = fn instance ->
      Path.join(context.claude_dirs[instance], "projects/*/*.jsonl")
      |> Path.wildcard()
      |> Enum.map_join(&File.read!/1)
    end

    assert history.("claudeAgent") =~ "hello from home"
    refute history.("claudeAgent") =~ "hello from work"
    assert history.(@work) =~ "hello from work"
    refute history.(@work) =~ "hello from home"
    context
  end

  # --- one quota per account -----------------------------------------------------------

  step "both Claude instances' usage has been checked", context do
    Mc.ensure(HalC2.ProviderUsageLimits)
    :ok = HalC2.ProviderUsageLimits.refresh(["claudeAgent", @work])
    # The account arrives as a cast the probe sent; this call lands after it.
    :sys.get_state(HalC2.ProviderUsageLimits)
    {providers, context} = World.provider_list(context)
    Map.put(context, :providers, providers)
  end

  step "a turn on the second Claude instance reports its usage", context do
    context = World.launch_on(context, "Work", @work, "rate limit")
    World.await_runs(context, "Work", ["completed"])
    # The turn's update is a cast; this call lands after it.
    :sys.get_state(HalC2.ProviderUsageLimits)
    context
  end

  step "each Claude account keeps its own usage limits", context do
    me = HalC2.ProviderUsageLimits.get("claudeAgent")
    work = HalC2.ProviderUsageLimits.get(@work)

    assert %{"usedPercent" => used} = Enum.find(me["windows"], &(&1["id"] == "five_hour"))
    assert round(used) == 30
    assert %{"usedPercent" => used} = Enum.find(work["windows"], &(&1["id"] == "five_hour"))
    assert round(used) == 91
    context
  end

  # --- the fetched manifest --------------------------------------------------------------

  @new_model "claude-nova-9"

  # The manifest the MC fetches (a file here, where it would be a URL) gains a model,
  # edited after this release was cut.
  step "the model manifest lists a new Claude model", context do
    context = World.fake_providers(context, claude_version: "999.0.0")
    bundled = HalC2.ModelManifest.bundled()
    catalog = bundled["providers"]["claudeAgent"]

    nova =
      hd(catalog["models"])
      |> Map.take(["profile"])
      |> Map.merge(%{"slug" => @new_model, "name" => "Claude Nova 9", "status" => "current"})

    published =
      bundled
      |> Map.put("updatedAt", "2099-01-01T00:00:00Z")
      |> put_in(["providers", "claudeAgent", "models"], catalog["models"] ++ [nova])
      |> update_in(["currentModels", "claudeAgent"], &((&1 || []) ++ [@new_model]))

    file = Path.join(context.mc.home, "published-models.json")
    File.write!(file, JSON.encode!(published))
    World.put_app_env(:model_manifest_url, file)
    HalC2.ModelManifest.forget()
    ExUnit.Callbacks.on_exit(&HalC2.ModelManifest.forget/0)

    # Until the MC refreshes, Claude's models are the release's own.
    {providers, context} = World.provider_list(context)
    refute @new_model in Enum.map(claude(providers)["models"], & &1["slug"])
    context
  end

  step "the new model is offered after the next refresh", context do
    {_, context} = World.call!(context, "server.refreshProviders", %{})
    {providers, context} = World.provider_list(context)
    models = claude(providers)["models"]

    assert %{"name" => "Claude Nova 9", "isCustom" => false} =
             Enum.find(models, &(&1["slug"] == @new_model))

    # It joins the release's models, which are all still offered.
    assert length(models) ==
             length(HalC2.ModelManifest.bundled()["providers"]["claudeAgent"]["models"]) + 1

    context
  end

  # --- compaction ------------------------------------------------------------------------

  defp compactions(context),
    do: Enum.filter(World.entities(context, @thread, "turn-item"), &(&1["type"] == "compaction"))

  # The newest usage any of the thread's provider turns reported: what the meter shows.
  step "the user added the custom Claude model {string}, which is not in the catalog",
       %{args: [model]} = context do
    context =
      context
      |> World.fake_providers()
      |> write_settings(fn settings ->
        put_in(
          settings,
          [Access.key("providerInstances", %{}), Access.key("claudeAgent", %{})],
          %{"driver" => "claudeAgent", "config" => %{"customModels" => [model]}}
        )
      end)

    refute HalC2.Claude.Provider.known?(model)
    Map.put(context, :model, model)
  end

  step ~r/^a Claude turn runs on it and Claude reports a context window of (?<size>[\d,]+) tokens$/,
       %{args: [size]} = context do
    World.put_os_env("FAKE_CLAUDE_CONTEXT_WINDOW", String.replace(size, ",", ""))

    context
    |> World.launch_on(@thread, "claudeAgent", "report your usage", %{
      "modelSelection" => %{"instanceId" => "claudeAgent", "model" => context.model}
    })
    |> tap(&World.await_runs(&1, @thread, ["completed"]))
  end

  step ~r/^the context meter is out of (?<size>[\d,]+) tokens before the turn settles$/,
       %{args: [size]} = context do
    # The usage is written with Claude's result, before the run completes.
    assert context_usage(context)["maxTokens"] ==
             size |> String.replace(",", "") |> String.to_integer()

    context
  end

  step "a model in the catalog keeps the catalog's window", context do
    assert HalC2.Claude.Provider.known?("sonnet")

    context =
      context
      |> World.launch_on("Catalog", "claudeAgent", "report your usage", %{
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "sonnet"}
      })
      |> tap(&World.await_runs(&1, "Catalog", ["completed"]))

    assert [%{"tokenUsage" => %{"maxTokens" => window}}] =
             World.entities(context, "Catalog", "provider-turn")

    assert window == HalC2.Claude.Provider.launch("sonnet", %{}).context_window
    assert window != 204_800
    context
  end

  step "Claude runs through a gateway that reports zero tokens when a message starts", context do
    World.put_os_env("FAKE_CLAUDE_GATEWAY_USAGE", "1")
    World.fake_providers(context)
  end

  step "the gateway reports the real counts as the message ends", context do
    context = World.launch_on(context, @thread, "claudeAgent", "hello")
    World.await_runs(context, @thread, ["completed"])
    Map.put(context, :usage, context_usage(context))
  end

  step "the context meter shows those counts", context do
    assert %{
             "usedTokens" => 41_580,
             "inputTokens" => 41_500,
             "cachedInputTokens" => 40_000,
             "outputTokens" => 80
           } = context.usage

    context
  end

  step "a compaction is not undone by usage from before it", context do
    context = World.post_message(context, @thread, "compact, then")
    World.await_runs(context, @thread, ["completed", "completed"])
    assert %{"usedTokens" => 5000} = context_usage(context)
    context
  end

  defp context_usage(context) do
    World.entities(context, @thread, "provider-turn")
    |> Enum.filter(& &1["tokenUsage"])
    |> Enum.max_by(& &1["tokenUsage"]["updatedAt"], fn -> %{} end)
    |> Map.get("tokenUsage")
  end

  # A compaction Claude reports while it runs (status compacting): the timeline marks it
  # until Claude ends it, on the same item (#2908).
  step "a Claude thread whose conversation is about to pass its compaction size", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "wait for it")

    World.await_running(context, @thread)
    context
  end

  step "Claude starts compacting on its own", context do
    claude_says(context, %{
      "type" => "system",
      "subtype" => "status",
      "status" => "compacting",
      "uuid" => "status-compacting"
    })

    context
  end

  step "the timeline marks {string} while it runs", %{args: [title]} = context do
    World.await_state(context, @thread, fn _state -> compactions(context) != [] end)
    assert [%{"title" => ^title, "status" => "running"} = marker] = compactions(context)
    Map.put(context, :compaction, marker["id"])
  end

  step "the same marker reads {string} with the token counts when it ends",
       %{args: [title]} = context do
    claude_says(context, %{
      "type" => "system",
      "subtype" => "compact_boundary",
      "uuid" => "compact-boundary",
      "compact_metadata" => %{
        "trigger" => "auto",
        "pre_tokens" => 205_000,
        "post_tokens" => 42_000
      }
    })

    # Claude Code ends the status after the boundary, with the compaction's result.
    claude_says(context, %{
      "type" => "system",
      "subtype" => "status",
      "status" => nil,
      "compact_result" => "success"
    })

    World.await_state(context, @thread, fn _state ->
      match?([%{"status" => "completed"}], compactions(context))
    end)

    assert [
             %{
               "id" => id,
               "title" => ^title,
               "beforeTokenCount" => 205_000,
               "afterTokenCount" => 42_000
             }
           ] = compactions(context)

    assert id == context.compaction
    context
  end

  # Claude reports the compaction a steer cut short as failed ("API Error: Request was
  # aborted."), which is only a stop (Upstream #33291).
  step "Claude is compacting the conversation of {string}", %{args: [title]} = context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(title, "claudeAgent", "compact, then wait")

    World.await_state(context, title, fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(&1["type"] == "compaction" and &1["status"] == "running")
      )
    end)

    [run] = World.runs(context, title)
    Map.merge(context, %{thread: title, active_run: run["id"]})
  end

  step "the user steers {string} with a new message", %{args: [title]} = context do
    context =
      World.send_turn(context, title, "Look at this instead", %{
        "dispatchMode" => %{"type" => "steer_active", "targetRunId" => context.active_run}
      })

    World.await_runs(context, title, ["completed"])
    context
  end

  step "the compaction reads {string}", %{args: [title]} = context do
    assert [%{"title" => ^title, "status" => "cancelled"}] = thread_compactions(context)
    context
  end

  step "no compaction failure or error is recorded", context do
    items = World.entities(context, context.thread, "turn-item")
    refute Enum.any?(items, &(&1["status"] == "failed" or &1["type"] == "error"))
    refute Enum.any?(thread_compactions(context), &((&1["summary"] || "") =~ "aborted"))
    assert Enum.all?(World.runs(context, context.thread), &(&1["status"] == "completed"))
    context
  end

  defp thread_compactions(context),
    do:
      Enum.filter(
        World.entities(context, context.thread, "turn-item"),
        &(&1["type"] == "compaction")
      )

  # Opus 5.5 always runs with a 1M window.
  step ~r/^Claude is set to compact the conversation at (?<size>[\d,]+) tokens on a model with a larger window$/,
       %{args: [size]} = context do
    context
    |> World.fake_providers(claude_version: "999.0.0")
    |> World.put_settings(%{
      "providers" => %{"claudeAgent" => %{"autoCompactWindow" => String.replace(size, ",", "")}}
    })
    |> Map.put(:model, "claude-opus-5-5")
  end

  step "the user looks at the context meter", context do
    context
    |> World.launch_on(@thread, "claudeAgent", "report your usage", %{
      "modelSelection" => %{"instanceId" => "claudeAgent", "model" => context.model}
    })
    |> tap(&World.await_runs(&1, @thread, ["completed"]))
  end

  step ~r/^it says the conversation compacts at about (?<size>[\d,]+) tokens$/,
       %{args: [size]} = context do
    assert %{"maxTokens" => 1_000_000, "autoCompactThreshold" => at} = context_usage(context)
    assert at == size |> String.replace(",", "") |> String.to_integer()
    context
  end

  step "the Claude instance compacts after 200000 tokens", context do
    context
    |> World.fake_providers()
    |> World.put_settings(%{
      "providers" => %{"claudeAgent" => %{"autoCompactWindow" => "200000"}}
    })
  end

  step "the conversation grows past that size", context do
    context = World.launch_on(context, @thread, "claudeAgent", "grow the conversation")
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "Claude compacts the conversation and the timeline says so", context do
    # Claude was told the size to compact at.
    assert [%{"argv" => argv}] =
             Enum.filter(World.provider_log(context, "claude"), &Map.has_key?(&1, "argv"))

    assert [settings] = for(["--settings", json] <- pairs(argv), do: JSON.decode!(json))
    assert settings["autoCompactWindow"] == 200_000

    assert [
             %{
               "title" => "Context compacted",
               "status" => "completed",
               "beforeTokenCount" => 205_000,
               "afterTokenCount" => 42_000
             }
           ] = compactions(context)

    context
  end

  step "Claude compacted the conversation of a thread", context do
    context =
      context
      |> World.fake_providers()
      |> World.put_settings(%{
        "providers" => %{"claudeAgent" => %{"autoCompactWindow" => "200000"}}
      })
      |> World.launch_on(@thread, "claudeAgent", "grow the conversation")

    World.await_runs(context, @thread, ["completed"])
    assert [_] = compactions(context)
    assert %{"usedTokens" => 42_000} = context_usage(context)
    context
  end

  step "the user sends the next message", context do
    title =
      if context[:provider] in ["codex", "pi", "muse", "acme", "copilot"],
        do: context.thread,
        else: @thread

    before = length(World.entities(context, title, "run"))
    context = World.post_message(context, title, "hello")

    World.await_value(context, title, fn state ->
      runs = StreamState.list(state, "run")
      last = Enum.max_by(runs, & &1["ordinal"])
      length(runs) == before + 1 and last["status"] in ["completed", "failed"]
    end)

    context
  end

  # After a revert to the compaction's end, the next message resumes the
  # conversation at the compaction itself.
  defp continues_after_compact_revert(context) do
    context = World.post_message(context, @thread, "where are we")
    World.await_latest_run(context, @thread, "completed")

    assert Enum.any?(
             World.replies(context, @thread),
             &String.starts_with?(&1, "resumed at compact-")
           ),
           inspect(World.replies(context, @thread))

    context
  end

  # The same Claude session takes the message: nothing is started again, or resumed
  # from before the compaction.
  step "Claude continues from the compacted conversation", context do
    if context[:compact_reverted] do
      continues_after_compact_revert(context)
    else
      continues_after_compaction(context)
    end
  end

  defp continues_after_compaction(context) do
    log = World.provider_log(context, "claude")
    assert [%{"argv" => argv}] = Enum.filter(log, &Map.has_key?(&1, "argv"))
    refute "--resume" in argv
    refute Enum.any?(argv, &String.starts_with?(&1, "--resume-session-at"))

    assert ["grow the conversation", "hello"] =
             for(
               %{"in" => %{"type" => "user", "message" => %{"content" => text}}} <- log,
               do: text
             )

    assert "Hello from claude" in World.replies(context, @thread)
    assert [_] = compactions(context)
    context
  end

  step "the context meter keeps the usage Claude reported after compaction", context do
    assert %{"usedTokens" => 42_000} = context_usage(context)
    context
  end

  # The fake's "in the background" turn leaves a background task running when its
  # process goes; the process that resumes the session reports it stopped in a turn of
  # its own before the next message (FAKE_CLAUDE_ORPHANED).
  step "a resumed Claude thread whose previous process left a background task", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "survey in the background")

    World.await_runs(context, @thread, ["completed"])
    release_claude(context)
    World.put_os_env("FAKE_CLAUDE_ORPHANED", "task-agent-1")
    context
  end

  step "the user compacts the thread", context do
    # A Cursor thread on the AcpFixtures world (features/providers/cursor.feature)
    # compacts the same way, through its own launch helpers.
    if context[:cursor_world] do
      ctx = HalC2.Test.AcpFixtures.follow_up(context, "Cursor", "/compact")
      HalC2.Test.AcpFixtures.await_runs(ctx.threads["Cursor"], 2)
      ctx
    else
      context = World.post_message(context, @thread, "/compact")

      World.await_value(context, @thread, fn state ->
        runs = StreamState.list(state, "run")

        length(runs) >= 2 and Enum.all?(runs, &(&1["status"] in ["completed", "failed"])) and
          Enum.any?(StreamState.list(state, "turn-item"), &(&1["type"] == "compaction"))
      end)

      context
    end
  end

  step "the turn completes once, after the real compaction", context do
    assert [_, %{"status" => "completed"} = compact] = World.runs(context, @thread)

    assert [%{"beforeTokenCount" => 27_445, "afterTokenCount" => 1192} = compaction] =
             compactions(context)

    # The compaction is the /compact run's, which ended no earlier than it.
    assert compaction["runId"] == compact["id"]
    assert compact["completedAt"] >= compaction["completedAt"]
    context
  end

  step "no made-up \"Compacted context\" row is shown", context do
    titles = for item <- World.entities(context, @thread, "turn-item"), do: item["title"]
    refute "Compacted context" in titles
    assert Enum.count(titles, &(&1 == "Context compacted")) == 1
    context
  end

  step "the thread does not stay busy afterwards", context do
    assert Enum.all?(World.runs(context, @thread), &(&1["status"] == "completed"))
    assert World.latest_run(context, @thread)["status"] == "completed"
    context
  end

  # --- routers ---------------------------------------------------------------------------

  @router_model "anthropic/claude-sonnet-router"

  # The Claude instance's variables in settings: its own config directory, and the
  # router Claude Code is pointed at (the token is a secret of the instance).
  step "a Claude instance with its own config directory and a router's endpoint and token in its environment",
       context do
    context = World.fake_providers(context)
    config = Mc.tmp_dir(context.mc, "claude-router")

    context =
      write_settings(context, fn settings ->
        put_in(settings, [Access.key("providerInstances", %{}), "claudeAgent"], %{
          "driver" => "claudeAgent",
          "enabled" => true,
          "environment" => [
            %{"name" => "CLAUDE_CONFIG_DIR", "value" => config, "sensitive" => false},
            %{
              "name" => "ANTHROPIC_BASE_URL",
              "value" => "https://openrouter.test/api",
              "sensitive" => false
            },
            %{"name" => "ANTHROPIC_AUTH_TOKEN", "value" => "sk-or-secret", "sensitive" => true}
          ]
        })
      end)

    Map.put(context, :router_config, config)
  end

  step "the router's model id is added as a custom model", context do
    context =
      write_settings(context, fn settings ->
        put_in(settings, ["providerInstances", "claudeAgent", "config"], %{
          "customModels" => [@router_model]
        })
      end)

    {providers, context} = World.provider_list(context)
    assert @router_model in Enum.map(claude(providers)["models"], & &1["slug"])
    context
  end

  step "the user sends a message with that model", context do
    context =
      World.launch_on(context, @thread, "claudeAgent", "hello", %{"model" => @router_model})

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the turn runs through the router with that model", context do
    assert [%{"argv" => argv, "env" => env}] =
             Enum.filter(World.provider_log(context, "claude"), &Map.has_key?(&1, "argv"))

    assert ["--model", @router_model] in pairs(argv)

    assert env == %{
             "CLAUDE_CONFIG_DIR" => context.router_config,
             "HOME" => System.user_home!(),
             "ANTHROPIC_BASE_URL" => "https://openrouter.test/api",
             "CLAUDE_CODE_ENTRYPOINT" => "hal-c2",
             "ANTHROPIC_AUTH_TOKEN" => "sk-or-secret"
           }

    # The token is kept as a secret: the settings a client reads do not carry it.
    {%{"settings" => settings}, context} = World.call!(context, "hal-c2.readSettings")
    refute inspect(settings, limit: :infinity) =~ "sk-or-secret"
    assert "Hello from claude" in World.replies(context, @thread)
    context
  end

  # Writes the settings as a client does.
  defp write_settings(context, fun) do
    {%{"settings" => settings, "version" => version}, context} =
      World.call!(context, "hal-c2.readSettings")

    {_, context} =
      World.call!(context, "hal-c2.writeSettings", %{
        "settings" => fun.(settings),
        "version" => version
      })

    context
  end

  step "the thread is in plan mode on Claude", context do
    context |> World.fake_providers() |> Map.put(:interaction_mode, "plan")
  end

  step "Claude finishes planning", context do
    context =
      World.launch_on(context, @thread, "claudeAgent", "make a plan", %{
        "interactionMode" => context.interaction_mode
      })

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "Claude asks the user a question", context do
    context =
      World.launch_on(context, @thread, "claudeAgent", "question first", %{
        "interactionMode" => context.interaction_mode
      })

    Map.put(context, :request, World.await_request(context, @thread))
  end

  step "the question is shown", context do
    assert %{"kind" => "user_input"} = context.request

    assert [%{"status" => "waiting", "questions" => [question]}] =
             for(
               i <- StreamState.list(World.stream(context, @thread), "turn-item"),
               i["type"] == "user_input_request",
               do: i
             )

    Map.put(context, :question, question)
  end

  # Claude plans from the answer, so there is no plan while the question waits.
  step "the plan stays pending until the user answers", context do
    assert [%{"status" => "running"}] = World.runs(context, @thread)
    assert StreamState.list(World.stream(context, @thread), "plan") == []

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => context.request["id"],
        "answers" => %{context.question["id"] => "Red"}
      })

    state = World.await_runs(context, @thread, ["completed"])

    assert [%{"kind" => "proposed_plan", "status" => "active", "markdown" => markdown}] =
             StreamState.list(state, "plan")

    assert markdown =~ "paint it Red"
    context
  end

  # Plan mode wins over Full access: Claude runs in its plan mode, and every tool it
  # asks about there reaches the user instead of being approved for them.
  step "a Claude thread in plan mode with full access", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "wait for me", %{
        "interactionMode" => "plan",
        "runtimeMode" => "full-access"
      })

    World.await_running(context, @thread)
    World.await_provider_log(context, "claude", &(get_in(&1, ["in", "type"]) == "user"))
    assert flag_value(last_argv(context), "--permission-mode") == "plan"
    refute "--dangerously-skip-permissions" in last_argv(context)
    context
  end

  step "Claude asks to write a file while planning", context do
    context = claude_asks(context, "perm-plan-write", "Write", tool_input("Write"))
    Map.put(context, :request, World.await_request(context, @thread))
  end

  step "the user is asked to approve the write", context do
    assert %{"kind" => "file-change", "status" => "pending"} = context.request
    assert [%{"status" => "running"}] = World.runs(context, @thread)
    context
  end

  step "the plan Claude proposed is still captured", context do
    claude_asks(context, "perm-plan-exit", "ExitPlanMode", %{"plan" => "# Plan\n- write it"})

    World.await_value(context, @thread, fn state ->
      Enum.any?(
        StreamState.list(state, "plan"),
        &(&1["kind"] == "proposed_plan" and &1["markdown"] =~ "write it")
      )
    end)

    context
  end

  step "Claude asks the user a multiple choice question", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "claudeAgent", "ask me")

    Map.put(context, :request, World.await_request(context, @thread))
  end

  step "the question is shown with its choices", context do
    assert %{"kind" => "user_input"} = context.request

    assert [%{"status" => "waiting", "questions" => [question]}] =
             for(
               i <-
                 StreamState.list(
                   World.stream(context, World.current_thread(context)),
                   "turn-item"
                 ),
               i["type"] == "user_input_request",
               do: i
             )

    labels = Enum.map(question["options"], & &1["label"])
    assert "Red" in labels and Enum.all?(labels, &is_binary/1)
    Map.put(context, :question, question)
  end

  step "the user's answer is sent back to Claude", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => context.request["id"],
        "answers" => %{context.question["id"] => "Red"}
      })

    World.await_runs(context, @thread, ["completed"])
    assert ~s(answered {"Which color?": "Red"}) in World.replies(context, @thread)
    context
  end

  step "a Claude thread whose history is close to the context limit", context do
    context = context |> World.providers() |> World.launch_on(@thread, "claudeAgent", "hello")
    World.await_runs(context, @thread, ["completed"])
    # Its Claude process is gone, so the next message resumes the conversation, and the
    # fake Claude then finds a "long session" long and old enough to ask about.
    :ok = HalC2.Orchestration.release_session(World.thread_id(context, @thread))
    context
  end

  step "the user resumes the Claude thread", context do
    context = World.send_turn(context, @thread, "long session")
    Map.put(context, :request, World.await_request(context, @thread))
  end

  step "the user can compact and continue, keep the full history, or never be asked again",
       context do
    assert ["--resume", "fake-session-1"] in pairs(List.last(World.claude_starts(context)))
    assert %{"kind" => "user_input"} = context.request

    assert [%{"status" => "waiting", "questions" => [question]}] =
             for(
               i <- StreamState.list(World.stream(context, @thread), "turn-item"),
               i["type"] == "user_input_request",
               do: i
             )

    assert question["question"] ==
             "This session is 2h 15m old and uses 182,400 tokens. Compact it before continuing?"

    choices = [
      {"Compact and continue", "compact"},
      {"Keep full history", "continue"},
      {"Don't ask again", "never"}
    ]

    assert Enum.map(question["options"], & &1["label"]) == Enum.map(choices, &elem(&1, 0))

    # Claude is told each choice; the fake answers with what it was told.
    Enum.reduce(choices, {context.request, ["completed"]}, fn {label, result}, {request, runs} ->
      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "runtime-request.respond",
          "threadId" => World.thread_id(context, @thread),
          "requestId" => request["id"],
          "answers" => %{question["id"] => label}
        })

      runs = runs ++ ["completed"]
      World.await_runs(context, @thread, runs)
      assert "resume #{result}" in World.replies(context, @thread)

      if result != "never" do
        World.send_turn(context, @thread, "long session")
        {World.await_request(context, @thread), runs}
      end
    end)

    context
  end

  step "Claude asked whether to compact a long conversation before resuming it", context do
    context = context |> World.providers() |> World.launch_on(@thread, "claudeAgent", "hello")
    World.await_runs(context, @thread, ["completed"])
    :ok = HalC2.Orchestration.release_session(World.thread_id(context, @thread))
    context = World.send_turn(context, @thread, "long session")
    Map.put(context, :request, World.await_request(context, @thread))
  end

  step "the user answers and the turn completes", context do
    [%{"questions" => [question]}] =
      for i <- StreamState.list(World.stream(context, @thread), "turn-item"),
          i["type"] == "user_input_request",
          do: i

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => context.request["id"],
        "answers" => %{question["id"] => "Compact and continue"}
      })

    World.await_runs(context, @thread, ["completed", "completed"])
    assert "resume compact" in World.replies(context, @thread)
    context
  end

  step "the turn's work shows no failed tool call for the question", context do
    items = StreamState.list(World.stream(context, @thread), "turn-item")
    assert [] = for(i <- items, i["status"] == "failed", do: {i["type"], i["toolName"]})
    assert [%{"status" => status}] = for(i <- items, i["type"] == "user_input_request", do: i)
    refute status == "waiting"
    context
  end

  step "the project allows the HAL-C2 tools", context do
    context = World.fake_providers(context)
    Mc.ensure(HalC2.Mcp)

    refute HalC2.Settings.for_project(World.project(context).id)["enableAgentBrowserAccess"] ==
             false

    context
  end

  step "the project turns the HAL-C2 tools off", context do
    context = World.fake_providers(context)
    Mc.ensure(HalC2.Mcp)
    id = World.project(context).id

    context =
      World.update_settings(context, %{
        "projectSettingsOverrides" => %{id => %{"enableAgentBrowserAccess" => false}}
      })

    assert HalC2.Settings.for_project(id)["enableAgentBrowserAccess"] == false
    context
  end

  step "Claude is started with no tools disallowed", context do
    %{"argv" => argv} = World.await_provider_log(context, "claude", &Map.has_key?(&1, "argv"))
    refute "--disallowedTools" in argv
    context
  end

  step "Claude is started with its {string} and {string} tools disallowed",
       %{args: [first, second]} = context do
    %{"argv" => argv} = World.await_provider_log(context, "claude", &Map.has_key?(&1, "argv"))

    assert ["--disallowedTools", "#{first},#{second}"] ==
             Enum.slice(argv, Enum.find_index(argv, &(&1 == "--disallowedTools")), 2)

    context
  end

  step "Claude is told to delegate with {string}", %{args: [tool]} = context do
    %{"argv" => argv} = World.await_provider_log(context, "claude", &Map.has_key?(&1, "argv"))
    prompt = Enum.at(argv, Enum.find_index(argv, &(&1 == "--append-system-prompt")) + 1)
    # The orchestration instructions and the workers-only note, with the
    # browser and runtime sections of `HalC2.Mcp.Instructions` between them.
    assert prompt =~ HalC2.Mcp.instructions()
    assert prompt =~ HalC2.Mcp.workers_only_note()
    assert prompt =~ "Delegate child work with `#{tool}`"
    context
  end

  # Created first, so the thread's sidebar row (which names its project) is in place
  # when the turn starts.
  step "a Claude turn starts in a thread that already exists", context do
    selection = %{"instanceId" => "claudeAgent", "model" => "sonnet"}
    context = World.create_thread(context, @thread, nil, %{"modelSelection" => selection})
    :ok = HalC2.Streams.subscribe(World.thread_id(context, @thread), self(), nil)
    {{:ok, _}, context} = World.send_message(context, @thread, "hello")
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "a Claude turn starts", context do
    context = World.launch_on(context, @thread, "claudeAgent", "hello")

    # A turn that fails to start (a launch argument that could not be read)
    # still started, and failed.
    World.await_value(context, @thread, fn state ->
      match?(
        [%{"status" => status}] when status in ["completed", "failed"],
        StreamState.list(state, "run")
      )
    end)

    context
  end

  step "Claude's process arguments do not contain the credential for the HAL-C2 tools", context do
    %{"argv" => argv} = World.await_provider_log(context, "claude", &Map.has_key?(&1, "argv"))

    # The credential goes over stdin (`mcp_set_servers`), and no config file is named.
    token = hal_c2_token(context)
    assert byte_size(token) >= 16
    refute Enum.any?(argv, &String.contains?(&1, token))
    refute "--mcp-config" in argv
    context
  end

  # HAL-C2's tools reach the commands Claude runs only through Claude: with the
  # environment scrubbed for them, the tools must still work.
  step "a Claude thread has HAL-C2's tools", context do
    context = World.fake_providers(context)
    Mc.ensure(HalC2.Mcp)
    World.put_env("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB", "1")
    context
  end

  # The fake runs `env` as a child, as Claude runs a shell command, a hook or a local
  # MCP server, and answers with what it printed.
  step "Claude runs a shell command, a hook or a local MCP server", context do
    context = World.launch_on(context, @thread, "claudeAgent", "run env")
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "none of them can read the credential Claude uses to reach HAL-C2's tools", context do
    token = hal_c2_token(context)
    [printed] = World.replies(context, @thread)
    assert printed =~ "PATH="
    refute printed =~ token

    %{"argv" => argv} = World.await_provider_log(context, "claude", &Map.has_key?(&1, "argv"))
    refute Enum.any?(argv, &String.contains?(&1, token))

    # Nor any file the MC keeps, which the commands could read; the fakes' own logs
    # are this test's record of what Claude was sent.
    instruments = [
      Path.join(context.mc.home, "fakes") | Path.wildcard(Path.join(context.mc.home, "claude-*"))
    ]

    leaks =
      for path <- Path.wildcard(Path.join(context.mc.home, "**"), match_dot: true),
          not Enum.any?(instruments, &String.starts_with?(path, &1)),
          File.regular?(path),
          File.read!(path) =~ token,
          do: path

    assert leaks == []
    context
  end

  step "HAL-C2's tools still work when Claude scrubs its subprocess environment", context do
    assert System.get_env("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB")
    call_hal_c2_tools(context)
  end

  step "Claude rejects the MCP servers HAL-C2 hands it", context do
    context = World.fake_providers(context)
    Mc.ensure(HalC2.Mcp)
    World.put_env("FAKE_CLAUDE_MCP_REFUSE", "1")
    World.capture_log(context)
  end

  step "the turn runs without HAL-C2's tools", context do
    assert [%{"hal-c2" => _}] = World.claude_mcp_servers(context)
    context = World.post_message(context, @thread, "which tools")
    World.await_runs(context, @thread, ["completed", "completed"])
    assert "tools: none" in World.replies(context, @thread)
    context
  end

  step "the log names the servers but none of the error text", context do
    log = World.logged(context)
    assert log =~ "MCP servers it refused: hal-c2"
    refute log =~ "Connection failed"
    refute log =~ hal_c2_token(context)
    context
  end

  # The credential Claude was last handed for HAL-C2's server, over stdin.
  defp hal_c2_server(context) do
    %{"hal-c2" => server} = List.last(World.claude_mcp_servers(context))
    server
  end

  defp hal_c2_token(context),
    do: hal_c2_server(context)["headers"]["Authorization"] |> String.split(" ") |> List.last()

  step "Claude can still call the HAL-C2 tools for this thread", context do
    call_hal_c2_tools(context)
  end

  step "Claude can call the HAL-C2 tools for this thread", context do
    call_hal_c2_tools(context)
  end

  defp call_hal_c2_tools(context) do
    %{"url" => url, "headers" => %{"Authorization" => auth}} = hal_c2_server(context)
    assert url =~ ~r{^http://127\.0\.0\.1:\d+/mcp$}

    body =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "hal_c2_thread_list", "arguments" => %{}}
      })

    # The tools find the calling thread through its sidebar row.
    :ok = HalC2.Shell.subscribe(self())
    World.await_row(World.thread_id(context, @thread), & &1)
    assert {200, %{"result" => %{"structuredContent" => listed}}} = HalC2.Mcp.handle(auth, body)
    assert listed["currentThreadId"] == World.thread_id(context, @thread)
    context
  end

  step "a Claude thread with three turns", context do
    context
    |> World.fake_providers()
    |> World.run_turns(@thread, "claudeAgent", ["hello", "hello again", "one more"])
  end

  step "Claude continues from the first turn as if the later turns never happened", context do
    assert {:ok, _} = context.reply
    context = World.post_message(context, @thread, "where are we")

    World.await_runs(context, @thread, ["completed", "rolled_back", "rolled_back", "completed"])
    assert "resumed at uuid-1 fork False history False" in World.replies(context, @thread)
    context
  end

  step "a new thread continues Claude's session from the second turn", context do
    assert {:ok, _} = context.reply
    context = World.post_message(context, "fork", "where are we")

    World.await_value(context, "fork", fn state ->
      match?(
        [_, _, %{"status" => "completed"}],
        state |> StreamState.list("run") |> Enum.sort_by(& &1["ordinal"])
      )
    end)

    # With transcripts kept (`FAKE_SESSIONS`), the reply goes on to list them.
    assert Enum.any?(
             World.replies(context, "fork"),
             &String.starts_with?(&1, "resumed at uuid-2 fork True history False")
           )

    context
  end

  # The fake keeps transcripts in the config directory it runs with, so a fork resumed
  # from any other finds no conversation.
  step "a Claude instance {string} with its own home", %{args: [instance]} = context do
    context = World.fake_providers(context)
    own = Mc.tmp_dir(context.mc, "claude-mc-home")
    home = Mc.tmp_dir(context.mc, "claude-instance-home")
    World.put_os_env("CLAUDE_CONFIG_DIR", own)
    World.put_os_env("FAKE_SESSIONS", "1")

    context =
      write_settings(context, fn settings ->
        put_in(settings, [Access.key("providerInstances", %{}), instance], %{
          "driver" => "claudeAgent",
          "enabled" => true,
          "config" => %{"homePath" => home}
        })
      end)

    Map.put(context, :claude_homes, %{own: own, instance: home})
  end

  step "a thread on {string} with three turns", %{args: [instance]} = context do
    World.run_turns(context, @thread, instance, ["hello", "hello again", "one more"])
  end

  step "the MC's own Claude home is left as it was", context do
    assert File.ls!(context.claude_homes.own) == []

    # The source's session and the fork's, both in the instance's home.
    assert [_, _] = Path.wildcard(Path.join(context.claude_homes.instance, "projects/*/*.jsonl"))
    context
  end

  # --- forking a compacted thread -----------------------------------------------------------

  step "a Claude thread that was compacted three times", context do
    context =
      context
      |> World.fake_providers()
      |> World.run_turns(@thread, "claudeAgent", [
        "first",
        "/compact",
        "second",
        "/compact",
        "third",
        "/compact"
      ])

    assert length(compactions(context)) == 3
    Map.put(context, :thread, @thread)
  end

  step "the user forks from its latest turn and sends a message in the fork", context do
    context = World.fork(context, @thread, 6, "fork")
    assert {:ok, _} = context.reply
    context = World.post_message(context, "fork", "where are we")
    World.await_latest_run(context, "fork", "completed")
    context
  end

  step "the fork sends Claude the same compacted context as its source", context do
    replies = World.replies(context, "fork")
    latest = compactions(context) |> List.last() |> get_in(["nativeItemRef", "nativeId"])

    assert Enum.any?(replies, &String.starts_with?(&1, "resumed at #{latest} ")),
           inspect(replies)

    assert Enum.any?(replies, &(&1 =~ "fork True")), inspect(replies)
    context
  end

  step "every compaction in the fork points at messages the fork has", context do
    fork_items = World.entities(context, "fork", "turn-item")
    fork_runs = World.runs(context, "fork") |> Enum.map(& &1["id"]) |> MapSet.new()

    fork_native =
      for item <- fork_items,
          id = get_in(item, ["nativeItemRef", "nativeId"]),
          id,
          into: MapSet.new(),
          do: id

    source_native =
      for item <- World.entities(context, @thread, "turn-item"),
          id = get_in(item, ["nativeItemRef", "nativeId"]),
          id,
          into: MapSet.new(),
          do: id

    fork_compactions = Enum.filter(fork_items, &(&1["type"] == "compaction"))
    assert length(fork_compactions) == 3

    # Each compaction belongs to a run the fork has, carries the same native
    # boundary as in the source, and every native item the source had at the
    # fork point is among the fork's own items.
    assert Enum.all?(fork_compactions, &MapSet.member?(fork_runs, &1["runId"]))

    boundaries = fn items ->
      for item <- items,
          item["type"] == "compaction",
          do: get_in(item, ["nativeItemRef", "nativeId"])
    end

    assert MapSet.new(boundaries.(fork_items)) ==
             MapSet.new(boundaries.(World.entities(context, @thread, "turn-item")))

    assert MapSet.subset?(source_native, fork_native)
    context
  end

  step "Claude is picked for text generation", context do
    context = World.text_writers(context, [:claude])

    World.merge_settings(%{
      "textGenerationModelSelection" => %{"instanceId" => "claudeAgent", "model" => "haiku"}
    })

    context
  end

  step "Claude writes the title without using any tools", context do
    assert {:ok, %{"title" => title}} = context.title_result
    assert title =~ "claude"
    assert [%{"argv" => argv}] = World.text_calls(context)
    assert ["-p" | _] = argv
    # No tool is available to it, and it asks for nothing.
    assert ["--tools", ""] in Enum.chunk_every(argv, 2, 1)
    assert ["--permission-mode", "dontAsk"] in Enum.chunk_every(argv, 2, 1)
    context
  end

  step "Claude reports that a usage window is nearly used up during a turn", context do
    context = World.fake_providers(context)
    Mc.ensure(HalC2.ProviderUsageLimits)
    context = World.launch_on(context, @thread, "claudeAgent", "rate limit")
    World.await_runs(context, @thread, ["completed"])
    :sys.get_state(HalC2.ProviderUsageLimits)
    context
  end

  step "the limits view shows the new usage for that window", context do
    {providers, context} = World.provider_list(context)
    windows = claude(providers)["usageLimits"]["windows"]

    assert %{"kind" => "session", "usedPercent" => used} =
             Enum.find(windows, &(&1["id"] == "five_hour"))

    assert round(used) == 91
    context
  end

  step "Claude shows its session and weekly windows and a weekly window for the limited model",
       context do
    windows = claude(context.providers)["usageLimits"]["windows"]

    assert [
             %{"kind" => "session", "label" => "Session"},
             %{"kind" => "weekly", "label" => "Weekly"},
             %{"kind" => "weekly", "label" => "Weekly · Fable 1"}
           ] = Enum.sort_by(windows, &{&1["kind"], &1["label"]})

    context
  end

  step "Claude is signed in with a subscription", context do
    World.fake_providers(context)
  end

  step "the user tries to revert to an earlier turn", context do
    World.rollback(context, @thread, 1, %{"restoreFiles" => false})
  end

  step "the revert is refused until the turn ends", context do
    assert {:error, "Interrupt the current turn before rewinding."} = context.reply

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, @thread)
      })

    # Once the stopped turn has ended, the turn after it can be reverted to.
    World.await_runs(context, @thread, ["interrupted"])
    context = World.post_message(context, @thread, "hello")
    World.await_runs(context, @thread, ["interrupted", "completed"])
    context = World.rollback(context, @thread, 2, %{"restoreFiles" => false})
    assert {:ok, _} = context.reply
    context
  end

  step ~r/^the user (?<action>disables|enables) Claude$/, %{args: [action]} = context do
    World.merge_settings(%{
      "providers" => %{"claudeAgent" => %{"enabled" => action == "enables"}}
    })

    context
  end

  step ~r/^Claude is (?<offered>not offered in the model picker|offered again)$/,
       %{args: [offered]} = context do
    {providers, context} = World.provider_list(context)
    assert claude(providers)["enabled"] == (offered == "offered again")
    context
  end

  defp descriptor(model, id),
    do: Enum.find(get_in(model, ["capabilities", "optionDescriptors"]) || [], &(&1["id"] == id))

  defp pairs(argv), do: Enum.chunk_every(argv, 2, 1, :discard)

  defp settings(context) do
    [_, json] = Enum.find(pairs(context.argv), &match?(["--settings", _], &1))
    JSON.decode!(json)
  end

  defp claude(providers, instance \\ "claudeAgent"),
    do: Enum.find(providers, &(&1["instanceId"] == instance))

  defp listed_model(context, slug), do: Enum.find(context.models, &(&1["slug"] == slug))

  defp choices(model, id), do: Enum.map(descriptor(model, id)["options"], & &1["id"])

  # The npm registry's latest release, as the MC last read it. A native Claude
  # install follows its own release channel instead, so the channel's last read
  # is seeded with the same version.
  defp latest(context, driver, version) do
    read = {version, System.monotonic_time(:millisecond)}
    :persistent_term.put({HalC2.ProviderUpdates, driver}, read)

    if driver == "claudeAgent" do
      for channel <- ["latest", "stable"],
          do: :persistent_term.put({HalC2.ProviderUpdates, :claude_channel, channel}, read)
    end

    context
  end

  # The newest version Claude's own release channel offers, as the MC last read it.
  defp channel_latest(context, channel, version) do
    :persistent_term.put(
      {HalC2.ProviderUpdates, :claude_channel, channel},
      {version, System.monotonic_time(:millisecond)}
    )

    context
  end

  defp claude_manifest do
    Path.expand("../../../priv/model-manifest.json", __DIR__)
    |> File.read!()
    |> JSON.decode!()
    |> get_in(["providers", "claudeAgent"])
  end

  # --- a subagent's own messages ----------------------------------------------------------

  # The fake's "subagent works on: TASK" turn runs a subagent in the turn. Under its tool
  # call the subagent streams and says "Running the tests", runs `mix test`, writes a task
  # list, and answers "The tests pass".
  step "Claude's task list is shown in the thread", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "claudeAgent", "todo")

    World.await_runs(context, @thread, ["completed"])

    assert [%{"steps" => [_, _]}] =
             plans = StreamState.list(World.stream(context, @thread), "plan")

    Map.put(context, :plans, plans)
  end

  step "a subagent writes a task list of its own", context do
    context = World.post_message(context, @thread, "subagent works on: Check the tests")
    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  step "the thread's task list is unchanged", context do
    assert StreamState.list(World.stream(context, @thread), "plan") == context.plans
    context
  end

  step "Claude starts a subagent with the task {string}", %{args: [task]} = context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "subagent works on: #{task}")

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the subagent's thread starts with {string} as its first message",
       %{args: [task]} = context do
    assert [{"user_message", ^task} | _] = child_messages(context)
    context
  end

  step "the tools the subagent uses appear in the subagent's thread", context do
    items = context |> subagent_child() |> StreamState.list("turn-item")

    assert %{"type" => "command_execution", "status" => "completed"} =
             item = Enum.find(items, &(&1["input"] == "mix test"))

    assert item["output"] == "12 tests, 0 failures"
    assert Enum.any?(items, &(&1["type"] == "dynamic_tool" and &1["toolName"] == "TodoWrite"))

    assert [
             {"user_message", "Check the tests"},
             {"assistant_message", "Running the tests"},
             {"assistant_message", "The tests pass"}
           ] = child_messages(context)

    context
  end

  step "the subagent's own messages do not appear in the parent thread", context do
    state = World.stream(context, @thread)
    items = StreamState.list(state, "turn-item")

    assert ["The subagent says the tests pass"] =
             for(%{"type" => "assistant_message"} = item <- items, do: item["text"])

    assert [] = Enum.filter(items, &(&1["type"] in ["command_execution", "reasoning"]))
    assert [] = StreamState.list(state, "plan")

    assert [%{"status" => "completed", "result" => "The tests pass"}] =
             StreamState.list(state, "subagent")

    context
  end

  # The fake's "in the background" turn leaves its subagent (tool use agent-1, task
  # task-agent-1) running after the turn.
  step "Claude has a subagent running", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "survey in the background")

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "Claude reports the subagent's progress", context do
    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_progress",
      "task_id" => "task-agent-1",
      "tool_use_id" => "agent-1",
      "summary" => "Reading lib"
    })

    context
  end

  step "the subagent's thread shows the progress as the subagent's thinking", context do
    World.await_value(context, @thread, fn state ->
      match?([%{"progress" => "Reading lib"}], StreamState.list(state, "subagent"))
    end)

    assert [%{"type" => "reasoning", "text" => "Reading lib", "status" => "running"}] =
             context
             |> subagent_child()
             |> StreamState.list("turn-item")
             |> Enum.filter(&(&1["type"] == "reasoning"))

    context
  end

  step "the subagent's result is shown as its answer when it finishes", context do
    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-agent-1",
      "tool_use_id" => "agent-1",
      "status" => "completed",
      "summary" => "lib has three modules"
    })

    World.await_value(context, @thread, fn state ->
      match?([%{"status" => "completed"}], StreamState.list(state, "subagent"))
    end)

    assert {"assistant_message", "lib has three modules"} = List.last(child_messages(context))

    assert [%{"type" => "reasoning", "status" => "completed"}] =
             context
             |> subagent_child()
             |> StreamState.list("turn-item")
             |> Enum.filter(&(&1["type"] == "reasoning"))

    context
  end

  # The thread of the one subagent in the thread.
  defp subagent_child(context) do
    [subagent] = StreamState.list(World.stream(context, @thread), "subagent")
    HalC2.Streams.Server.state(HalC2.Streams.ensure(subagent["childThreadId"]))
  end

  defp child_messages(context) do
    context
    |> subagent_child()
    |> StreamState.list("turn-item")
    |> Enum.filter(&(&1["type"] in ["user_message", "assistant_message"]))
    |> Enum.sort_by(& &1["ordinal"])
    |> Enum.map(&{&1["type"], &1["text"]})
  end

  # --- turn endings --------------------------------------------------------------------

  # A turn the fake holds open ("wait"), which the steps then end by having Claude
  # say the `result` (or other frames) the scenario is about.
  defp running_turn(context) do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "wait for me")

    World.await_running(context, @thread)
    World.await_provider_log(context, "claude", &(get_in(&1, ["in", "type"]) == "user"))
    Map.put(context, :thread, @thread)
  end

  defp api_error_turn(context, status) do
    context = running_turn(context)
    text = "API Error: #{status} from the provider"

    message = %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-api-error",
        "content" => [%{"type" => "text", "text" => text}]
      }
    }

    message =
      if status == 401, do: Map.put(message, "error", "authentication_failed"), else: message

    claude_says(context, message)

    claude_says(context, %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => true,
      "api_error_status" => status,
      "terminal_reason" => "completed",
      "result" => text
    })

    Map.put(context, :error_text, text)
  end

  step ~r/^Claude ends a turn reporting the API error (?<status>\d+) as its result$/,
       %{args: [status]} = context do
    api_error_turn(context, String.to_integer(status))
  end

  step ~r/^Claude ends a turn with the API error (?<status>\d+) "(?<reason>[^"]+)"$/,
       %{args: [status, reason]} = context do
    context = running_turn(context)
    text = "API Error: #{status} #{reason}"

    # Claude labels a 403 an authentication failure, as it does a 401.
    claude_says(context, %{
      "type" => "assistant",
      "error" => "authentication_failed",
      "message" => %{"id" => "m-403", "content" => [%{"type" => "text", "text" => text}]}
    })

    claude_says(context, %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => true,
      "api_error_status" => String.to_integer(status),
      "terminal_reason" => "completed",
      "result" => text
    })

    Map.put(context, :error_text, text)
  end

  step "the turn fails showing {string}", %{args: [reason]} = context do
    World.await_runs(context, @thread, ["failed"])
    items = StreamState.list(World.stream(context, @thread), "turn-item")

    assert %{"failure" => %{"message" => message, "class" => "provider_error"}} =
             Enum.find(items, &(&1["type"] == "error"))

    assert message =~ reason
    context
  end

  step "it does not tell the user to run {string}", %{args: [command]} = context do
    items = StreamState.list(World.stream(context, @thread), "turn-item")

    for %{"type" => "error"} = item <- items,
        do: refute(inspect(item) =~ command)

    context
  end

  # Claude gave up on repeated API errors and said why in its result.
  step "Claude ends a turn on an API error with the result {string}",
       %{args: [text]} = context do
    context = running_turn(context)

    claude_says(context, %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => true,
      "terminal_reason" => "api_error",
      "result" => text <> String.duplicate(".", 600)
    })

    World.await_runs(context, @thread, ["failed"])
    Map.put(context, :error_text, text)
  end

  # The refused answer, with no rate-limit event before it (Claude already knew the
  # window was spent), then a result giving up on it as an API error.
  step ~r/^Claude refuses a turn saying "(?<text>[^"]+)" and gives up on it as an API error (?<result>that repeats it in its result|with nothing in its result)$/,
       %{args: [text, result]} = context do
    context = running_turn(context)

    claude_says(context, %{
      "type" => "assistant",
      "error" => "rate_limit",
      "message" => %{
        "id" => "m-weekly-limit",
        "model" => "<synthetic>",
        "content" => [%{"type" => "text", "text" => text}]
      }
    })

    claude_says(context, %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => true,
      "terminal_reason" => "api_error",
      "result" => if(result == "that repeats it in its result", do: text, else: "")
    })

    World.await_runs(context, @thread, ["failed"])
    context
  end

  step "the turn fails on a usage limit saying {string}", %{args: [text]} = context do
    items = StreamState.list(World.stream(context, @thread), "turn-item")

    assert %{"failure" => %{"class" => "usage_limit", "message" => ^text}} =
             Enum.find(items, &(&1["type"] == "error"))

    context
  end

  # The failure is Claude's text, cut to 500 characters.
  step "the thread's failure reads {string}", %{args: [text]} = context do
    items = StreamState.list(World.stream(context, @thread), "turn-item")
    %{"failure" => %{"message" => message}} = Enum.find(items, &(&1["type"] == "error"))
    assert String.starts_with?(message, text)
    assert String.length(message) == 500
    context
  end

  step "not a generic message about repeated API errors", context do
    items = StreamState.list(World.stream(context, @thread), "turn-item")
    refute inspect(items) =~ "repeated API errors"
    context
  end

  step "the last Claude turn of a thread failed with an API error", context do
    context = api_error_turn(context, 529)
    World.await_runs(context, @thread, ["failed"])
    context
  end

  step "the run fails instead of completing", context do
    World.await_runs(context, @thread, ["failed"])
    context
  end

  step "the failure carries the code {string} and is a provider error",
       %{args: [code]} = context do
    items = StreamState.list(World.stream(context, @thread), "turn-item")

    assert %{"failure" => %{"class" => "provider_error", "code" => ^code}} =
             Enum.find(items, &(&1["type"] == "error"))

    context
  end

  step "the error text appears once in the thread", context do
    messages = StreamState.list(World.stream(context, @thread), "message")

    assert 1 ==
             Enum.count(
               messages,
               &(&1["role"] == "assistant" and (&1["text"] || "") =~ context.error_text)
             )

    context
  end

  step "Claude answers it in the same session", context do
    assert "Hello from claude" in World.replies(context, @thread)
    # The same CLI process took the message: it was started once.
    assert [_] = for(%{"argv" => argv} <- World.provider_log(context, "claude"), do: argv)
    context
  end

  step "the new run completes", context do
    assert ["failed", "completed"] =
             context |> World.runs(@thread) |> Enum.map(& &1["status"])

    context
  end

  @give_up %{
    "it kept getting API errors" => %{"terminal_reason" => "api_error"},
    "its tool calls kept coming out malformed" => %{
      "terminal_reason" => "malformed_tool_use_exhausted"
    },
    "the turn's token budget ran out" => %{"terminal_reason" => "budget_exhausted"},
    "it could not produce the structured output" => %{
      "terminal_reason" => "structured_output_retry_exhausted"
    },
    "a deferred tool is no longer available" => %{
      "terminal_reason" => "tool_deferred_unavailable"
    },
    "the turn could not be set up" => %{"terminal_reason" => "turn_setup_failed"},
    "a blocking limit came with no rate-limit evidence" => %{
      "terminal_reason" => "blocking_limit"
    },
    "the context refilled straight after compaction" => %{
      "terminal_reason" => "rapid_refill_breaker"
    },
    "the prompt is larger than the context window" => %{"terminal_reason" => "prompt_too_long"},
    # Claude ends a turn on a full context window as a blocking limit.
    "the prompt is too long for the context window" => %{
      "terminal_reason" => "blocking_limit",
      "is_error" => true,
      "result" => "Prompt is too long"
    },
    "an image could not be processed" => %{"terminal_reason" => "image_error"},
    "the model returned an error" => %{"terminal_reason" => "model_error"},
    "the API was overloaded" => %{"api_error_status" => 529},
    "the API rate limit was reached" => %{"api_error_status" => 429}
  }

  step ~r/^Claude ends a turn because (?<reason>.+)$/, %{args: [reason]} = context do
    context = if context[:turn_running], do: context, else: running_turn(context)

    result =
      Map.merge(
        %{"type" => "result", "subtype" => "success", "is_error" => false},
        @give_up[reason]
      )

    claude_says(context, result)
    context
  end

  step "Claude ends a turn with an error and a diagnostic record of its own", context do
    context = running_turn(context)

    claude_says(context, %{
      "type" => "result",
      "subtype" => "error_during_execution",
      "is_error" => true,
      "errors" => ["[ede_diagnostic] heap=42 frames=17", "The model exploded"]
    })

    World.await_runs(context, @thread, ["failed"])
    context
  end

  step "the failure shows the error", context do
    items = StreamState.list(World.stream(context, @thread), "turn-item")

    assert %{"failure" => %{"message" => "The model exploded"}} =
             Enum.find(items, &(&1["type"] == "error"))

    context
  end

  step "the diagnostic record is not shown", context do
    state = World.stream(context, @thread)

    for kind <- ["turn-item", "message"] do
      refute inspect(StreamState.list(state, kind), limit: :infinity) =~ "ede_diagnostic"
    end

    context
  end

  step "Claude ends a turn with a result but without writing an answer", context do
    context = running_turn(context)

    claude_says(context, %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => false,
      "result" => "The answer is 42"
    })

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the result's text is shown as Claude's answer", context do
    assert "The answer is 42" in World.replies(context, @thread)
    context
  end

  step "Claude says it fell back to another model after a refusal", context do
    claude_says(context, %{
      "type" => "system",
      "subtype" => "model_refusal_fallback",
      "uuid" => "fallback-1",
      "trigger" => "refusal",
      "direction" => "retry",
      "original_model" => "claude-fable-5",
      "fallback_model" => "claude-opus-4-8",
      "content" => "Safeguards flagged this message. Switched to Opus 4.8."
    })

    context
  end

  step "the thread shows Claude's notice", context do
    World.await_value(context, @thread, fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(&1["type"] == "system_notice" and
            &1["message"] == "Safeguards flagged this message. Switched to Opus 4.8.")
      )
    end)

    context
  end

  # Upstream #21231. A UserPromptSubmit hook in the project's Claude settings, which the
  # fake CLI runs on each prompt: exit 2 drops the prompt with the hook's reason.
  step "a Claude hook blocks prompts that mention {string} with the reason {string}",
       %{args: [word, reason]} = context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "hello")

    World.await_runs(context, @thread, ["completed"])
    root = World.project(context).root
    hook = Path.join(Mc.tmp_dir(context.mc, "claude-hooks"), "block.sh")

    File.write!(
      hook,
      "#!/bin/sh\nif grep -q #{sh(word)}; then echo #{sh(reason)} >&2; exit 2; fi\n"
    )

    File.chmod!(hook, 0o755)

    settings = %{
      "UserPromptSubmit" => [%{"hooks" => [%{"type" => "command", "command" => hook}]}]
    }

    File.mkdir_p!(Path.join(root, ".claude"))

    File.write!(
      Path.join([root, ".claude", "settings.json"]),
      JSON.encode!(%{"hooks" => settings})
    )

    Map.put(context, :current, @thread)
  end

  step "the thread shows Claude's notice {string}", %{args: [text]} = context do
    World.await_runs(context, @thread, ["completed", "completed"])

    assert [notice] =
             World.stream(context, @thread)
             |> StreamState.list("turn-item")
             |> Enum.filter(&(&1["type"] == "system_notice"))

    assert notice["message"] =~ text
    assert notice["status"] == "completed"
    Map.put(context, :notice, notice)
  end

  step "the notice is not shown a second time as Claude's answer", context do
    state = World.stream(context, @thread)
    [_, run] = World.runs(context, @thread)

    refute Enum.any?(
             StreamState.list(state, "turn-item"),
             &(&1["runId"] == run["id"] and &1["type"] == "assistant_message")
           )

    refute Enum.any?(World.replies(context, @thread), &(&1 == context.notice["message"]))
    context
  end

  step "the turn carries on", context do
    cond do
      context[:provider] == "pi" ->
        # Pi already carried on past what the step before this did to the turn.
        World.await_runs(context, context.thread, ["completed"])
        assert World.replies(context, context.thread) != []
        context

      context[:provider_log_failure] ->
        HalC2.Steps.Platform.Diagnostics.turn_carries_on(context)

      true ->
        turn_carries_on(context)
    end
  end

  defp turn_carries_on(context) do
    assert [%{"status" => "running"}] = World.runs(context, @thread)

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-after-fallback",
        "content" => [%{"type" => "text", "text" => "Carrying on"}]
      }
    })

    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed"])
    assert "Carrying on" in World.replies(context, @thread)
    context
  end

  step "Claude retries a failed API request", context do
    claude_says(context, %{
      "type" => "system",
      "subtype" => "api_retry",
      "uuid" => "retry-1",
      "attempt" => 1,
      "max_retries" => 5,
      "retry_delay_ms" => 2000,
      "error_status" => 529,
      "error" => "overloaded"
    })

    context
  end

  defp retry_items(state),
    do: for(%{"retry" => %{}} = item <- StreamState.list(state, "turn-item"), do: item)

  step "the turn's work log shows the retry with its attempt, the most attempts allowed and the wait before it",
       context do
    World.await_value(context, @thread, fn state ->
      match?(
        [
          %{
            "type" => "error",
            "title" => "Provider retry",
            "retry" => %{"attempt" => 1, "maxAttempts" => 5, "retryDelayMs" => 2000}
          }
        ],
        retry_items(state)
      )
    end)

    context
  end

  step "each later retry of that request updates the same entry", context do
    claude_says(context, %{
      "type" => "system",
      "subtype" => "api_retry",
      "uuid" => "retry-2",
      "attempt" => 2,
      "max_retries" => 5,
      "retry_delay_ms" => 4000,
      "error_status" => 529,
      "error" => "overloaded"
    })

    World.await_value(context, @thread, fn state ->
      match?([%{"retry" => %{"attempt" => 2, "retryDelayMs" => 4000}}], retry_items(state))
    end)

    assert length(retry_items(World.stream(context, @thread))) == 1

    # The result names the prompt it answers, as Claude's do, so it ends the user's turn
    # even before Claude reported starting it.
    claude_says(context, %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => false,
      "user_message_uuids" => [prompt_uuid(context)]
    })

    World.await_runs(context, @thread, ["completed"])
    context
  end

  # --- usage-limit pauses ------------------------------------------------------------------

  @windows %{
    "five hour" => "five_hour",
    "weekly" => "seven_day",
    "weekly Opus" => "seven_day_opus",
    "weekly Sonnet" => "seven_day_sonnet",
    "overage" => "overage"
  }

  defp refuse(context, type, resets_at) do
    info = %{"status" => "rejected", "rateLimitType" => type}
    info = if resets_at, do: Map.put(info, "resetsAt", resets_at), else: info
    claude_says(context, %{"type" => "rate_limit_event", "rate_limit_info" => info})
    context
  end

  defp wait_seconds(text) do
    parts = Regex.scan(~r/(\d+) (hours?|minutes?|seconds?)/, text)

    Enum.reduce(parts, 0, fn [_, n, unit], total ->
      factor =
        if(String.starts_with?(unit, "hour"),
          do: 3600,
          else: if(String.starts_with?(unit, "minute"), do: 60, else: 1)
        )

      total + String.to_integer(n) * factor
    end)
  end

  defp pause_notices(state) do
    for item <- StreamState.list(state, "turn-item"),
        item["type"] == "system_notice" and
          String.starts_with?(item["message"] || "", "Claude usage limit reached."),
        do: item
  end

  step ~r/^Claude is refused by its (?<window>.+) limit, which resets in (?<wait>.+)$/,
       %{args: [window, wait]} = context do
    refuse(context, @windows[window], System.system_time(:second) + wait_seconds(wait))
  end

  step ~r/^Claude is refused by its weekly limit, which (?<reset>has no reset time|should already have reset|resets more than 30 days from now)$/,
       %{args: [reset]} = context do
    resets_at =
      case reset do
        "has no reset time" -> nil
        "should already have reset" -> System.system_time(:second) - 3600
        "resets more than 30 days from now" -> System.system_time(:second) + 31 * 86_400
      end

    refuse(context, "seven_day", resets_at)
  end

  step "the thread says {string}", %{args: [text]} = context do
    World.await_value(context, @thread, fn state ->
      Enum.any?(pause_notices(state), &(&1["message"] == text))
    end)

    context
  end

  step "a Claude turn is paused on its five hour limit", context do
    context = running_turn(context)
    resets_at = System.system_time(:second) + 2400
    refuse(context, "five_hour", resets_at)

    World.await_value(context, @thread, fn state -> pause_notices(state) != [] end)
    Map.put(context, :five_hour_reset, resets_at)
  end

  step "Claude reports the same refusal again and a warning about its weekly limit",
       context do
    refuse(context, "five_hour", context.five_hour_reset)

    claude_says(context, %{
      "type" => "rate_limit_event",
      "rate_limit_info" => %{
        "status" => "allowed_warning",
        "rateLimitType" => "seven_day",
        "utilization" => 0.9
      }
    })

    # Both frames are in once the runtime has taken the next one.
    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the thread still shows one pause notice", context do
    assert length(pause_notices(World.stream(context, @thread))) == 1
    context
  end

  step "the warning adds no notice", context do
    assert [] ==
             for(
               item <- pause_notices(World.stream(context, @thread)),
               item["message"] =~ "7-day",
               do: item
             )

    context
  end

  # 14:00 and 18:00 on a fixed day, as the epochs Claude reports.
  defp at_o_clock(hour),
    do:
      DateTime.to_unix(%DateTime{
        year: 2026,
        month: 9,
        day: 24,
        hour: hour,
        minute: 0,
        second: 0,
        time_zone: "Etc/UTC",
        zone_abbr: "UTC",
        utc_offset: 0,
        std_offset: 0
      })

  step "Claude ends a turn refused by a limit that resets at 14:00 and another that resets at 18:00",
       context do
    context = running_turn(context)
    refuse(context, "five_hour", at_o_clock(14))
    refuse(context, "seven_day", at_o_clock(18))
    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => true})
    context
  end

  step "Claude ends a turn refused by a limit that resets at 14:00 and another with no reset time",
       context do
    context = running_turn(context)
    refuse(context, "five_hour", at_o_clock(14))
    refuse(context, "seven_day", nil)
    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => true})
    context
  end

  # Claude's refused answer repeats the window in its `api_error_params`; only the first
  # turn also sends the rate-limit event.
  defp refused_turn(context, event?) do
    context =
      if event? do
        running_turn(context)
      else
        context = World.send_turn(context, @thread, "wait again")

        World.await_provider_log(
          context,
          "claude",
          &(get_in(&1, ["in", "type"]) == "user" and inspect(&1) =~ "wait again")
        )

        context
      end

    info = %{"status" => "rejected", "rateLimitType" => "five_hour", "resetsAt" => at_o_clock(14)}

    if event?,
      do: claude_says(context, %{"type" => "rate_limit_event", "rate_limit_info" => info})

    claude_says(context, %{
      "type" => "assistant",
      "error" => "rate_limit",
      "api_error_params" => %{"rate_limit_info" => info},
      "message" => %{
        "id" => "m-limit-#{System.unique_integer([:positive])}",
        "content" => [%{"type" => "text", "text" => "You've hit your limit"}]
      }
    })

    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => true})
    context
  end

  step "a Claude turn was refused by a limit that resets at 14:00", context do
    context = refused_turn(context, true)
    World.await_runs(context, @thread, ["failed"])
    context
  end

  step "the user retries at once and Claude refuses it with the same limit", context do
    context = refused_turn(context, false)
    World.await_runs(context, @thread, ["failed", "failed"])
    context
  end

  step "the thread's reset time is still 14:00", context do
    World.await_row(
      World.thread_id(context, @thread),
      &(&1["lastErrorClass"] == "usage_limit" and
          &1["usageLimitResetAt"] == "2026-09-24T14:00:00.000Z")
    )

    items = StreamState.list(World.stream(context, @thread), "turn-item")

    assert [_, _] =
             for(
               %{"type" => "error", "failure" => %{"resetAt" => "2026-09-24T14:00:00.000Z"}} <-
                 items,
               do: true
             )

    context
  end

  step "the thread's reset time is 18:00", context do
    World.await_row(
      World.thread_id(context, @thread),
      &(&1["usageLimitResetAt"] == "2026-09-24T18:00:00.000Z")
    )

    context
  end

  step "the thread is marked as limited without a reset time", context do
    World.await_runs(context, @thread, ["failed"])

    World.await_row(
      World.thread_id(context, @thread),
      &(&1["lastErrorClass"] == "usage_limit" and &1["usageLimitResetAt"] == nil)
    )

    context
  end

  # --- a gateway's 503 --------------------------------------------------------------------

  # Claude reports a gateway's failure as an API error result; `body` is what the gateway said.
  defp gateway_503(context, body) do
    context = running_turn(context)
    text = "API Error: 503 " <> Jason.encode!(body)

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{"id" => "m-503", "content" => [%{"type" => "text", "text" => text}]}
    })

    claude_says(context, %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => true,
      "api_error_status" => 503,
      "terminal_reason" => "completed",
      "result" => text
    })

    context
  end

  defp rate_limit_body(message),
    do: %{"type" => "error", "error" => %{"type" => "rate_limit_error", "message" => message}}

  # The scenario's 13:00 is when the turn ends: the MC dates a cooldown from its own clock,
  # so the steps read reset times relative to the moment the turn was told to end.
  defp at_13_00(context), do: Map.put(context, :ended_from_s, System.system_time(:second))

  step ~r/^a Claude turn ends at 13:00 with a 503 rate_limit_error saying "\(reset after (?<cooldown>[^"]+)\)"$/,
       %{args: [cooldown]} = context do
    context
    |> at_13_00()
    |> gateway_503(rate_limit_body("All accounts rate limited (reset after #{cooldown})"))
    |> Map.put(:gateway_cooldown, cooldown)
  end

  # The same gateway failure, reported as the 429 it is rather than wrapped in a 503.
  # No `rate_limit_error` marker: a direct 429 must not need one.
  defp gateway_429(context, message), do: api_error_429(context, "API Error: 429 " <> message)

  defp api_error_429(context, text) do
    context = running_turn(context)

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{"id" => "m-429", "content" => [%{"type" => "text", "text" => text}]}
    })

    claude_says(context, %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => true,
      "api_error_status" => 429,
      "terminal_reason" => "completed",
      "result" => text
    })

    context
  end

  step ~r/^a Claude turn ends at 13:00 with a direct 429 API error saying "(?<text>[^"]+)"$/,
       %{args: [text]} = context do
    context |> at_13_00() |> gateway_429(text)
  end

  # A proxy (CLIProxyAPI) whose credentials are all cooling down says so, then nests the
  # last credential's error (Upstream #36642), as Claude reports it.
  defp proxy_429(context, outer),
    do:
      api_error_429(
        context,
        "API Error: Request rejected (429) · All credentials for model claude-opus-5-5 " <>
          "are cooling down" <> outer
      )

  step "a proxy reports that all credentials are cooling down with a reset only inside the last credential error",
       context do
    Map.put(context, :proxy_cooldown, " (last error: rate_limit_error (reset after 1h))")
  end

  step "Claude reports that limit", context do
    context |> at_13_00() |> proxy_429(context.proxy_cooldown)
  end

  step "Claude reports that all credentials are cooling down for 5 minutes with a nested last error resetting in an hour",
       context do
    context
    |> at_13_00()
    |> proxy_429(
      " (reset after 5m) (last error: All credentials for model upstream are cooling down " <>
        "(reset after 1h))"
    )
  end

  step "the pool's reset time remains unknown", context do
    World.await_runs(context, @thread, ["failed"])

    World.await_row(
      World.thread_id(context, @thread),
      &(&1["lastErrorClass"] == "usage_limit" and &1["usageLimitResetAt"] == nil)
    )

    items = StreamState.list(World.stream(context, @thread), "turn-item")

    assert %{"failure" => %{"class" => "usage_limit"} = failure} =
             Enum.find(items, &(&1["type"] == "error"))

    assert failure["resetAt"] == nil
    context
  end

  step "the pool's cooldown ends in 5 minutes", context do
    World.await_runs(context, @thread, ["failed"])

    row =
      World.await_row(
        World.thread_id(context, @thread),
        &(&1["lastErrorClass"] == "usage_limit" and is_binary(&1["usageLimitResetAt"]))
      )

    {:ok, reset_at, _} = DateTime.from_iso8601(row["usageLimitResetAt"])
    reset_s = DateTime.to_unix(reset_at)
    assert reset_s in (context.ended_from_s + 300)..(System.system_time(:second) + 300)
    context
  end

  # A turn already refused by a weekly window, then ended by a gateway's direct 429:
  # the cooldown joins the window instead of replacing it.
  defp gateway_429_after_refusal(context, resets_at) do
    context = running_turn(context)
    refuse(context, "seven_day", resets_at)
    text = "API Error: 429 (reset after 4m 6s)"

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{"id" => "m-429", "content" => [%{"type" => "text", "text" => text}]}
    })

    claude_says(context, %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => true,
      "api_error_status" => 429,
      "terminal_reason" => "completed",
      "result" => text
    })

    context
  end

  step "Claude ends a turn refused by a limit resetting in five hours and then by a gateway 429",
       context do
    resets_at = System.system_time(:second) + 5 * 3600

    context
    |> gateway_429_after_refusal(resets_at)
    |> Map.put(:window_reset_s, resets_at)
  end

  step "Claude ends a turn refused by a limit with no reset time and then by a gateway 429",
       context do
    gateway_429_after_refusal(context, nil)
  end

  step "the thread's reset time is the later window's", context do
    World.await_runs(context, @thread, ["failed"])

    row =
      World.await_row(
        World.thread_id(context, @thread),
        &(&1["lastErrorClass"] == "usage_limit" and is_binary(&1["usageLimitResetAt"]))
      )

    {:ok, reset_at, _} = DateTime.from_iso8601(row["usageLimitResetAt"])
    assert DateTime.to_unix(reset_at) == context.window_reset_s
    context
  end

  step ~r/^the thread is marked as limited with a reset time of (?<reset>[\d:]+)$/,
       %{args: [reset]} = context do
    [hour, minute, second] = reset |> String.split(":") |> Enum.map(&String.to_integer/1)
    cooldown = (hour - 13) * 3600 + minute * 60 + second
    World.await_runs(context, @thread, ["failed"])

    row =
      World.await_row(
        World.thread_id(context, @thread),
        &(&1["lastErrorClass"] == "usage_limit" and is_binary(&1["usageLimitResetAt"]))
      )

    {:ok, reset_at, _} = DateTime.from_iso8601(row["usageLimitResetAt"])
    reset_s = DateTime.to_unix(reset_at)
    assert reset_s in (context.ended_from_s + cooldown)..(System.system_time(:second) + cooldown)

    context |> Map.put(:limit_reset_s, reset_s) |> Map.put(:limited_row, row)
  end

  # A gateway's "API Error: <status> {json}" is the wire error, not Claude's words about
  # the limit, so it is not what the user or a delegating parent reads.
  step "the limit's message is not the gateway's raw error", context do
    World.await_runs(context, @thread, ["failed"])
    items = StreamState.list(World.stream(context, @thread), "turn-item")

    assert %{"failure" => %{"class" => "usage_limit", "message" => message}} =
             Enum.find(items, &(&1["type"] == "error"))

    refute message =~ "API Error"
    context
  end

  step "it resumes on its own then if resuming after usage limits is on", context do
    # The recovery reads the thread's row, with the stop dated to when the turn ended.
    row = context.limited_row
    stopped = DateTime.to_iso8601(DateTime.from_unix!(context.ended_from_s), :extended)
    thread = Map.put(row, "latestRunCompletedAt", stopped)

    assert %{"type" => "message.dispatch"} =
             HalC2.Orchestration.LimitRecovery.command(
               Map.put(thread, "limitRecovery", %{
                 "runId" => row["latestRunId"],
                 "resetAt" => row["usageLimitResetAt"],
                 "autoResume" => true
               }),
               true,
               (context.limit_reset_s + 1) * 1000
             )

    context
  end

  # A wake's gateway 503 arrives at 13:00 while the user's turn holds the thread, so the
  # wake's run, queued behind it, replays the result once that turn ends at 13:10.
  # `:claude_clock` is the MC's clock for the scenario.
  step ~r/^a Claude wake result saying "\(reset after (?<cooldown>[^"]+)\)" arrived at 13:00$/,
       %{args: [cooldown]} = context do
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, DateTime.to_unix(~U[2026-09-24 13:00:00Z]))
    World.put_app_env(:claude_clock, fn -> :atomics.get(clock, 1) end)

    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "claudeAgent", "hello")

    World.await_runs(context, @thread, ["completed"])
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    :ok = :sys.suspend(pid)
    text = "API Error: 503 " <> Jason.encode!(rate_limit_body("(reset after #{cooldown})"))

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{"id" => "m-wake", "content" => [%{"type" => "text", "text" => text}]}
    })

    claude_says(context, %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => true,
      "api_error_status" => 503,
      "terminal_reason" => "completed",
      "result" => text
    })

    # The user's run goes on the stream ahead of the wake's before the runtime reads
    # the wake, and the fake holds its turn ("wait") open.
    send_task = Task.async(fn -> World.post_message(context, @thread, "wait for me") end)
    World.await_value(context, @thread, fn _ -> length(World.runs(context, @thread)) == 2 end)
    :ok = :sys.resume(pid)
    Task.await(send_task)
    World.await_provider_log(context, "claude", fn _ -> length(user_messages(context)) == 2 end)
    Map.put(context, :claude_clock, clock)
  end

  step "its continuation starts at 13:10", context do
    :atomics.add(context.claude_clock, 1, 600)
    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed", "completed", "failed"])
    context
  end

  step "the thread's reset time is 13:04:06", context do
    World.await_row(
      World.thread_id(context, @thread),
      &(&1["lastErrorClass"] == "usage_limit" and
          &1["usageLimitResetAt"] == "2026-09-24T13:04:06.000Z")
    )

    context
  end

  step ~r/^a Claude turn ends with a 503 (?<error>that is not a rate_limit_error|rate_limit_error saying "\(reset after 0s\)"|rate_limit_error with a cooldown it cannot read)$/,
       %{args: [error]} = context do
    body =
      case error do
        "that is not a rate_limit_error" ->
          %{
            "type" => "error",
            "error" => %{"type" => "overloaded_error", "message" => "(reset after 5m)"}
          }

        ~s|rate_limit_error saying "(reset after 0s)"| ->
          rate_limit_body("All accounts rate limited (reset after 0s)")

        _ ->
          rate_limit_body("All accounts rate limited (reset after a while)")
      end

    context |> at_13_00() |> gateway_503(body)
  end

  step "Claude's latest rate-limit report allows requests", context do
    context = running_turn(context)

    claude_says(context, %{
      "type" => "rate_limit_event",
      "rate_limit_info" => %{"status" => "allowed", "rateLimitType" => "five_hour"}
    })

    Map.put(context, :turn_running, true)
  end

  step "the turn fails saying the context window is full and to run /compact or start a new thread",
       context do
    World.await_runs(context, @thread, ["failed"])
    items = StreamState.list(World.stream(context, @thread), "turn-item")

    assert %{"failure" => %{"class" => "provider_error", "message" => message}} =
             Enum.find(items, &(&1["type"] == "error"))

    assert message =~ "context window is full"
    assert message =~ "/compact"
    assert message =~ "new thread"
    context
  end

  step "the thread is not marked as limited", context do
    World.await_row(
      World.thread_id(context, @thread),
      &(&1["lastErrorClass"] == "provider_error" and &1["usageLimitResetAt"] == nil)
    )

    context
  end

  step "the run fails with a provider error and the thread is not marked as limited", context do
    World.await_runs(context, @thread, ["failed"])
    items = StreamState.list(World.stream(context, @thread), "turn-item")

    assert %{"failure" => %{"class" => "provider_error", "code" => "api_error_503"}} =
             Enum.find(items, &(&1["type"] == "error"))

    World.await_row(
      World.thread_id(context, @thread),
      &(&1["lastErrorClass"] != "usage_limit" and &1["usageLimitResetAt"] == nil)
    )

    context
  end

  # --- stopping a turn -----------------------------------------------------------------------

  defp stop_turn(context) do
    System.put_env("FAKE_CLAUDE_HOLD_INTERRUPT", "1")
    ExUnit.Callbacks.on_exit(fn -> System.delete_env("FAKE_CLAUDE_HOLD_INTERRUPT") end)
    context = running_turn(context)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, @thread)
      })

    context
  end

  step "a Claude turn is running a command", context do
    # A stop is settled by the MC itself soon after, as Claude never answers it.
    World.put_app_env(:claude_interrupt_timeout_ms, 300)
    System.put_env("FAKE_CLAUDE_HOLD_INTERRUPT", "1")
    ExUnit.Callbacks.on_exit(fn -> System.delete_env("FAKE_CLAUDE_HOLD_INTERRUPT") end)
    context = running_turn(context)

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-cmd",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "cmd-1",
            "name" => "Bash",
            "input" => %{"command" => "sleep 60"}
          }
        ]
      }
    })

    World.await_value(context, @thread, fn state ->
      Enum.any?(StreamState.list(state, "turn-item"), &(&1["type"] == "command_execution"))
    end)

    context
  end

  # Upstream #23807. The fake runs `npm run build` in the foreground until the turn is
  # stopped, and only queues a steer sent meanwhile, never taking it in.
  step "Claude is running a foreground command", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "run a foreground command")

    World.await_value(context, @thread, fn state ->
      Enum.any?(command_items(state), &(&1["input"] == "npm run build"))
    end)

    Map.put(context, :current, @thread)
  end

  # The steer is with Claude by the time its dispatch returns, ahead of the stop.
  step "the user stops the turn before Claude confirms it received the steer", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, @thread)
      })

    World.await_runs(context, @thread, ["interrupted"])
    context
  end

  step "the thread shows a notice quoting {string}", %{args: [text]} = context do
    notice =
      World.await_value(context, @thread, fn state ->
        Enum.find(
          StreamState.list(state, "turn-item"),
          &(&1["type"] == "system_notice" and &1["message"] =~ ~s("#{text}"))
        )
      end)

    assert notice["status"] == "completed"
    Map.put(context, :notice, notice)
  end

  step "the notice asks the user to send it again if it is needed", context do
    assert context.notice["message"] =~ "Send it again if you still need it."
    context
  end

  defp command_items(%HalC2.StreamState{} = state),
    do:
      state |> StreamState.list("turn-item") |> Enum.filter(&(&1["type"] == "command_execution"))

  defp command_items(context), do: command_items(World.stream(context, @thread))

  step "the command is recorded as interrupted, as Codex and Cursor record it", context do
    World.await_runs(context, @thread, ["interrupted"], 10_000)
    assert [%{"status" => "interrupted"}] = command_items(context)
    context
  end

  step "agents reading the thread are told it was interrupted, not that it failed", context do
    {:ok, result} =
      World.mcp_tool(
        context,
        @thread,
        "hal_c2_thread_read",
        %{"threadId" => World.thread_id(context, @thread)},
        "claudeAgent"
      )

    assert inspect(result) =~ "interrupted"
    refute Enum.any?(command_items(context), &(&1["status"] == "failed"))
    context
  end

  step "the user stopped a Claude turn while a tool was running", context do
    stop_turn(context)
  end

  step "Claude reports the turn as finished successfully but aborted", context do
    claude_says(context, %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => false,
      "terminal_reason" => "aborted_tools"
    })

    context
  end

  step "the run is interrupted, not completed", context do
    World.await_runs(context, @thread, ["interrupted"])
    context
  end

  # --- background work and a change of selection ---------------------------------------
  # The fake's "in the background" turn ends with a subagent (agent-1) and a command
  # (bash-1) still running. The thread runs on Opus 4.6, whose fast mode it left unset.
  defp left_running(context, model \\ "claude-opus-4-6", options \\ []) do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "survey in the background", %{
        "model" => model,
        "modelSelection" => %{
          "instanceId" => "claudeAgent",
          "model" => model,
          "options" => options
        }
      })

    World.await_runs(context, @thread, ["completed"])
    assert background_running?(context)
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    Map.merge(context, %{runtime: runtime, first_session: :sys.get_state(runtime).session})
  end

  defp background_running?(context) do
    state = World.stream(context, @thread)

    match?([%{"status" => "running"}], StreamState.list(state, "subagent")) and
      Enum.any?(
        command_items(context),
        &(&1["nativeItemRef"]["nativeId"] == "bash-1" and &1["status"] == "running")
      )
  end

  defp send_on(context, options, statuses, model \\ "claude-opus-4-6") do
    selection = %{
      "instanceId" => "claudeAgent",
      "model" => model,
      "options" => options
    }

    context = World.post_message(context, @thread, "and now?", %{"modelSelection" => selection})
    World.await_runs(context, @thread, statuses)
    context
  end

  # A change the running session cannot take (`HalC2.Claude.LiveSettings`): Haiku 4.5
  # runs without an effort, which only a new process can drop.
  defp send_restart(context, statuses), do: send_on(context, [], statuses, "claude-haiku-4-5")

  defp refused?(context) do
    [session] = StreamState.list(World.stream(context, @thread), "provider-session")
    session["lastError"] == HalC2.Orchestration.Handoff.left_busy_refusal()["message"]
  end

  defp untouched?(context) do
    background_running?(context) and
      :sys.get_state(context.runtime).session == context.first_session and
      Process.alive?(context.first_session)
  end

  # Upstream #16287: the refused message never reached Claude, so the next turn on the
  # same session carries it.
  step "a Claude thread whose background subagent is still working", context do
    left_running(context)
  end

  step "Claude refuses the user's next turn because of that work", context do
    context = send_restart(context, ["completed", "failed"])
    assert refused?(context)
    context
  end

  # Shared with migration.feature, whose thread was migrated (`context.migrated`).
  step "the user sends another message", context do
    cond do
      context[:migrated] -> HalC2.Steps.Orchestration.Migration.send_another(context)
      context[:provider] == "muse" -> HalC2.Test.FakeAcp.send_message(context, "hello again")
      true -> send_another(context)
    end
  end

  defp send_another(context) do
    selection = %{"instanceId" => "claudeAgent", "model" => "claude-opus-4-6", "options" => []}
    context = World.post_message(context, @thread, "what next?", %{"modelSelection" => selection})

    statuses =
      cond do
        context[:never_started] ->
          ["completed", "failed", "failed", "failed", "failed", "completed"]

        context[:refused_twice] ->
          ["completed", "failed", "failed", "failed", "completed"]

        true ->
          ["completed", "failed", "completed"]
      end

    World.await_runs(context, @thread, statuses)
    context
  end

  step "Claude resumes the same session", context do
    assert :sys.get_state(context.runtime).session == context.first_session
    assert length(for(%{"argv" => _} <- World.provider_log(context, "claude"), do: 1)) == 1
    context
  end

  step "it reads the messages it missed before the new one", context do
    assert [sent] =
             for(
               %{"in" => %{"type" => "user"} = message} <- World.provider_log(context, "claude"),
               text = inspect(message["message"]["content"]),
               text =~ "what next?",
               do: text
             )

    assert [{missed, _}, {new, _}] =
             Enum.map(["and now?", "what next?"], &:binary.match(sent, &1))

    assert missed < new
    context
  end

  step "Claude never starts a turn for the message after it", context do
    selection = %{"instanceId" => "claudeAgent", "model" => "claude-opus-4-6", "options" => []}

    context =
      World.post_message(context, @thread, "never start a turn", %{"modelSelection" => selection})

    World.await_runs(context, @thread, ["completed", "failed", "failed"])
    context
  end

  # The runs of #1735 before the one that was refused for no room: two prompts
  # Claude never starts, one it refuses for the background work, and a third it
  # never starts, handing the refused one over unconfirmed.
  step "Claude never starts a turn for the next two messages", context do
    selection = %{"instanceId" => "claudeAgent", "model" => "claude-opus-4-6", "options" => []}

    context =
      World.post_message(context, @thread, "never start a turn", %{"modelSelection" => selection})

    World.await_runs(context, @thread, ["completed", "failed"])

    context =
      World.post_message(context, @thread, "never start a turn", %{"modelSelection" => selection})

    World.await_runs(context, @thread, ["completed", "failed", "failed"])
    context
  end

  step "Claude refuses the message after those because of that work", context do
    context =
      send_restart(context, ["completed", "failed", "failed", "failed"])

    assert refused?(context)
    Map.put(context, :never_started, true)
  end

  step "Claude never starts a turn for the message after that either", context do
    selection = %{"instanceId" => "claudeAgent", "model" => "claude-opus-4-6", "options" => []}

    context =
      World.post_message(context, @thread, "never start a turn", %{"modelSelection" => selection})

    World.await_runs(context, @thread, ["completed", "failed", "failed", "failed", "failed"])
    context
  end

  step "Claude refuses the message after that because of that work too", context do
    selection = %{"instanceId" => "claudeAgent", "model" => "claude-haiku-4-5", "options" => []}
    context = World.post_message(context, @thread, "and then?", %{"modelSelection" => selection})
    World.await_runs(context, @thread, ["completed", "failed", "failed", "failed"])
    assert refused?(context)
    Map.put(context, :refused_twice, true)
  end

  step "it reads all three messages it missed, in order, before the new one", context do
    assert [sent | _] =
             for(
               %{"in" => %{"type" => "user"} = message} <- World.provider_log(context, "claude"),
               text = inspect(message["message"]["content"]),
               text =~ "what next?",
               do: text
             )

    at =
      Enum.map(
        ["and now?", "never start a turn", "and then?", "what next?"],
        &:binary.match(sent, &1)
      )

    refute :nomatch in at, sent
    assert at == Enum.sort(at), sent
    context
  end

  # The fake finishes "never start a turn" without a turn; "the turn fails with {string}"
  # (codex_steps.exs) reads the thread "Work".
  step "Claude ends a prompt as {word} without ever starting a turn for it",
       %{args: [ended]} = context do
    context
    |> World.fake_providers()
    |> World.launch_on("Work", "claudeAgent", "never start a turn (#{ended})")
  end

  step "the user sends a message Claude never starts a turn for", context do
    selection = %{"instanceId" => "claudeAgent", "model" => "claude-opus-4-6", "options" => []}

    context =
      World.post_message(context, @thread, "never start a turn", %{"modelSelection" => selection})

    World.await_runs(context, @thread, ["completed", "failed"])
    context
  end

  step "that message fails and the running background work is untouched", context do
    [session] = StreamState.list(World.stream(context, @thread), "provider-session")
    assert session["lastError"] =~ "never started a turn"
    assert untouched?(context)
    context
  end

  step "that message's run keeps room for what Claude said in it", context do
    assert [_, %{"status" => "failed"} = run] = World.runs(context, @thread)
    assert "The survey stopped" in World.replies(context, @thread)
    refute run["turnNeverStarted"]
    context
  end

  step "Claude has a message from before the MC recorded answers, not started yet", context do
    context =
      context
      |> World.fake_providers()
      # The fake takes the prompt and neither starts nor ends it.
      |> World.launch_on(@thread, "claudeAgent", "wait")

    World.await_value(context, @thread, &(StreamState.list(&1, "provider-turn") != []))
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    :ok = :sys.suspend(pid)

    # As v12 kept the turn.
    %{turn: %{prompt: prompt}} =
      :sys.replace_state(pid, &%{&1 | v: 12, turn: Map.delete(&1.turn, :answered)})

    Map.put(context, :older_turn, {pid, prompt.uuid})
  end

  step "the MC updates and Claude then ends that message without starting it", context do
    {pid, uuid} = context.older_turn
    :ok = :sys.change_code(pid, HalC2.Claude.ThreadRuntime, 12, nil)
    :ok = :sys.resume(pid)

    ended = %{"type" => "command_lifecycle", "command_uuid" => uuid, "state" => "completed"}
    send(pid, {:claude, :sys.get_state(pid).session, {:message, ended}})
    World.await_runs(context, @thread, ["failed"])
    context
  end

  step "that message's run keeps room for an answer", context do
    assert [run] = World.runs(context, @thread)
    refute run["turnNeverStarted"]
    context
  end

  step "the next message the user sends starts a turn as usual", context do
    context = World.post_message(context, "Work", "hello")
    World.await_runs(context, "Work", ["failed", "completed"])
    assert "Hello from claude" in World.replies(context, "Work")
    context
  end

  step "Claude has a background agent or shell still running", context do
    left_running(context)
  end

  step "the user sends a message on a different model or option", context do
    send_restart(context, ["completed", "failed"])
  end

  step "the send fails with a visible reason", context do
    assert refused?(context)
    # The message never reached Claude.
    refute Enum.any?(
             World.provider_log(context, "claude"),
             &(get_in(&1, ["in", "message", "content"]) == "and now?")
           )

    context
  end

  step "the running background work is untouched", context do
    assert untouched?(context)
    context
  end

  step "Stop still allows the change", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, @thread)
      })

    World.await_value(context, @thread, fn state ->
      match?(
        [%{"status" => status}] when status != "running",
        StreamState.list(state, "subagent")
      )
    end)

    context = send_restart(context, ["completed", "failed", "completed"])
    assert flag_value(last_argv(context), "--model") == "claude-haiku-4-5"
    context
  end

  step "a Claude thread has a command running in the background", context do
    left_running(context)
  end

  step "a follow-up arrives with fast mode off where the first turn left it unset", context do
    send_on(context, [%{"id" => "fastMode", "value" => false}], ["completed", "completed"])
  end

  step "the follow-up is accepted and the background command keeps running", context do
    assert "Hello from claude" in World.replies(context, @thread)
    assert untouched?(context)
    context
  end

  step "a real model or settings change is still refused while that command runs", context do
    context =
      send_restart(context, ["completed", "completed", "failed"])

    assert refused?(context)
    assert untouched?(context)
    context
  end

  # --- settings a running session takes (`HalC2.Claude.LiveSettings`) ------------------

  # Each change: the selection the work starts on, the one the message is sent on, and
  # the flag settings the running session takes (nil when it needs a new session).
  # Ultracode is an option of Opus 4.8 and thinking one of Haiku 4.5, so the work starts
  # once the change is known (`left_running/3`).
  @live_changes %{
    "the effort raised from high to ultracode" =>
      {{"claude-opus-4-8", [%{"id" => "effort", "value" => "high"}]},
       {"claude-opus-4-8", [%{"id" => "effort", "value" => "ultracode"}]},
       %{"effortLevel" => "xhigh", "ultracode" => true}},
    "fast mode turned on" =>
      {{"claude-opus-4-6", []}, {"claude-opus-4-6", [%{"id" => "fastMode", "value" => true}]},
       %{"fastMode" => true}},
    "another model with an effort" =>
      {{"claude-opus-4-6", [%{"id" => "effort", "value" => "high"}]},
       {"claude-sonnet-5", [%{"id" => "effort", "value" => "high"}]},
       %{"model" => "claude-sonnet-5[1m]"}},
    "thinking turned off" =>
      {{"claude-haiku-4-5", [%{"id" => "thinking", "value" => true}]},
       {"claude-haiku-4-5", [%{"id" => "thinking", "value" => false}]}, nil},
    "a model that has no effort, such as Haiku 4.5" =>
      {{"claude-opus-4-6", [%{"id" => "effort", "value" => "high"}]}, {"claude-haiku-4-5", []},
       nil}
  }

  # Opus 4.8 needs a newer Claude Code than the fake's own 2.1.0.
  step "Claude has a background agent or workflow still running", context do
    context = World.fake_providers(context)
    File.write!(Path.join(context.fakes.dir, "claude.version"), "2.1.200")
    World.put_os_env("FAKE_CLAUDE_VERSION", "2.1.200")
    World.reset_provider_caches()
    context
  end

  step ~r/^the user sends a message with (?<change>the effort raised from high to ultracode|fast mode turned on|another model with an effort|thinking turned off|a model that has no effort, such as Haiku 4\.5)$/,
       %{args: [change]} = context do
    {{from, from_options}, {to, to_options}, flags} = Map.fetch!(@live_changes, change)
    context = left_running(context, from, from_options)
    statuses = if flags, do: ["completed", "completed"], else: ["completed", "failed"]
    context = send_on(context, to_options, statuses, to)
    Map.put(context, :live_flags, flags)
  end

  # Every set of flag settings Claude's session was sent.
  defp flag_changes(context) do
    for %{"in" => %{"type" => "control_request", "request" => request}} <-
          World.provider_log(context, "claude"),
        request["subtype"] == "apply_flag_settings",
        do: request["settings"]
  end

  defp argv_count(context),
    do: Enum.count(World.provider_log(context, "claude"), &Map.has_key?(&1, "argv"))

  step "Claude's running session takes the change for that turn", context do
    assert flag_changes(context) == [context.live_flags]
    assert "Hello from claude" in World.replies(context, @thread)
    assert argv_count(context) == 1
    context
  end

  # Codex's, left by a turn that ended: `HalC2.Steps.Composer.GoalCommand` says how.
  step "the background work keeps running", context do
    case context do
      %{background_kept: kept} -> kept.(context)
      _ -> assert untouched?(context)
    end

    context
  end

  # Upstream #22272: the fake's init reports the model a custom binary runs, not the
  # one the thread picked.
  step "a running Claude thread whose session runs the model its claude binary chose",
       context do
    World.put_os_env("FAKE_CLAUDE_RUNS_MODEL", "custom-claude-model")
    gate = Path.join(context.mc.home, "flags-fail")
    World.put_os_env("FAKE_CLAUDE_FLAGS_FAIL", gate)

    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "hello", %{"model" => "claude-opus-4-6"})

    World.await_runs(context, @thread, ["completed"])
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))

    Map.merge(context, %{
      runtime: runtime,
      first_session: :sys.get_state(runtime).session,
      flags_fail: gate
    })
  end

  step "the user changes only the effort or fast mode and sends a message", context do
    send_on(
      context,
      [%{"id" => "effort", "value" => "max"}, %{"id" => "fastMode", "value" => true}],
      ["completed", "completed"]
    )
  end

  step "Claude's session takes the new effort or fast mode", context do
    assert flag_changes(context) == [%{"effortLevel" => "max", "fastMode" => true}]
    assert :sys.get_state(context.runtime).session == context.first_session
    context
  end

  step "the session's model is not set again", context do
    refute Enum.any?(flag_changes(context), &Map.has_key?(&1, "model"))
    assert argv_count(context) == 1
    context
  end

  # The change fails during a turn, which goes on as it was; the next change carries
  # the model again, as the session may have taken part of the failed one.
  step "after a failed change the model is set again with the next change", context do
    context = World.post_message(context, @thread, "leave a tool pending")

    World.await_state(context, @thread, fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(&1["type"] == "command_execution" and &1["status"] == "running")
      )
    end)

    File.write!(context.flags_fail, "")
    select(context, "claude-opus-4-6", [%{"id" => "effort", "value" => "low"}])
    assert :sys.get_state(context.runtime).launch[:unsure] == true
    refute File.exists?(context.flags_fail)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, @thread)
      })

    World.await_runs(context, @thread, ["completed", "completed", "interrupted"])

    send_on(context, [%{"id" => "effort", "value" => "medium"}], [
      "completed",
      "completed",
      "interrupted",
      "completed"
    ])

    assert List.last(flag_changes(context)) == %{
             "model" => "claude-opus-4-6[1m]",
             "effortLevel" => "medium",
             "fastMode" => false,
             "ultracode" => false
           }

    assert :sys.get_state(context.runtime).session == context.first_session
    context
  end

  # The composer's switch: the thread's selection, which a running turn takes. The
  # runtime is told without waiting, so reading its state waits for it to take it.
  defp select(context, model, options) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.model-selection.set",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread),
        "modelSelection" => %{
          "instanceId" => "claudeAgent",
          "model" => model,
          "options" => options
        }
      })

    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    :sys.get_state(runtime)
    context
  end

  # The fake's turn calls Bash and the call runs on, reading what it is sent meanwhile.
  defp running_on(context, model, options) do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "leave a tool pending", %{
        "model" => model,
        "modelSelection" => %{
          "instanceId" => "claudeAgent",
          "model" => model,
          "options" => options
        }
      })

    World.await_state(context, @thread, fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(&1["type"] == "command_execution" and &1["status"] == "running")
      )
    end)

    [run] = World.runs(context, @thread)
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))

    Map.merge(context, %{
      active_run: run["id"],
      runtime: runtime,
      first_session: :sys.get_state(runtime).session
    })
  end

  # Upstream #34563. Opus 4.6 has no extra high effort; Sonnet 5 has.
  step "a Claude turn is running at high effort", context do
    running_on(context, "claude-sonnet-5", [%{"id" => "effort", "value" => "high"}])
  end

  step "the user switches the effort to extra high", context do
    select(context, "claude-sonnet-5", [%{"id" => "effort", "value" => "xhigh"}])
  end

  step "the running turn continues at extra high effort", context do
    state = :sys.get_state(context.runtime)
    assert state.turn.ids.run == context.active_run
    assert state.turn.launch.effort == "xhigh"
    assert state.session == context.first_session
    assert flag_changes(context) == [%{"effortLevel" => "xhigh"}]
    assert [%{"status" => "running"}] = World.runs(context, @thread)
    context
  end

  # Upstream #34564. The turn runs at high effort, which the steer keeps: dropping it
  # needs a new process. Haiku 5.5 needs Claude Code 2.1.293.
  step "a Claude turn is running on Claude Sonnet 5.5", context do
    context
    |> World.fake_providers(claude_version: "2.1.293")
    |> running_on("claude-sonnet-5-5", [%{"id" => "effort", "value" => "high"}])
  end

  step "the user switches to Claude Haiku 5.5 and steers with \"what model are you?\"",
       context do
    World.send_turn(context, @thread, "what model are you?", %{
      "modelSelection" => %{
        "instanceId" => "claudeAgent",
        "model" => "claude-haiku-5-5",
        "options" => [%{"id" => "effort", "value" => "high"}]
      },
      "dispatchMode" => %{"type" => "steer_active", "targetRunId" => context.active_run}
    })
  end

  step "the steer is answered by Claude Haiku 5.5", context do
    World.await_runs(context, @thread, ["completed"])
    assert "I am claude-haiku-5-5[1m]" in World.replies(context, @thread)
    assert flag_changes(context) == [%{"model" => "claude-haiku-5-5[1m]"}]
    assert :sys.get_state(context.runtime).session == context.first_session
    context
  end

  step "Claude calls EnterPlanMode during a turn on a thread whose mode is not plan", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "enter plan mode yourself")

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the user sends the next turn", context do
    context = World.post_message(context, @thread, "which mode")
    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  step "Claude can edit again and the subagents it starts do not inherit plan mode", context do
    # The session runs in the thread's own mode again, which its subagents start in.
    assert "mode bypassPermissions" in World.replies(context, @thread)
    refute "mode plan" in World.replies(context, @thread)
    context
  end

  step "ExitPlanMode still captures the plan as a proposed plan and denies the tool", context do
    context = World.post_message(context, @thread, "make a plan")
    state = World.await_runs(context, @thread, ["completed", "completed", "completed"])

    assert [%{"markdown" => "# Plan\n- do it"}] =
             Enum.filter(StreamState.list(state, "plan"), &(&1["kind"] == "proposed_plan"))

    refute Enum.any?(StreamState.list(state, "turn-item"), &(&1["toolName"] == "ExitPlanMode"))

    assert Enum.any?(
             World.provider_log(context, "claude"),
             &match?(
               %{"in" => %{"response" => %{"response" => %{"behavior" => "deny"}}}},
               &1
             )
           )

    context
  end

  step "the user stopped a running Claude turn", context do
    World.put_app_env(:claude_interrupt_timeout_ms, 300)
    stop_turn(context)
  end

  # The settle deadline is not under test: Claude records the turn well within it.
  step "the user stopped a running Claude turn, leaving Claude its 10 seconds to stop",
       context do
    stop_turn(context)
  end

  step "Claude has not ended the turn after 10 seconds", context do
    # The settle deadline is shortened for the scenario; Claude never answers.
    assert [%{"status" => active}] = World.runs(context, @thread)
    assert active in ["running", "interrupted"]
    context
  end

  step "Claude records the interrupted turn within three seconds", context do
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    session = :sys.get_state(runtime).session

    claude_says(context, %{
      "type" => "result",
      "subtype" => "error_during_execution",
      "is_error" => true,
      "terminal_reason" => "aborted_streaming",
      "session_id" => "fake-session-1"
    })

    Map.merge(context, %{runtime: runtime, stopped_session: session})
  end

  step "the session closes only after that record", context do
    World.await_runs(context, @thread, ["interrupted"])
    # Claude's own record settled the run, so its session was never closed under it.
    assert Process.alive?(context.stopped_session)
    assert :sys.get_state(context.runtime).session == context.stopped_session
    context
  end

  step "the thread's next message continues the same conversation", context do
    context = World.post_message(context, @thread, "hello")
    World.await_runs(context, @thread, ["interrupted", "completed"], 10_000)
    assert "Hello from claude" in World.replies(context, @thread)
    # The same Claude process, and so the same conversation, answered it.
    assert :sys.get_state(context.runtime).session == context.stopped_session
    context
  end

  step "the run is interrupted anyway", context do
    World.await_runs(context, @thread, ["interrupted"], 10_000)
    context
  end

  step "Claude's process ends without reporting the turn", context do
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    session = :sys.get_state(runtime).session
    ref = Process.monitor(session)
    Process.exit(session, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    context
  end

  step "it is not reported as a failed turn", context do
    state = World.stream(context, @thread)

    assert [] ==
             for(item <- StreamState.list(state, "turn-item"), item["type"] == "error", do: item)

    assert [%{"status" => "interrupted"}] = StreamState.list(state, "run")
    context
  end

  # --- approvals ------------------------------------------------------------------------

  # A permission request as the CLI sends it, straight to the runtime.
  defp claude_asks(context, id, tool, input, request_context \\ %{}) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))

    send(
      pid,
      {:claude, :sys.get_state(pid).session, {:permission, id, tool, input, request_context}}
    )

    context
  end

  # Claude sends the subagent it knows as task-agent-7 `message` with tool call `tool`,
  # registers the task under `description`, and the subagent answers.
  defp send_to_subagent(context, tool, message, description) do
    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-#{tool}",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => tool,
            "name" => "SendMessage",
            "input" => %{"to" => "task-agent-7", "message" => message}
          }
        ]
      }
    })

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_started",
      "task_id" => "task-agent-7",
      "tool_use_id" => tool,
      "description" => description,
      "task_type" => "local_agent",
      "is_backgrounded" => true
    })

    claude_says(context, %{
      "type" => "user",
      "message" => %{
        "role" => "user",
        "content" => [
          %{"type" => "tool_result", "tool_use_id" => tool, "content" => "Message delivered"}
        ]
      }
    })

    claude_says(context, %{
      "type" => "assistant",
      "parent_tool_use_id" => tool,
      "message" => %{
        "id" => "m-sub-#{tool}",
        "content" => [%{"type" => "text", "text" => "The tests pass"}]
      }
    })

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-agent-7",
      "tool_use_id" => tool,
      "status" => "completed",
      "summary" => "The tests pass"
    })
  end

  defp flush_runtime(context) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    :sys.get_state(pid)
    context
  end

  defp tool_input(tool) do
    cond do
      tool == "Bash" -> %{"command" => "npm test"}
      tool in ["Glob", "Grep"] -> %{"pattern" => "lib/**/*.ex"}
      tool == "LS" -> %{"path" => "lib"}
      true -> %{"file_path" => "lib/shop.ex"}
    end
  end

  step ~r/^Claude asks to use (?<tools>.+)$/, %{args: [tools]} = context do
    %{instance: instance, fields: fields} = context.pending_launch

    context =
      context
      |> Map.delete(:pending_launch)
      |> World.launch_on(@thread, instance, "wait for me", fields)

    World.await_running(context, @thread)
    World.await_provider_log(context, "claude", &(get_in(&1, ["in", "type"]) == "user"))

    tools =
      if tools == "a tool HAL-C2 does not know",
        do: ["Frobnicate"],
        else: tools |> String.split(~r/, | or /)

    context =
      tools
      |> Enum.with_index(1)
      |> Enum.reduce(context, fn {tool, i}, context ->
        claude_asks(context, "perm-kind-#{i}", tool, tool_input(tool))
      end)

    World.await_value(context, @thread, fn state ->
      length(StreamState.list(state, "runtime-request")) == length(tools)
    end)

    context
  end

  step ~r/^the user is asked for permission to (?<permission>.+)$/,
       %{args: [permission]} = context do
    kind =
      %{
        "run a command" => "command",
        "change files" => "file-change",
        "read files" => "file-read"
      }[
        permission
      ]

    requests = StreamState.list(World.stream(context, @thread), "runtime-request")
    assert requests != []
    assert Enum.all?(requests, &(&1["kind"] == kind)), inspect(requests)
    context
  end

  step "Claude asks to run the command {string}", %{args: [command]} = context do
    %{instance: instance, fields: fields} = context.pending_launch

    context =
      context
      |> Map.delete(:pending_launch)
      |> World.launch_on(@thread, instance, "wait for me", fields)

    World.await_running(context, @thread)
    World.await_provider_log(context, "claude", &(get_in(&1, ["in", "type"]) == "user"))
    claude_asks(context, "perm-name-1", "Bash", %{"command" => command})
    Map.put(context, :request, World.await_request(context, @thread))
  end

  defp approval_prompt(context, native) do
    World.stream(context, @thread)
    |> StreamState.list("turn-item")
    |> Enum.find(&(&1["id"] == "turn-item:approval:#{native}"))
    |> Kernel.||(%{})
    |> Map.get("prompt")
  end

  step "the approval reads {string}", %{args: [text]} = context do
    World.await_value(context, @thread, fn _state ->
      approval_prompt(context, "perm-name-1") == text
    end)

    context
  end

  step "a longer summary is cut at 400 characters", context do
    long = String.duplicate("x", 500)
    claude_asks(context, "perm-name-2", "Bash", %{"command" => long})

    World.await_value(context, @thread, fn _state ->
      approval_prompt(context, "perm-name-2") == "Bash: " <> String.duplicate("x", 400)
    end)

    context
  end

  # The waiting approval is the PermissionModes steps' Given, on their "Work" thread.
  @work_thread "Work"

  step "the user cancels the approval", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @work_thread),
        "requestId" => context.request["id"],
        "decision" => "cancel"
      })

    context
  end

  step "Claude is told the user cancelled the tool", context do
    World.await_provider_log(context, "claude", fn entry ->
      get_in(entry, ["in", "response", "response", "message"]) ==
        "User cancelled tool execution." and
        get_in(entry, ["in", "response", "response", "interrupt"]) == true
    end)

    context
  end

  step "the turn is interrupted instead of carrying on without the tool", context do
    World.await_runs(context, @work_thread, ["interrupted"])
    refute "denied" in World.replies(context, @work_thread)
    context
  end

  # --- web search and read images -----------------------------------------------------------

  step "Claude searches the web for {string}", %{args: [query]} = context do
    context = running_turn(context)

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-web",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "web-1",
            "name" => "WebSearch",
            "input" => %{"query" => query}
          }
        ]
      }
    })

    claude_says(context, %{
      "type" => "user",
      "message" => %{
        "role" => "user",
        "content" => [
          %{
            "type" => "tool_result",
            "tool_use_id" => "web-1",
            "content" => "done",
            "is_error" => false
          }
        ]
      },
      "tool_use_result" => %{
        "query" => query,
        "durationSeconds" => 1.5,
        "results" => [
          %{
            "tool_use_id" => "srv-1",
            "content" => [
              %{"title" => "Tax rates explained", "url" => "https://example.com/tax"},
              %{"title" => "Rates for 2026", "url" => "https://example.com/2026"}
            ]
          }
        ]
      }
    })

    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the search step shows the query", context do
    item =
      World.stream(context, @thread)
      |> StreamState.list("turn-item")
      |> Enum.find(&(&1["type"] == "web_search"))

    assert item["patterns"] == ["tax rates 2026"]
    Map.put(context, :web_item, item)
  end

  step "it lists the titles and addresses of the pages found", context do
    assert context.web_item["results"] == [
             %{"title" => "Tax rates explained", "url" => "https://example.com/tax"},
             %{"title" => "Rates for 2026", "url" => "https://example.com/2026"}
           ]

    context
  end

  step "Claude reads the image {string} in the workspace", %{args: [path]} = context do
    context = running_turn(context)

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-read",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "read-1",
            "name" => "Read",
            "input" => %{"file_path" => path}
          }
        ]
      }
    })

    claude_says(context, %{
      "type" => "user",
      "message" => %{
        "role" => "user",
        "content" => [
          %{
            "type" => "tool_result",
            "tool_use_id" => "read-1",
            "content" => "image",
            "is_error" => false
          }
        ]
      }
    })

    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the tool call carries the image's path so the client can show it", context do
    item =
      World.stream(context, @thread)
      |> StreamState.list("turn-item")
      |> Enum.find(&(&1["toolName"] == "Read"))

    assert item["viewedImagePath"] == "docs/mock.png"
    context
  end

  # --- notebook edits ------------------------------------------------------------------------

  # Claude's NotebookEdit names its file `notebook_path`, never `file_path`.
  step "Claude edits the notebook {string} with its NotebookEdit tool",
       %{args: [path]} = context do
    context = running_turn(context)

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-notebook",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "tool-notebook",
            "name" => "NotebookEdit",
            "input" => %{"notebook_path" => path, "cell_id" => "c1", "new_source" => "print(1)"}
          }
        ]
      }
    })

    claude_says(context, %{
      "type" => "user",
      "message" => %{
        "content" => [
          %{
            "type" => "tool_result",
            "tool_use_id" => "tool-notebook",
            "content" => "Updated cell c1"
          }
        ]
      }
    })

    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed"])
    context
  end

  defp file_changes(context) do
    for item <- StreamState.list(World.stream(context, @thread), "turn-item"),
        item["type"] == "file_change",
        do: item
  end

  step "the timeline shows a file change to {string}", %{args: [path]} = context do
    assert [%{"fileName" => ^path}] = file_changes(context)
    context
  end

  # A client's Open diff asks for the file the change names.
  step "opening its diff opens {string}", %{args: [path]} = context do
    refute Enum.any?(file_changes(context), &(inspect(&1) =~ "NotebookEdit result"))
    assert Enum.all?(file_changes(context), &(&1["fileName"] == path))
    context
  end

  # --- questions ------------------------------------------------------------------------------

  defp questions(context) do
    World.stream(context, @thread)
    |> StreamState.list("turn-item")
    |> Enum.find_value(& &1["questions"])
  end

  step "Claude asks two questions and the second has no heading", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "claudeAgent", "ask two")

    Map.put(context, :request, World.await_request(context, @thread))
  end

  step "the second question is headed {string}", %{args: [header]} = context do
    assert [%{"header" => "Color"}, %{"header" => ^header}] = questions(context)
    context
  end

  step "Claude asked a question that allows several answers", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "claudeAgent", "ask multi")

    context = Map.put(context, :request, World.await_request(context, @thread))
    assert [%{"multiSelect" => true} = question] = questions(context)
    Map.put(context, :question, question)
  end

  step "the user picks {string} and {string}", %{args: [first, second]} = context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => context.request["id"],
        "answers" => %{context.question["id"] => [first, second]}
      })

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "Claude asks a question with a choice {string} that has a blank description",
       %{args: [label]} = context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "claudeAgent", "ask skip")

    context = Map.put(context, :request, World.await_request(context, @thread))
    [question] = questions(context)

    assert %{"label" => ^label, "description" => ^label} =
             Enum.find(question["options"], &(&1["label"] == label))

    Map.put(context, :question, question)
  end

  step "the user picks {string}", %{args: [label]} = context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => context.request["id"],
        "answers" => %{context.question["id"] => label}
      })

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the run does not fail", context do
    assert ["completed"] = context |> World.runs(@thread) |> Enum.map(& &1["status"])
    context
  end

  step "Claude asks a question whose option {string} has a preview", %{args: [label]} = context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "claudeAgent", "ask preview")

    World.await_request(context, @thread)
    Map.put(context, :option, label)
  end

  # What a client subscribed to the thread renders the question from.
  step "the question the clients receive carries the preview of {string}",
       %{args: [label]} = context do
    [question] = questions(context)
    options = Map.new(question["options"], &{&1["label"], &1})
    assert options[label]["preview"] == "```sql\nCREATE TABLE orders (id serial);\n```"
    refute Map.has_key?(options["SQLite"], "preview")
    context
  end

  # --- messages sent mid-turn (send_to_user) ------------------------------------------------

  step "Claude has a Markdown draft the user needs to review during a turn", context do
    paragraph = String.duplicate("Every client now shows the whole draft, not a summary. ", 40)

    draft =
      "# Release notes\n\n" <>
        paragraph <>
        "\n\n- Threads move between machines\n- Drafts arrive whole\n\n```sh\nmise run mc\n```"

    context |> World.fake_providers() |> Map.put(:draft, draft)
  end

  step "Claude sends it with send_to_user before asking a question", context do
    context =
      World.launch_on(context, @thread, "claudeAgent", "draft then ask\n" <> context.draft)

    Map.put(context, :request, World.await_request(context, @thread))
  end

  step "the user sees the complete draft above the question", context do
    stream = World.stream(context, @thread)
    items = StreamState.list(stream, "turn-item")
    question = Enum.find(items, & &1["questions"])
    sent = Enum.filter(items, &(&1["type"] == "assistant_message"))

    # The draft is Claude's own text, whole, and comes before the question; the question
    # itself stays only the question.
    assert [%{"text" => text, "messageId" => message_id} = draft] = sent
    assert text == context.draft
    assert draft["ordinal"] < question["ordinal"]
    assert StreamState.fetch(stream, "message", message_id)["text"] == context.draft

    refute Enum.any?(items, &(&1["providerToolName"] == "mcp__hal-c2__send_to_user"))
    assert [%{"question" => "Should I post the draft above?"}] = question["questions"]
    context
  end

  step "Claude receives {string} as the answer", %{args: [answer]} = context do
    assert ~s(answered {"What should we add?": "#{answer}"}) in World.replies(context, @thread)
    context
  end

  # --- task lists -------------------------------------------------------------------------------

  defp todo_plans(context) do
    World.stream(context, @thread)
    |> StreamState.list("plan")
    |> Enum.filter(&(&1["kind"] == "todo_list"))
    |> Enum.sort_by(& &1["id"])
  end

  step "Claude writes a task list with a finished step, a step in progress and a step not started",
       context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "todo three")

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "Claude writes its task list twice in one turn", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "todo twice")

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the thread shows one task list with the latest steps", context do
    assert [%{"status" => "active", "steps" => steps}] = todo_plans(context)
    assert Enum.map(steps, & &1["status"]) == ["completed", "completed", "running"]
    context
  end

  step "the task list shows the three steps as completed, running and pending", context do
    assert [%{"status" => "active", "steps" => steps}] = todo_plans(context)
    assert Enum.map(steps, & &1["status"]) == ["completed", "running", "pending"]
    context
  end

  step "the list is completed once every step is completed", context do
    context = World.post_message(context, @thread, "todo done")
    World.await_runs(context, @thread, ["completed", "completed"])

    assert Enum.any?(
             todo_plans(context),
             &(&1["status"] == "completed" and
                 Enum.all?(&1["steps"], fn step -> step["status"] == "completed" end))
           )

    context
  end

  step "Claude's task list still has unfinished steps", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "todo done")

    World.await_runs(context, @thread, ["completed"])
    context = World.post_message(context, @thread, "todo")
    World.await_runs(context, @thread, ["completed", "completed"])
    assert Enum.any?(todo_plans(context), &(&1["status"] == "active"))
    context
  end

  step "Claude writes a new task list", context do
    context = World.post_message(context, @thread, "todo three")
    World.await_runs(context, @thread, ["completed", "completed", "completed"])
    context
  end

  step "the earlier list is marked superseded", context do
    assert Enum.any?(todo_plans(context), &(&1["status"] == "superseded"))
    context
  end

  step "a list that had already completed stays completed", context do
    assert Enum.any?(todo_plans(context), &(&1["status"] == "completed"))
    context
  end

  # --- Claude 5's task tools ---------------------------------------------------------------------

  # The built-in instance with its own Claude home, where Claude keeps its task lists, and
  # its own variables.
  defp task_instance(context, vars) do
    home = Mc.tmp_dir(context.mc, "claude-tasks-home")
    context = World.fake_providers(context)

    context =
      write_settings(context, fn settings ->
        put_in(settings, [Access.key("providerInstances", %{}), "claudeAgent"], %{
          "driver" => "claudeAgent",
          "enabled" => true,
          "config" => %{"homePath" => home},
          "environment" =>
            Enum.map(vars, fn {name, value} ->
              %{"name" => name, "value" => value, "sensitive" => false}
            end)
        })
      end)

    Map.put(context, :claude_home, home)
  end

  # Claude calls task tool `name` and reports `output`: a structured result, or the text
  # alone, as a subagent's call (under `opts[:parent]`) returns it.
  defp task_call(context, id, name, input, output, opts \\ []) do
    under = if parent = opts[:parent], do: %{"parent_tool_use_id" => parent}, else: %{}

    claude_says(
      context,
      Map.merge(under, %{
        "type" => "assistant",
        "message" => %{
          "id" => "m-#{id}",
          "content" => [%{"type" => "tool_use", "id" => id, "name" => name, "input" => input}]
        }
      })
    )

    result = %{
      "type" => "tool_result",
      "tool_use_id" => id,
      "content" => if(is_binary(output), do: output, else: "Task tool finished."),
      "is_error" => opts[:error] == true
    }

    user =
      Map.merge(under, %{
        "type" => "user",
        "message" => %{"role" => "user", "content" => [result]}
      })

    claude_says(
      context,
      if(is_map(output), do: Map.put(user, "tool_use_result", output), else: user)
    )

    context
  end

  # Claude creates task `id` and saves it where it keeps the session's task list. In the
  # thread's first session: the runtime learns the session when Claude says it started
  # one (which sets the provider thread's native session), and frames sent before that
  # would overtake it.
  defp task_created(context, id, subject) do
    session =
      World.await_value(context, @thread, fn state ->
        state
        |> StreamState.list("provider-thread")
        |> Enum.find_value(&get_in(&1, ["nativeThreadRef", "nativeId"]))
      end)

    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    assert :sys.get_state(pid).session_id == session
    dir = Path.join([context.claude_home, "tasks", session])
    File.mkdir_p!(dir)

    task = %{"id" => id, "subject" => subject, "description" => "", "status" => "pending"}
    File.write!(Path.join(dir, "#{id}.json"), JSON.encode!(task))

    task_call(context, "task-create-#{id}", "TaskCreate", %{"subject" => subject}, %{
      "task" => %{"id" => id, "subject" => subject}
    })
  end

  # The steps of the thread's newest active task list, once the runtime has handled
  # what Claude said.
  defp task_steps(context) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    _ = :sys.get_state(pid)

    for %{"status" => "active"} = plan <- todo_plans(context),
        step <- plan["steps"],
        do: {step["id"], step["text"], step["status"]}
  end

  defp claude_ends_turn(context) do
    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    context
  end

  step "the Claude instance turns on Claude's task tools in its environment variables",
       context do
    task_instance(context, %{"CLAUDE_CODE_ENABLE_TODO_TOOLS" => "1"})
  end

  step "a Claude 5 model creates tasks, updates one to in progress and lists them", context do
    context =
      context
      |> running_turn()
      |> task_call("t1", "TaskCreate", %{"subject" => "Inspect the logs"}, %{
        "task" => %{"id" => "1", "subject" => "Inspect"}
      })
      |> task_call("t2", "TaskCreate", %{"subject" => "Fix the bug"}, %{
        "task" => %{"id" => "2", "subject" => "Fix the bug"}
      })
      |> task_call("t3", "TaskUpdate", %{"taskId" => "1", "status" => "in_progress"}, %{
        "success" => true,
        "taskId" => "1",
        "updatedFields" => ["status"]
      })

    assert task_steps(context) == [
             {"task-1", "Inspect", "running"},
             {"task-2", "Fix the bug", "pending"}
           ]

    context
    |> task_call("t4", "TaskList", %{}, %{
      "tasks" => [
        %{"id" => "1", "subject" => "Inspect", "status" => "in_progress", "blockedBy" => []},
        %{"id" => "2", "subject" => "Fix the bug", "status" => "completed", "blockedBy" => []}
      ]
    })
    |> claude_ends_turn()
    |> tap(&World.await_runs(&1, @thread, ["completed"]))
  end

  step "the thread's task list shows those tasks with their status", context do
    assert task_steps(context) == [
             {"task-1", "Inspect", "running"},
             {"task-2", "Fix the bug", "completed"}
           ]

    start = Enum.find(World.provider_log(context, "claude"), &Map.has_key?(&1, "argv"))
    assert start["env"]["CLAUDE_CODE_ENABLE_TODO_TOOLS"] == "1"
    context
  end

  # The fake makes these task calls itself, after it says which session it is in: frames
  # the test sent the runtime could overtake that, and a runtime started by the restart
  # knows its session only from it.
  step "Claude's task list has three tasks", context do
    context =
      context
      |> task_instance(%{})
      |> World.launch_on(@thread, "claudeAgent", "create tasks: Inspect, Fix, Test")
      |> Map.put(:thread, @thread)

    World.await_runs(context, @thread, ["completed"])
    assert [{_, "Inspect", _}, {_, "Fix", _}, {_, "Test", _}] = task_steps(context)
    context
  end

  step "Claude adds a fourth task", context do
    context = World.post_message(context, @thread, "create tasks: Deploy")
    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  step "the task list shows all four tasks", context do
    assert [
             {"task-1", "Inspect", "pending"},
             {"task-2", "Fix", "pending"},
             {"task-3", "Test", "pending"},
             {"task-4", "Deploy", "pending"}
           ] = task_steps(context)

    context
  end

  step "a Claude thread has a task list", context do
    context =
      context
      |> task_instance(%{})
      |> running_turn()
      |> task_created("1", "Inspect")
      |> task_created("2", "Fix")

    assert [{"task-1", "Inspect", "pending"}, {"task-2", "Fix", "pending"}] = task_steps(context)
    context
  end

  step "a Claude subagent adds a task and finishes another", context do
    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-agent-tasks",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "agent-tasks",
            "name" => "Agent",
            "input" => %{"description" => "Helper", "prompt" => "Help with the tasks"}
          }
        ]
      }
    })

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_started",
      "task_id" => "task-agent-tasks",
      "tool_use_id" => "agent-tasks",
      "description" => "Helper",
      "task_type" => "local_agent"
    })

    context
    |> task_call(
      "sub-create",
      "TaskCreate",
      %{"subject" => "Write docs", "description" => "Document the fix"},
      "Task #3 created successfully: Write docs",
      parent: "agent-tasks"
    )
    |> task_call(
      "sub-update",
      "TaskUpdate",
      %{"taskId" => "1", "status" => "completed"},
      "Updated task #1 status",
      parent: "agent-tasks"
    )
  end

  step "the thread's task list shows the added task and the finished one", context do
    assert task_steps(context) == [
             {"task-1", "Inspect", "completed"},
             {"task-2", "Fix", "pending"},
             {"task-3", "Write docs", "pending"}
           ]

    context
  end

  step "a task change that failed leaves the list as it was", context do
    before = task_steps(context)
    update = %{"taskId" => "2", "status" => "completed"}

    context
    |> task_call("sub-failed", "TaskUpdate", update, "Task not found",
      parent: "agent-tasks",
      error: true
    )
    # A hook that blocks the call answers in text, without the error flag.
    |> task_call("sub-blocked", "TaskUpdate", update, "Blocked by a hook", parent: "agent-tasks")
    |> task_call("root-failed", "TaskUpdate", update, %{"success" => false, "taskId" => "2"})

    assert task_steps(context) == before
    context
  end

  # --- background commands and subagents ----------------------------------------------------------

  step "Claude runs a long command as a background task", context do
    context = running_turn(context)

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-bash",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "bash-9",
            "name" => "Bash",
            "input" => %{"command" => "npm run build", "run_in_background" => true}
          }
        ]
      }
    })

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_started",
      "task_id" => "task-bash-9",
      "tool_use_id" => "bash-9",
      "task_type" => "local_bash",
      "is_backgrounded" => true,
      "description" => "Build"
    })

    claude_says(context, %{
      "type" => "user",
      "message" => %{
        "role" => "user",
        "content" => [
          %{
            "type" => "tool_result",
            "tool_use_id" => "bash-9",
            "content" => "Command running in background with ID: task-bash-9",
            "is_error" => false
          }
        ]
      }
    })

    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed"])

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-bash-9",
      "tool_use_id" => "bash-9",
      "status" => "completed",
      "summary" => "Build finished"
    })

    context
  end

  step "the thread shows the command and its output", context do
    World.await_value(context, @thread, fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(&1["type"] == "command_execution" and &1["input"] == "npm run build" and
            &1["status"] == "completed" and &1["output"] == "Build finished")
      )
    end)

    context
  end

  step "no child thread or subagent is created for it", context do
    assert StreamState.list(World.stream(context, @thread), "subagent") == []
    context
  end

  # As Claude Code 2.1 sends it: a foreground command's task, then, on its timeout, the
  # move to the background and a result that names the task it became.
  step "Claude's command outlives its timeout and goes on in the background", context do
    context = running_turn(context)

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-check",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "check-1",
            "name" => "Bash",
            "input" => %{"command" => "cargo check", "timeout" => 600_000}
          }
        ]
      }
    })

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_started",
      "task_id" => "task-check-1",
      "tool_use_id" => "check-1",
      "task_type" => "local_bash",
      "is_backgrounded" => false,
      "description" => "Check"
    })

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_updated",
      "task_id" => "task-check-1",
      "patch" => %{"is_backgrounded" => true}
    })

    claude_says(context, %{
      "type" => "user",
      "message" => %{
        "role" => "user",
        "content" => [
          %{
            "type" => "tool_result",
            "tool_use_id" => "check-1",
            "content" =>
              "Command did not complete within its 600s timeout and was moved to the " <>
                "background (ID: task-check-1).",
            "is_error" => false
          }
        ]
      },
      "tool_use_result" => %{
        "stdout" => "",
        "backgroundTaskId" => "task-check-1",
        "timedOutAfterMs" => 600_000
      }
    })

    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the command still runs after the turn, as background work Claude can wait on",
       context do
    id = World.thread_id(context, @thread)

    assert %{"status" => "running"} =
             context
             |> World.stream(@thread)
             |> StreamState.list("turn-item")
             |> Enum.find(&(&1["input"] == "cargo check"))

    assert {:ok, ["task-check-1"]} =
             HalC2.Claude.ThreadRuntime.await_background(id, ["task-check-1"], true)

    World.await_row(id, &match?([%{"awaited" => true}], &1["pendingBackgroundTasks"]))
    context
  end

  step "Claude reports the moved command ended", context do
    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-check-1",
      "tool_use_id" => "check-1",
      "status" => "completed",
      "summary" => "Check passed"
    })

    # Claude answers the notice in a turn of its own, which the held notice waits for.
    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-check-done",
        "content" => [%{"type" => "text", "text" => "The check passed"}]
      }
    })

    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  step "the command ends with what Claude reported", context do
    World.await_value(context, @thread, fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(&1["input"] == "cargo check" and &1["status"] == "completed" and
            &1["output"] == "Check passed")
      )
    end)

    context
  end

  defp subagent_notification(context, status, summary) do
    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-agent-1",
      "tool_use_id" => "agent-1",
      "status" => status,
      "summary" => summary
    })

    context
  end

  step ~r/^Claude reports the subagent (?<reported>completed with a result|stopped|ended any other way)$/,
       %{args: [reported]} = context do
    case reported do
      "completed with a result" -> subagent_notification(context, "completed", "3 files")
      "stopped" -> subagent_notification(context, "stopped", "")
      "ended any other way" -> subagent_notification(context, "killed", "")
    end
  end

  step ~r/^the subagent is (?<status>completed|cancelled|failed|interrupted)$/,
       %{args: [status]} = context do
    World.await_value(context, @thread, fn state ->
      match?([%{"status" => ^status}], StreamState.list(state, "subagent"))
    end)

    context
  end

  # --- background work when Claude's process ends --------------------------------------

  # Its process lingers a second once its stdin closes, as Claude finishing its
  # background work does; a process reads that as it starts.
  step "Claude launched a subagent in the background", context do
    World.put_env("FAKE_CLAUDE_EXIT_DELAY", "1")
    background_subagent(context)
  end

  step "Claude launched a subagent in the background and the launching turn completed",
       context do
    background_subagent(context)
  end

  # Between turns the stop closes the thread's process, which lingers.
  step "the user stopped the turn", context do
    stop = Task.async(fn -> stop_thread(context) end)
    World.await_provider_log(context, "claude", &Map.has_key?(&1, "eof"))
    Map.put(context, :stop, stop)
  end

  step "the next turn starts a new Claude process before the old one has exited", context do
    [%{"pid" => old}] = claude_processes(context)
    assert alive?(old)
    context = World.post_message(context, @thread, "hello")
    Task.await(context.stop, 10_000)
    World.await_runs(context, @thread, ["completed", "completed"])
    assert [_, _] = claude_processes(context)
    Map.put(context, :old_process, old)
  end

  step "the old process exits", context do
    refute alive?(context.old_process)
    context
  end

  step "the thread can show that it is awaiting input", context do
    assert Enum.all?(World.runs(context, @thread), &(&1["status"] == "completed"))
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    assert %{turn: nil, work: work} = :sys.get_state(runtime)
    assert work == %{}
    context
  end

  step ~r/^Claude's process (?<ends>exits unexpectedly|is stopped by the user) without reporting the subagent finished$/,
       %{args: [ends]} = context do
    case ends do
      "exits unexpectedly" ->
        [%{"pid" => pid}] = claude_processes(context)
        {_, 0} = System.cmd("kill", ["-9", to_string(pid)])

      "is stopped by the user" ->
        stop_thread(context)
    end

    context
  end

  defp stop_thread(context),
    do:
      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "run.interrupt",
          "threadId" => World.thread_id(context, @thread)
        })

  defp background_subagent(context) do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "survey in the background")

    World.await_runs(context, @thread, ["completed"])

    assert [%{"status" => "running"}] =
             StreamState.list(World.stream(context, @thread), "subagent")

    context
  end

  # The fake Claude processes started in the scenario, oldest first: their OS pids.
  defp claude_processes(context),
    do: Enum.filter(World.provider_log(context, "claude"), &Map.has_key?(&1, "argv"))

  defp alive?(os_pid), do: File.exists?("/proc/#{os_pid}")

  # --- a nested subagent that finishes before its wake's run (Upstream #23561) ----------

  # Claude reacts to the survey by itself and the survey launches a subagent of its
  # own, all while the runtime is held: the wake ends, and the user's message is sent
  # before the runtime is let go, so the user's run comes first and the wake's run,
  # which replays the nested launch, queues behind it.
  step "a background Claude subagent launched a subagent of its own while the thread was idle",
       context do
    context = background_subagent(context)
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))

    [survey] =
      for {tool, %{sub: %{}}} <- :sys.get_state(pid).work, do: tool

    :ok = :sys.suspend(pid)
    session = :sys.get_state(pid).session
    says = &send(pid, {:claude, session, {:message, &1}})

    says.(%{
      "type" => "assistant",
      "message" => %{
        "id" => "m-wake",
        "content" => [%{"type" => "text", "text" => "The survey is under way"}]
      }
    })

    says.(%{
      "type" => "assistant",
      "parent_tool_use_id" => survey,
      "message" => %{
        "id" => "s-nested",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "agent-nested",
            "name" => "Agent",
            "input" => %{
              "description" => "Count the files",
              "prompt" => "Count the files",
              "run_in_background" => true
            }
          }
        ]
      }
    })

    says.(%{
      "type" => "system",
      "subtype" => "task_started",
      "task_id" => "task-agent-nested",
      "tool_use_id" => "agent-nested",
      "description" => "Count the files",
      "task_type" => "local_agent",
      "is_backgrounded" => true
    })

    says.(%{"type" => "result", "subtype" => "success", "is_error" => false})
    Map.merge(context, %{runtime: pid, survey: survey})
  end

  step "the nested subagent finished during a later user turn", context do
    done = length(World.runs(context, @thread))
    send = Task.async(fn -> World.post_message(context, @thread, "wait for the survey") end)
    World.await_value(context, @thread, &(length(StreamState.list(&1, "run")) == done + 1))
    :ok = :sys.resume(context.runtime)
    Task.await(send, 10_000)
    assert %{turn: %{}, wake: %{open: false, buffer: [_ | _]}} = :sys.get_state(context.runtime)

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-agent-nested",
      "tool_use_id" => "agent-nested",
      "status" => "completed",
      "summary" => "There are 3 files"
    })

    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed", "completed", "completed"], 10_000)
    context
  end

  step "another subagent finishing wakes the thread", context do
    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-#{context.survey}",
      "tool_use_id" => context.survey,
      "status" => "completed",
      "summary" => "The repo holds a server"
    })

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-survey-done",
        "content" => [%{"type" => "text", "text" => "The survey is done"}]
      }
    })

    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, List.duplicate("completed", 4), 10_000)
    context
  end

  step "the nested subagent is shown as completed", context do
    subagents = StreamState.list(World.stream(context, @thread), "subagent")
    assert %{"status" => "completed"} = Enum.find(subagents, &(&1["title"] == "Count the files"))
    assert Enum.all?(subagents, &(&1["status"] == "completed")), inspect(subagents)
    context
  end

  # --- a subagent Claude resumes by itself while the parent is idle (Upstream #23831) ---

  # The fake's "start a self-resuming survey" turn launches a background subagent whose
  # own turn ends while its command runs on: Claude reports it completed and wakes the
  # parent, which answers. The gates "subagent-resumes" and "subagent-done" let it go on.
  step "a background subagent reported completion while waiting", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "start a self-resuming survey")

    World.await_runs(context, @thread, ["completed", "completed"], 10_000)

    state =
      World.await_state(context, @thread, fn state ->
        match?(
          [%{"status" => "completed", "result" => "Waiting on the build"}],
          StreamState.list(state, "subagent")
        )
      end)

    [subagent] = StreamState.list(state, "subagent")
    World.await_row(World.thread_id(context, @thread), &(&1["pendingBackgroundTasks"] == []))
    Map.put(context, :subagent, subagent)
  end

  step "Claude resumes it under its original task while the parent is idle", context do
    assert Enum.all?(World.runs(context, @thread), &(&1["status"] == "completed"))
    World.open_gate(context, "subagent-resumes")

    # Its progress is the last thing Claude reports, after its Bash call.
    World.await_value(context, @thread, fn state ->
      match?([%{"progress" => "Running the tests"}], StreamState.list(state, "subagent"))
    end)

    context
  end

  step "the same subagent shows as running in the thread and lineage with live progress",
       context do
    state = World.stream(context, @thread)
    %{"id" => id, "childThreadId" => child_id} = context.subagent

    assert [%{"id" => ^id, "childThreadId" => ^child_id} = subagent] =
             StreamState.list(state, "subagent")

    assert %{"status" => "running", "completedAt" => nil, "result" => nil} = subagent
    assert %{"status" => "running"} = subagent_item(state, subagent)
    assert %{"status" => "running"} = StreamState.get(state, "node")[id]

    # Its parent keeps showing it as background work, as for any subagent still running.
    World.await_row(
      World.thread_id(context, @thread),
      &match?([%{"taskType" => "subagent"}], &1["pendingBackgroundTasks"])
    )

    assert Enum.all?(World.runs(context, @thread), &(&1["status"] == "completed"))

    # Its own thread, still the parent's subagent, shows the call it is making now.
    child = World.await_stream(child_id, &(running?(mix_test_call(&1)) && &1))

    assert %{"lineage" => %{"parentThreadId" => parent}} =
             StreamState.get(child, "thread")[child_id]

    assert parent == World.thread_id(context, @thread)
    context
  end

  step "it settles as that same subagent when it completes again", context do
    World.open_gate(context, "subagent-done")
    %{"id" => id, "childThreadId" => child_id} = context.subagent

    state =
      World.await_state(context, @thread, fn state ->
        match?(
          [%{"status" => "completed", "result" => "The survey is done"}],
          StreamState.list(state, "subagent")
        )
      end)

    assert [%{"id" => ^id, "childThreadId" => ^child_id} = subagent] =
             StreamState.list(state, "subagent")

    assert %{"status" => "completed"} = subagent_item(state, subagent)
    World.await_row(World.thread_id(context, @thread), &(&1["pendingBackgroundTasks"] == []))

    child = HalC2.Streams.Server.state(HalC2.Streams.ensure(child_id))
    assert %{"status" => "completed", "output" => "12 tests, 0 failures"} = mix_test_call(child)

    assert [{"user_message", "List what is in the repo"} | _] =
             for(
               %{"type" => type} = item <-
                 Enum.sort_by(StreamState.list(child, "turn-item"), & &1["ordinal"]),
               type in ["user_message", "assistant_message"],
               do: {type, item["text"]}
             )

    # The resume sent the subagent no message of its own.
    assert [_] =
             Enum.filter(StreamState.list(child, "turn-item"), &(&1["type"] == "user_message"))

    # Claude wakes the parent for its end, as for any background subagent's.
    World.await_runs(context, @thread, List.duplicate("completed", 3), 10_000)
    context
  end

  defp mix_test_call(child),
    do: Enum.find(StreamState.list(child, "turn-item"), &(&1["input"] == "mix test"))

  defp running?(%{"status" => "running"}), do: true
  defp running?(_item), do: false

  # --- notices wait for Claude's pending tools (Upstream #15892) -------------------------

  # The fake's turn calls Bash (tool-pending-1) and the call runs on.
  step "Claude has a tool call pending", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "leave a tool pending")

    World.await_state(context, @thread, fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(&1["type"] == "command_execution" and &1["status"] == "running")
      )
    end)

    [run] = World.runs(context, @thread)
    Map.merge(context, %{thread: @thread, active_run: run["id"]})
  end

  # Its delegated task's child (a Codex thread) is steered to its answer.
  step "a delegated task finishes while the run is active", context do
    input = %{
      "task" => "wait for it",
      "mode" => "async",
      "target" => %{"providerInstanceId" => "codex"}
    }

    # The tool finds its caller by the thread's sidebar row.
    World.await_row(World.thread_id(context, @thread), & &1)

    assert {:ok, %{"taskId" => task_id}} =
             World.mcp_tool(context, @thread, "delegate_task", input, "claudeAgent")

    task = fn state -> StreamState.get(state, "subagent")[task_id] end
    child = World.await_state(context, @thread, &task.(&1)) |> task.()
    context = put_in(context, [:threads, "delegated child"], child["childThreadId"])
    World.await_runs(context, "delegated child", ["running"])
    World.send_turn(context, "delegated child", "say Done")
    World.await_state(context, @thread, &(task.(&1)["status"] == "completed"))
    Map.put(context, :notice, &(get_in(&1, ["delegatedCompletion", "taskIds"]) == [task_id]))
  end

  # A schedule bound to the thread, run now as it would be when it comes due.
  step "a scheduled prompt comes due while the run is active", context do
    Mc.ensure(HalC2.ScheduledTasks)
    Mc.ensure(HalC2.Flows.Supervisor)
    [run] = World.runs(context, @thread)

    {:ok, %{"task" => %{"id" => id}}} =
      HalC2.ScheduledTasks.upsert(%{
        "title" => "Check the build",
        "prompt" => "Check the build",
        "enabled" => false,
        "schedule" => %{"type" => "interval", "everyMs" => 3_600_000},
        "projectId" => World.project(context).id,
        "threadId" => World.thread_id(context, @thread),
        "workspaceStrategy" => %{"type" => "root"},
        "modelSelection" => run["modelSelection"],
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    {:ok, _} = HalC2.ScheduledTasks.run_now(%{"id" => id})
    Map.put(context, :notice, &(&1["scheduledTaskId"] == id))
  end

  step "the notice is queued and delivered after the active run ends", context do
    notice = fn state -> Enum.find(StreamState.list(state, "message"), context.notice) end
    state = World.await_state(context, @thread, &(notice.(&1) != nil))
    message = notice.(state)

    assert [%{"id" => active, "status" => "running"}, %{"status" => "queued"} = queued] =
             World.runs(context, @thread)

    assert active == context.active_run
    assert queued["userMessageId"] == message["id"]

    claude_says(context, %{
      "type" => "user",
      "message" => %{
        "role" => "user",
        "content" => [
          %{"type" => "tool_result", "tool_use_id" => "tool-pending-1", "content" => "ok"}
        ]
      }
    })

    claude_says(context, %{"type" => "result", "subtype" => "success", "result" => "Tests pass"})

    World.await_state(context, @thread, fn state ->
      match?(
        [%{"status" => "completed"}, %{"status" => status}] when status != "queued",
        StreamState.list(state, "run") |> Enum.sort_by(& &1["ordinal"])
      )
    end)

    World.await_provider_log(context, "claude", fn entry ->
      get_in(entry, ["in", "type"]) == "user" and
        inspect(get_in(entry, ["in", "message", "content"])) =~
          String.slice(message["text"], 0, 20)
    end)

    context
  end

  step "the user steers the run", context do
    World.send_turn(context, @thread, "Look at this instead", %{
      "dispatchMode" => %{"type" => "steer_active", "targetRunId" => context.active_run}
    })
  end

  step "the steer goes in at once", context do
    World.await_provider_log(context, "claude", &(get_in(&1, ["in", "priority"]) == "now"))
    state = World.await_runs(context, @thread, ["completed"])

    assert Enum.any?(
             StreamState.list(state, "message"),
             &(&1["role"] == "assistant" and &1["text"] =~ "steered: Look at this instead")
           )

    context
  end

  step ~r/^(?<sender>another agent|the MC) steers the run$/, %{args: [sender]} = context do
    World.send_turn(context, @thread, "Look at this instead", %{
      "createdBy" => %{"another agent" => "agent", "the MC" => "system"}[sender],
      "creationSource" => "server",
      "dispatchMode" => %{"type" => "steer_active", "targetRunId" => context.active_run}
    })
  end

  step "the steer is sent for Claude's next tool boundary", context do
    World.await_provider_log(context, "claude", fn entry ->
      get_in(entry, ["in", "priority"]) == "next" and
        inspect(get_in(entry, ["in", "message", "content"])) =~ "Look at this instead"
    end)

    refute Enum.any?(
             World.provider_log(context, "claude"),
             &(get_in(&1, ["in", "priority"]) == "now")
           )

    context
  end

  step "the tool call Claude has pending is not cancelled", context do
    items = StreamState.list(World.stream(context, @thread), "turn-item")
    assert %{"status" => status} = Enum.find(items, &(&1["type"] == "command_execution"))
    assert status != "cancelled"
    context
  end

  step "the tool call Claude did not run shows as cancelled, not as denied permission",
       context do
    items = StreamState.list(World.stream(context, @thread), "turn-item")
    assert %{"status" => "cancelled"} = Enum.find(items, &(&1["type"] == "command_execution"))
    context
  end

  # --- a wake turn keeps the thread working (Upstream ClaudeAdapterV2 continuations) -----

  # The fake's first turn leaves a background command (task task-build-1) running, and
  # the thread waits on it as `hal_c2_background_wait` makes it.
  step "a Claude thread waiting on a background command", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "background commands: build")

    World.await_runs(context, @thread, ["completed"])
    id = World.thread_id(context, @thread)

    assert {:ok, ["task-build-1"]} =
             HalC2.Claude.ThreadRuntime.await_background(id, ["task-build-1"], true)

    World.await_row(id, &match?([_], &1["pendingBackgroundTasks"]))
    context
  end

  # Claude says the command ended, then answers it in a turn of its own.
  step "the command finishes and Claude begins reacting", context do
    id = World.thread_id(context, @thread)
    flush_rows()

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-build-1",
      "tool_use_id" => "build-1",
      "status" => "completed",
      "summary" => "The build passed"
    })

    # Claude thinks before it answers: the sidebar row in the meantime.
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, id)
    _ = :sys.get_state(pid)
    :ok = HalC2.Streams.flush_shell(id)
    context = Map.put(context, :meantime, World.row(context, @thread))

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-build-done",
        "content" => [%{"type" => "text", "text" => "The build passed"}]
      }
    })

    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    idle = first_idle_row(id)
    World.await_runs(context, @thread, ["completed", "completed"])
    Map.put(context, :idle, idle)
  end

  # The row while Claude thinks still holds the command; the stream may fold the rows
  # of quick commits into one, so the rest is checked on the first row that shows the
  # thread idle after the notice: by then the wake's run, the thread's last, has ended.
  step "the thread never leaves working in between", context do
    assert context.meantime["pendingBackgroundTasks"] != [], inspect(context.meantime)
    wake = List.last(World.runs(context, @thread))
    assert %{"latestRunId" => latest, "status" => "completed"} = context.idle
    assert latest == wake["id"], inspect(context.idle)

    assert Enum.any?(
             StreamState.list(World.stream(context, @thread), "turn-item"),
             &(&1["input"] == "run build" and &1["status"] == "completed")
           )

    context
  end

  # The hold on the notice runs out (`:claude_notice_hold_ms`) without Claude answering:
  # the deadline's message is sent at once.
  step "the command finishes and Claude does not answer it", context do
    id = World.thread_id(context, @thread)

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-build-1",
      "tool_use_id" => "build-1",
      "status" => "completed",
      "summary" => "The build passed"
    })

    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, id)
    assert [_] = :sys.get_state(pid).notices
    send(pid, {:release_notices, "task-build-1"})
    context
  end

  # The notice is held for Claude's answer when the user stops the thread.
  step "the command finishes and the user stops the thread before Claude answers it",
       context do
    id = World.thread_id(context, @thread)

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-build-1",
      "tool_use_id" => "build-1",
      "status" => "completed",
      "summary" => "The build passed"
    })

    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, id)
    assert [_] = :sys.get_state(pid).notices
    stop_thread(context)
    context
  end

  step "the command ends and the thread settles", context do
    World.await_row(
      World.thread_id(context, @thread),
      &(&1["activeRunId"] == nil and &1["pendingBackgroundTasks"] == [])
    )

    World.await_value(context, @thread, fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(&1["input"] == "run build" and &1["status"] == "completed" and
            &1["output"] == "The build passed")
      )
    end)

    assert ["completed"] = Enum.map(World.runs(context, @thread), & &1["status"])
    context
  end

  defp flush_rows do
    receive do
      {:hal_c2_shell, {:rows, _, _}} -> flush_rows()
    after
      0 -> :ok
    end
  end

  # The first row the shell sends this process that shows the thread idle.
  defp first_idle_row(id) do
    receive do
      {:hal_c2_shell, {:rows, _, changed}} ->
        case List.keyfind(changed, id, 0) do
          {^id, {_kind, %{"activeRunId" => nil, "pendingBackgroundTasks" => []} = row}} -> row
          _ -> first_idle_row(id)
        end
    after
      10_000 -> flunk("the thread never settled")
    end
  end

  step "Claude launches a subagent in the background and the launch returns at once",
       context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "survey in the background")

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the subagent stays running until Claude reports it finished", context do
    assert [%{"status" => "running"}] =
             StreamState.list(World.stream(context, @thread), "subagent")

    subagent_notification(context, "completed", "3 files")

    World.await_value(context, @thread, fn state ->
      match?([%{"status" => "completed"}], StreamState.list(state, "subagent"))
    end)

    context
  end

  step "a Claude subagent completed with {string}", %{args: [result]} = context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "survey in the background")

    World.await_runs(context, @thread, ["completed"])
    subagent_notification(context, "completed", result)

    World.await_value(context, @thread, fn state ->
      match?(
        [%{"status" => "completed", "result" => ^result}],
        StreamState.list(state, "subagent")
      )
    end)

    context
  end

  step "Claude sends that subagent another message", context do
    context = World.post_message(context, @thread, "wait and resume it")
    World.await_running(context, @thread)

    World.await_provider_log(
      context,
      "claude",
      &(get_in(&1, ["in", "message", "content"]) == "wait and resume it")
    )

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-send",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "send-1",
            "name" => "SendMessage",
            "input" => %{"to" => "task-agent-1", "message" => "Also check the tests"}
          }
        ]
      }
    })

    context
  end

  step "the subagent is running again without its earlier result", context do
    state =
      World.await_value(context, @thread, fn state ->
        case StreamState.list(state, "subagent") do
          [%{"status" => "running"} = sub] -> sub
          _ -> false
        end
      end)

    assert state["result"] in [nil, ""]

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-agent-1",
      "tool_use_id" => "send-1",
      "status" => "completed",
      "summary" => "The tests pass"
    })

    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  step "a progress report for it arrives afterwards", context do
    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_progress",
      "task_id" => "task-agent-1",
      "tool_use_id" => "agent-1",
      "summary" => "Still going"
    })

    flush_runtime(context)
  end

  step "the subagent stays completed with {string}", %{args: [result]} = context do
    assert [%{"status" => "completed", "result" => ^result}] =
             StreamState.list(World.stream(context, @thread), "subagent")

    context
  end

  # --- wakes --------------------------------------------------------------------------------------

  defp user_messages(context) do
    for %{"in" => %{"type" => "user"}} = entry <- World.provider_log(context, "claude"),
        do: entry
  end

  step "Claude answered a finished background task by itself after a turn ended", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "claudeAgent", "hello")

    World.await_runs(context, @thread, ["completed"])

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-wake",
        "content" => [%{"type" => "text", "text" => "The build passed"}]
      }
    })

    context
  end

  step "the thread runs a turn for that work", context do
    World.await_value(context, @thread, fn _state ->
      match?([_, %{"status" => "running"}], World.runs(context, @thread))
    end)

    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  step "the run shows what Claude already wrote", context do
    assert "The build passed" in World.replies(context, @thread)
    context
  end

  step "Claude is sent no new message for it", context do
    assert length(user_messages(context)) == 1
    context
  end

  step "the thread is asked to run a turn for work Claude did by itself", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "claudeAgent", "hello")

    World.await_runs(context, @thread, ["completed"])
    [run] = World.runs(context, @thread)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "commandId" => "command:claude-wake:#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread),
        "messageId" => "message:wake-#{System.unique_integer([:positive])}",
        "text" => "Background task completed.",
        "attachments" => [],
        "modelSelection" => run["modelSelection"],
        "dispatchMode" => %{"type" => "queue_after_active"},
        "createdBy" => "agent",
        "creationSource" => "provider",
        "providerWake" => true,
        "notification" => %{
          "source" => %{"kind" => "background_task"},
          "outcome" => "updated",
          "summary" => "Background activity updated"
        }
      })

    context
  end

  step "Claude wrote nothing for it", context do
    context
  end

  step "the run completes without asking Claude anything", context do
    World.await_runs(context, @thread, ["completed", "completed"], 10_000)
    assert length(user_messages(context)) == 1
    context
  end

  # A wake whose subagent finished and that Claude never opened: the thread asks for its
  # run, which has nothing of Claude's to wait on and ends at once (rather than after
  # the two minutes upstream waits for Claude to begin).
  step "a Claude thread is woken by a background subagent finishing", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "survey in the background")

    World.await_runs(context, @thread, ["completed"])

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-agent-1",
      "tool_use_id" => "agent-1",
      "status" => "completed",
      "summary" => "Survey done"
    })

    flush_runtime(context)
    [run] = World.runs(context, @thread)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "commandId" => "command:claude-wake:#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, @thread),
        "messageId" => "message:wake-#{System.unique_integer([:positive])}",
        "text" => "Background task completed.",
        "attachments" => [],
        "modelSelection" => run["modelSelection"],
        "dispatchMode" => %{"type" => "queue_after_active"},
        "createdBy" => "agent",
        "creationSource" => "provider",
        "providerWake" => true,
        "notification" => %{
          "source" => %{"kind" => "background_task"},
          "outcome" => "updated",
          "summary" => "Background activity updated"
        }
      })

    context
  end

  step "Claude does not start a turn for the wake within two minutes", context do
    context
  end

  step "the wake run ends", context do
    World.await_runs(context, @thread, ["completed", "completed"])
    assert length(user_messages(context)) == 1
    context
  end

  step "the user's next message starts a turn as usual", context do
    World.post_message(context, @thread, "hello again")
    World.await_runs(context, @thread, ["completed", "completed", "completed"])
    assert length(user_messages(context)) == 2
    context
  end

  # Upstream #28173. Claude ends a wake before the user's next turn starts, so the wake
  # waits through that turn for a run of its own; the thread refuses every try of that
  # run (`HalC2.Orchestration.Wake`) while the turn still runs ("hold the turn"). Later
  # wakes are delivered as usual.
  step "dispatching a Claude background-task wake fails transiently", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "claudeAgent", "hello")

    World.await_runs(context, @thread, ["completed"])
    World.put_app_env(:wake_hook, {__MODULE__, :refuse_wake, [self()]})
    World.put_app_env(:wake_pause, {__MODULE__, :no_pause, []})

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-wake",
        "content" => [%{"type" => "text", "text" => "The build passed"}]
      }
    })

    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})

    delivery =
      receive do
        {:wake_held, pid} -> pid
      after
        5_000 -> flunk("Claude's wake never asked the thread for a run")
      end

    context = World.post_message(context, @thread, "hold the turn")
    World.await_runs(context, @thread, ["completed", "running"])

    # Every try refused: the runtime heard (`on_dropped`) before the delivery ended.
    ref = Process.monitor(delivery)
    send(delivery, :go)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    flush_runtime(context)

    World.open_gate(context, "turn-released")
    World.await_runs(context, @thread, ["completed", "completed"])
    Application.delete_env(:hal_c2, :wake_hook)
    context
  end

  step "another background-task wake arrives for that Claude thread", context do
    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-wake-2",
        "content" => [%{"type" => "text", "text" => "The tests passed"}]
      }
    })

    context
  end

  step "the later wake still dispatches instead of being silently dropped", context do
    World.await_runs(context, @thread, ["completed", "completed", "running"])
    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed", "completed", "completed"])
    assert "The tests passed" in World.replies(context, @thread)
    refute "The build passed" in World.replies(context, @thread)
    context
  end

  # The `:wake_hook` refusing every try of a wake's run, the first held until the
  # scenario's `:go`.
  def refuse_wake(test, _command) do
    if Process.put(:wake_tried, true) == nil do
      send(test, {:wake_held, self()})

      receive do
        :go -> :ok
      after
        30_000 -> :ok
      end
    end

    {:error, "refused"}
  end

  def no_pause(_attempt), do: 0

  # Upstream #30114. Claude ends a wake between turns and its run queues behind the
  # user's next turn ("hold the turn"); the user cancels that run before it starts.
  step "a Claude thread has a queued continuation waiting for the active turn", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "claudeAgent", "hello")

    World.await_runs(context, @thread, ["completed"])
    World.put_app_env(:wake_hook, {__MODULE__, :hold_wake, [self()]})
    delivery = build_passed(context)
    context = World.post_message(context, @thread, "hold the turn")
    World.await_runs(context, @thread, ["completed", "running"])
    send(delivery, :go)
    World.await_runs(context, @thread, ["completed", "running", "queued"])
    Application.delete_env(:hal_c2, :wake_hook)
    context
  end

  step "that queued continuation is cancelled before it starts", context do
    [_, _, %{"id" => run_id}] = World.runs(context, @thread)

    command = %{
      "type" => "queued-run.cancel",
      "threadId" => World.thread_id(context, @thread),
      "runId" => run_id
    }

    assert {:ok, _} = World.command(context, command).reply

    World.await_runs(context, @thread, ["completed", "running", "cancelled"])
    World.open_gate(context, "turn-released")
    World.await_runs(context, @thread, ["completed", "completed", "cancelled"])
    context
  end

  step "a background command finishes later and wakes the thread", context do
    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-wake-2",
        "content" => [%{"type" => "text", "text" => "The tests passed"}]
      }
    })

    context
  end

  step "the wake turn runs normally instead of being dropped", context do
    World.await_runs(context, @thread, ["completed", "completed", "cancelled", "running"])
    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed", "completed", "cancelled", "completed"])
    assert "The tests passed" in World.replies(context, @thread)
    context
  end

  # #3108. Claude ends a wake between turns, and the MC stops while the wake's delivery
  # still waits to ask the thread for its run: the delivery goes with the MC, and the
  # wake with Claude's program, which the next MC adopts.
  step "a Claude background-task wake was waiting for its run when the MC restarted",
       context do
    Application.put_env(:hal_c2, :durable_programs, true)
    # The shim looks for its MC every second rather than every thirty.
    Application.put_env(:hal_c2, :durable_look_seconds, 1)

    ExUnit.Callbacks.on_exit(fn ->
      Application.put_env(:hal_c2, :durable_programs, false)
      Application.delete_env(:hal_c2, :durable_look_seconds)
      Application.delete_env(:hal_c2, :wake_hook)
      HalC2.Orchestration.Recovery.leaving(false)
    end)

    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "claudeAgent", "hello")

    World.await_runs(context, @thread, ["completed"])
    World.put_app_env(:wake_hook, {__MODULE__, :hold_wake, [self()]})
    build_passed(context)

    # The runtime goes as the MC stops, its program left for the next MC to adopt.
    HalC2.Orchestration.Recovery.leaving(true)
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    ref = Process.monitor(:sys.get_state(pid).session)
    GenServer.stop(pid, :shutdown)
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000

    context =
      try do
        %{
          context
          | mc:
              Mc.restart(context.mc, fn ->
                Application.delete_env(:hal_c2, :wake_hook)
                HalC2.Orchestration.Recovery.leaving(false)
              end),
            clients: %{}
        }
      after
        HalC2.Orchestration.Recovery.leaving(false)
      end

    World.await_runs(context, @thread, ["completed", "completed"])
    assert "The build passed" in World.replies(context, @thread)
    context
  end

  step "both wakes ran, each in a run of its own", context do
    World.await_runs(context, @thread, ["completed", "completed", "running"])
    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed", "completed", "completed"])
    assert "The tests passed" in World.replies(context, @thread)
    context
  end

  # Claude says "The build passed" and ends the turn by itself, between turns: a wake,
  # whose delivery the `:wake_hook` holds. Returns that delivery.
  defp build_passed(context) do
    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-wake",
        "content" => [%{"type" => "text", "text" => "The build passed"}]
      }
    })

    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})

    receive do
      {:wake_held, pid} -> pid
    after
      5_000 -> flunk("Claude's wake never asked the thread for a run")
    end
  end

  # The `:wake_hook` holding a wake's first try until the scenario's `:go`, then
  # sending it.
  def hold_wake(test, _command) do
    if Process.put(:wake_tried, true) == nil do
      send(test, {:wake_held, self()})

      receive do
        :go -> :ok
      after
        30_000 -> :ok
      end
    end

    :ok
  end

  # Claude opens a wake while the runtime is held, and the user's message is sent
  # before it is let go: the wake's run then queues behind the user's, and the user's
  # turn starts while the wake is open, so it takes the wake over (a steer). Claude
  # folds the steer into the wake turn ("fold"): one result answers both.
  step "a background command finished and Claude opened a wake turn", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "claudeAgent", "hello")

    World.await_runs(context, @thread, ["completed"])
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    :ok = :sys.suspend(pid)

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "bash-1",
      "status" => "completed",
      "summary" => "Build finished"
    })

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-wake",
        "content" => [%{"type" => "text", "text" => "The build passed"}]
      }
    })

    Map.put(context, :held_runtime, pid)
  end

  step "the user's queued message started and Claude folded it into the wake turn", context do
    # The send starts its turn inline, on the held runtime: it goes in a task, and the
    # runtime is let go once the user's run is on the stream, ahead of the wake's.
    send_task = Task.async(fn -> World.post_message(context, @thread, "fold this in") end)
    World.await_value(context, @thread, fn _ -> length(World.runs(context, @thread)) == 2 end)
    :ok = :sys.resume(context.held_runtime)
    Task.await(send_task)
  end

  step "the queued wake run starts after the user turn ended", context do
    World.await_runs(context, @thread, ["completed", "completed", "completed"])
    context
  end

  step "the wake run ends without waiting for Claude", context do
    [_, user, wake] = World.runs(context, @thread)
    messages = World.stream(context, @thread) |> StreamState.get("message")
    assert messages[user["userMessageId"]]["text"] == "fold this in"
    assert messages[wake["userMessageId"]]["creationSource"] == "provider"
    assert "steered: fold this in" in World.replies(context, @thread)
    assert length(user_messages(context)) == 2
    context
  end

  step "the thread stops showing working", context do
    refute Enum.any?(World.runs(context, @thread), &(&1["status"] in ["running", "starting"]))
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    assert %{turn: nil, wake: nil} = :sys.get_state(pid)
    context
  end

  # A wake Claude opens hits the usage limit; an empty task notice and its own empty
  # `result` follow it while its run waits to start.
  step "a Claude turn hits a usage limit", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "claudeAgent", "hello")

    World.await_runs(context, @thread, ["completed"])
    resets = System.system_time(:second) + 3600

    claude_says(context, %{
      "type" => "stream_event",
      "event" => %{"type" => "message_start", "message" => %{"id" => "m-limit"}}
    })

    refuse(context, "five_hour", resets)

    claude_says(context, %{
      "type" => "assistant",
      "error" => "rate_limit",
      "message" => %{
        "id" => "m-limit",
        "content" => [%{"type" => "text", "text" => "You've hit your limit"}]
      }
    })

    claude_says(context, %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => true,
      "result" => "You've hit your limit"
    })

    Map.put(context, :limit_reset_s, resets)
  end

  step "Claude then reports a background task notice with nothing in it", context do
    claude_says(context, %{"type" => "system", "subtype" => "task_notification"})

    claude_says(context, %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => false,
      "result" => ""
    })

    context
  end

  step "the turn ends as stopped by the usage limit", context do
    World.await_runs(context, @thread, ["completed", "failed"])

    row =
      World.await_row(
        World.thread_id(context, @thread),
        &(&1["lastErrorClass"] == "usage_limit" and is_binary(&1["usageLimitResetAt"]))
      )

    Map.put(context, :limited_row, row)
  end

  step "it can be resumed when the limit resets", context do
    row = context.limited_row
    stopped = DateTime.to_iso8601(DateTime.utc_now(), :extended)

    assert %{"type" => "message.dispatch"} =
             HalC2.Orchestration.LimitRecovery.command(
               row
               |> Map.put("latestRunCompletedAt", stopped)
               |> Map.put("limitRecovery", %{
                 "runId" => row["latestRunId"],
                 "resetAt" => row["usageLimitResetAt"],
                 "autoResume" => true
               }),
               true,
               (context.limit_reset_s + 1) * 1000
             )

    context
  end

  # --- reverting to before the first turn ------------------------------------------------------------

  step "the user reverts to before the first turn and sends a message", context do
    context = World.rollback(context, @thread, 0, %{"restoreFiles" => false})
    assert {:ok, _} = context.reply
    World.post_message(context, @thread, "where are we")
  end

  step "Claude starts a new session that remembers none of the turns", context do
    World.await_value(context, @thread, fn state ->
      state
      |> StreamState.list("run")
      |> Enum.map(& &1["status"])
      |> Kernel.==(["rolled_back", "rolled_back", "rolled_back", "completed"])
    end)

    argv =
      World.provider_log(context, "claude")
      |> Enum.flat_map(fn
        %{"argv" => argv} -> [argv]
        _ -> []
      end)
      |> List.last()

    refute "--resume" in argv
    assert "resumed at None fork False history False" in World.replies(context, @thread)
    context
  end

  # --- reverting to the turn after a compaction ---------------------------------------------

  step "a Claude thread with two turns, a {string} turn, and a turn that edited a file",
       %{args: [compact]} = context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "first question")

    World.await_runs(context, @thread, ["completed"])
    context = World.post_message(context, @thread, "second question")
    World.await_runs(context, @thread, ["completed", "completed"])
    context = World.post_message(context, @thread, compact)

    World.await_value(context, @thread, fn state ->
      length(StreamState.list(state, "run")) == 3 and compactions(context) != []
    end)

    context = World.post_message(context, @thread, "edit a file")

    World.await_value(context, @thread, fn state ->
      Enum.map(StreamState.list(state, "run"), & &1["status"]) ==
        ["completed", "completed", "completed", "completed"]
    end)

    context
  end

  step "the user reverts the thread to the end of the {string} turn",
       %{args: [_compact]} = context do
    context
    |> World.rollback(@thread, 3, %{"restoreFiles" => false})
    |> Map.put(:compact_reverted, true)
  end

  step "the revert succeeds", context do
    assert {:ok, _} = context.reply
    context
  end

  # --- reverting to a turn a subagent ended ------------------------------------------------

  # The fake's first turn ends with a background subagent's message; it cannot resume at
  # a subagent's message, as Claude Code cannot.
  step "a Claude turn whose last message came from one of its subagents", context do
    context = World.fake_providers(context)
    context = World.launch_on(context, @thread, "claudeAgent", "subagent has the last word")
    World.await_runs(context, @thread, ["completed"])
    context = World.post_message(context, @thread, "second question")
    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  step "the user reverts the thread to that turn", context do
    context = World.rollback(context, @thread, 1, %{"restoreFiles" => false})
    assert {:ok, _} = context.reply
    context
  end

  step "sends a new message", context do
    context = World.post_message(context, @thread, "where are we")
    World.await_latest_run(context, @thread, "completed")
    context
  end

  step "Claude answers from the conversation as it stood at that turn", context do
    assert "resumed at uuid-1 fork False history False" in World.replies(context, @thread),
           inspect(World.replies(context, @thread))

    context
  end

  # --- a run stopped after a revert ---------------------------------------------------------

  step "the user reverted a Claude thread to an earlier turn", context do
    context = World.fake_providers(context)
    context = World.launch_on(context, @thread, "claudeAgent", "first question")
    World.await_runs(context, @thread, ["completed"])
    context = World.post_message(context, @thread, "second question")
    World.await_runs(context, @thread, ["completed", "completed"])
    context = World.rollback(context, @thread, 1, %{"restoreFiles" => false})
    assert {:ok, _} = context.reply
    context
  end

  step "a later run was stopped after Claude wrote part of its reply", context do
    context = World.post_message(context, @thread, "answer halfway")

    World.await_value(context, @thread, fn state ->
      Enum.any?(StreamState.list(state, "message"), &(&1["text"] =~ "Half an answer"))
    end)

    stop_and_release(context)
  end

  step "a later run was stopped before Claude wrote anything", context do
    context = World.post_message(context, @thread, "wait for me")
    World.await_running(context, @thread)

    World.await_provider_log(
      context,
      "claude",
      &(get_in(&1, ["in", "message", "content"]) == "wait for me")
    )

    stop_and_release(context)
  end

  step "the user sends a new message", context do
    context = World.post_message(context, @thread, "where are we")
    World.await_latest_run(context, @thread, "completed")
    context
  end

  # Resumed in full: Claude's transcript ends with the stopped run's partial answer.
  step "Claude answers with the stopped run's reply in its context", context do
    assert "resumed at None fork False history False" in World.replies(context, @thread),
           inspect(World.replies(context, @thread))

    assert "--resume" in last_argv(context)
    context
  end

  step "reverting again and sending still works", context do
    context = World.rollback(context, @thread, 1, %{"restoreFiles" => false})
    assert {:ok, _} = context.reply
    context = World.post_message(context, @thread, "where are we")
    World.await_latest_run(context, @thread, "completed")

    assert "resumed at uuid-1 fork False history False" in World.replies(context, @thread),
           inspect(World.replies(context, @thread))

    context
  end

  step "Claude continues from the turn the thread was reverted to", context do
    assert "resumed at uuid-1 fork False history False" in World.replies(context, @thread),
           inspect(World.replies(context, @thread))

    context
  end

  # --- a revert Claude cannot resume at -------------------------------------------------------

  # A head in a subagent's transcript, which the fake, like Claude Code, cannot resume
  # the conversation at: its process exits at startup. Set as a rollback sets one.
  step "the user reverted a Claude thread to a message Claude cannot resume at", context do
    context = World.fake_providers(context)
    context = World.launch_on(context, @thread, "claudeAgent", "first question")
    World.await_runs(context, @thread, ["completed"])
    thread_id = World.thread_id(context, @thread)
    {:ok, patch} = HalC2.Claude.ThreadRuntime.rollback(thread_id, %{head: "sub-uuid-1"})

    :ok =
      HalC2.Streams.transact(thread_id, :thread, fn stream ->
        [id] = Map.keys(stream.entities["provider-thread"])
        {[HalC2.Orchestration.upsert(stream, "provider-thread", id, &Map.merge(&1, patch))], :ok}
      end)

    context
  end

  step "Claude answers it in a new conversation handed the thread", context do
    argv = last_argv(context)
    refute "--resume" in argv, inspect(argv)
    prompt = last_prompt(context)
    assert prompt =~ "User: first question", prompt
    assert String.ends_with?(prompt, "where are we"), prompt
    context
  end

  # --- a turn that failed before its prompt was sent ------------------------------------------

  step "a Claude thread another agent worked on since Claude last ran", context do
    context = World.fake_providers(context)
    context = World.launch_on(context, @thread, "claudeAgent", "first question")
    World.await_runs(context, @thread, ["completed"])
    context = switch_provider(context, "codex", "gpt-5.4")
    context = World.post_message(context, @thread, "Carry on")
    World.await_runs(context, @thread, ["completed", "completed"])
    context = switch_provider(context, "claudeAgent", "claude-opus-4-6")
    Map.put(context, :claude_session, claude_session(context))
  end

  # Claude cannot be started, so neither prompt reaches it.
  step "two Claude turns failed before Claude got their prompts", context do
    release_claude(context)
    claude = Application.get_env(:hal_c2, :claude_command)
    Application.put_env(:hal_c2, :claude_command, [Path.join(context.mc.home, "no-claude")])

    for text <- ["try once", "try twice"] do
      World.post_message(context, @thread, text)
      World.await_latest_run(context, @thread, "failed")
    end

    Application.put_env(:hal_c2, :claude_command, claude)
    context
  end

  # The run ends while the thread's Claude is starting for it, as when the user stops it
  # during a slow start or the start gives up waiting: the runtime is held until then.
  step "a Claude turn ended while Claude started for it", context do
    abandon_starting(context, false)
    World.await_latest_run(context, @thread, "interrupted")
    context
  end

  # As above, and the next message's turn starts before the runtime gets to it, as after a
  # start that outlived its caller's timeout; Claude answers that one.
  step "a Claude turn ended while Claude started for it, after the next one started",
       context do
    abandon_starting(context, true)
    World.await_latest_run(context, @thread, "completed")
    context
  end

  step "a Claude turn ended while Claude started for it, and the next one was handed another agent's work",
       context do
    abandon_starting(context, :handed)
    World.await_latest_run(context, @thread, "completed")
    context
  end

  step "Claude's process is let go and the user sends a new message", context do
    release_claude(context)
    context = World.post_message(context, @thread, "where are we")
    World.await_latest_run(context, @thread, "completed")
    context
  end

  step "Claude answers from the whole conversation, the next turn's exchange included",
       context do
    replies = World.replies(context, @thread)
    # The next turn ran on the process started at the revert; a new one resumes it all.
    assert List.last(replies) == "resumed at None fork False history True", inspect(replies)

    # All it is handed is the message of the turn that ended before Claude got it. The
    # next turn was handed that too: a repeat costs less than a message Claude never sees.
    prompt = last_prompt(context)
    assert String.ends_with?(prompt, "</conversation_history>\n\nwhere are we"), prompt

    assert ["User: try again"] =
             Regex.scan(~r/^(?:User|Assistant): .*/m, prompt) |> List.flatten()

    assert [_] = Regex.scan(~r/^## Run /m, prompt)
    context
  end

  # Holds the thread's Claude runtime while a message's run starts, ends that run, and
  # with `overtaken` starts the next message's run too, then lets the runtime go.
  defp abandon_starting(context, overtaken) do
    runtime =
      case DynamicSupervisor.start_child(
             HalC2.Plugins.sessions("claudeAgent"),
             {HalC2.Claude.ThreadRuntime, World.thread_id(context, @thread)}
           ) do
        {:ok, pid} -> pid
        {:error, {:already_started, pid}} -> pid
      end

    :ok = :sys.suspend(runtime)
    before = MapSet.new(World.runs(context, @thread), & &1["id"])

    # The message's dispatch starts the turn itself, so it waits on the runtime.
    sent = Task.async(fn -> World.post_message(context, @thread, "try again") end)

    next =
      try do
        held(runtime, 1)
        [run] = for %{"id" => id} <- World.runs(context, @thread), id not in before, do: id

        :ok =
          HalC2.Orchestration.TurnWriter.abandon(
            World.thread_id(context, @thread),
            run,
            "interrupted",
            nil
          )

        # Another agent works before the next message, so that turn is handed its work.
        if overtaken == :handed do
          context = switch_provider(context, "codex", "gpt-5.4")
          context = World.post_message(context, @thread, "Meanwhile")
          World.await_latest_run(context, @thread, "completed")
          switch_provider(context, "claudeAgent", "claude-opus-4-6")
        end

        if overtaken do
          next = Task.async(fn -> World.post_message(context, @thread, "and again") end)
          held(runtime, 2)
          next
        end
      after
        :sys.resume(runtime)
      end

    Task.await(sent)
    if next, do: Task.await(next)
    context
  end

  # --- a resume Claude rejects before the prompt (Upstream #34762) ----------------------------

  @resume_refused "API Error: 529 Overloaded"

  # A thread whose Claude answered, and whose process has been let go, so the next turn
  # starts Claude again resuming the recorded session.
  step "a Claude thread has an existing Claude session", context do
    context = World.fake_providers(context)
    context = World.launch_on(context, @thread, "claudeAgent", "first question")
    World.await_runs(context, @thread, ["completed"])
    release_claude(context)
    session = claude_session(context)
    assert is_binary(session)
    Map.put(context, :claude_session, session)
  end

  # Claude ends at startup with a reason of its own, not that the session is gone.
  step "resuming that session fails before the prompt reaches Claude", context do
    World.put_os_env("FAKE_CLAUDE_RESUME_FAILS", @resume_refused)
    context = World.post_message(context, @thread, "try once")
    World.await_latest_run(context, @thread, "failed")
    World.put_os_env("FAKE_CLAUDE_RESUME_FAILS", nil)
    context
  end

  step "the turn fails without clearing the thread's Claude session", context do
    assert turn_failure(context) =~ @resume_refused
    argv = last_argv(context)
    assert flag_value(argv, "--resume") == context.claude_session, inspect(argv)
    assert claude_session(context) == context.claude_session
    context
  end

  step "retrying resumes the native Claude session instead of replacing it with a summary",
       context do
    context = World.post_message(context, @thread, "where are we")
    World.await_latest_run(context, @thread, "completed")
    argv = last_argv(context)
    assert flag_value(argv, "--resume") == context.claude_session, inspect(argv)
    assert claude_session(context) == context.claude_session
    prompt = last_prompt(context)
    refute prompt =~ "first question", prompt
    assert String.ends_with?(prompt, "where are we"), prompt
    context
  end

  step "Claude resumes its original session", context do
    argv = last_argv(context)
    assert flag_value(argv, "--resume") == context.claude_session, inspect(argv)
    assert claude_session(context) == context.claude_session
    context
  end

  step "the context the failed turns did not send is sent with the new message", context do
    prompt = last_prompt(context)
    assert prompt =~ "User: Carry on", prompt
    assert String.ends_with?(prompt, "where are we"), prompt
    context
  end

  # Stops the running turn, then lets go of the thread's Claude as the idle sweep does
  # (`ThreadRuntime`'s `:release`), so the next message starts Claude again from the
  # recorded session instead of the process that ran the stopped turn.
  defp stop_and_release(context) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, @thread)
      })

    World.await_latest_run(context, @thread, "interrupted")
    let_go(context)
  end

  defp let_go(context) do
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    ref = Process.monitor(runtime)
    assert :ok = GenServer.call(runtime, :release)
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    context
  end

  # --- auto on a model without it -----------------------------------------------------

  # The fake runs such a model in its default mode and refuses a switch to auto, as
  # Claude Code does when its auto gate is off for the model.
  step "a Claude thread in auto on a model that Claude runs without its auto mode", context do
    World.put_os_env("FAKE_CLAUDE_NO_AUTO", "1")

    context
    |> World.fake_providers()
    |> World.launch_on(@thread, "claudeAgent", "which mode", %{"runtimeMode" => "auto"})
  end

  step "Claude ran the first turn in its default mode", context do
    World.await_runs(context, @thread, ["completed"])
    assert flag_value(last_argv(context), "--permission-mode") == "auto"
    assert World.replies(context, @thread) == ["mode default"]
    context
  end

  step "the user sends a follow-up to that thread", context do
    World.post_message(context, @thread, "which mode")
  end

  step "the follow-up runs in the mode Claude reported for the first turn", context do
    World.await_runs(context, @thread, ["completed", "completed"])
    assert World.replies(context, @thread) == ["mode default", "mode default"]
    context
  end

  # Claude is not asked to switch to auto, and its process is not restarted to get it.
  step "it does not fail asking for auto again", context do
    log = World.provider_log(context, "claude")
    assert Enum.count(log, &Map.has_key?(&1, "argv")) == 1

    refute Enum.any?(
             log,
             &(get_in(&1, ["in", "request", "subtype"]) == "set_permission_mode")
           )

    assert Enum.all?(
             StreamState.list(World.stream(context, @thread), "provider-session"),
             &(&1["lastError"] == nil)
           )

    context
  end

  # --- launch, context meter, read-only runs -----------------------------------------

  defp last_argv(context) do
    context
    |> World.provider_log("claude")
    |> Enum.flat_map(fn
      %{"argv" => argv} -> [argv]
      _ -> []
    end)
    |> List.last()
  end

  defp switch_provider(context, instance, model) do
    context =
      World.command(context, %{
        "type" => "provider.switch",
        "threadId" => World.thread_id(context, @thread),
        "modelSelection" => %{"instanceId" => instance, "model" => model}
      })

    assert {:ok, _} = context.reply
    context
  end

  # The native session of the thread's Claude provider thread.
  defp claude_session(context) do
    World.stream(context, @thread)
    |> StreamState.list("provider-thread")
    |> Enum.find_value(
      &(&1["providerInstanceId"] == "claudeAgent" and get_in(&1, ["nativeThreadRef", "nativeId"]))
    )
  end

  # The last user message Claude was sent.
  defp last_prompt(context) do
    for(
      %{"in" => %{"type" => "user", "message" => %{"content" => text}}} <-
        World.provider_log(context, "claude"),
      do: if(is_binary(text), do: text, else: Enum.map_join(text, &(&1["text"] || "")))
    )
    |> List.last()
  end

  # Until `count` turns have reached the held runtime. The calls are in its mailbox,
  # not on the stream, so there is nothing to wake on. A turn that starts a new
  # conversation reaches it as a release first (`Orchestration.leave_conversation/2`),
  # which stops the runtime once it is let go, before the fresh runtime takes the turn.
  defp held(pid, count, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    {:messages, messages} = Process.info(pid, :messages)

    cond do
      Enum.count(
        messages,
        &(match?({:"$gen_call", _, {:start_turn, _}}, &1) or
              match?({:"$gen_call", _, :release}, &1))
      ) >= count ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("the turn never reached Claude's runtime")

      true ->
        receive do
        after
          10 -> held(pid, count, deadline)
        end
    end
  end

  # Lets go of the thread's Claude process, if it has one, as the idle sweep does.
  defp release_claude(context) do
    case Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread)) do
      [{runtime, _}] ->
        ref = Process.monitor(runtime)
        assert :ok = GenServer.call(runtime, :release)
        assert_receive {:DOWN, ^ref, :process, _, _}, 5_000

      [] ->
        :ok
    end
  end

  defp flag_value(argv, flag) do
    case Enum.chunk_every(argv, 2, 1, :discard) |> Enum.find(&match?([^flag, _], &1)) do
      [_, value] -> value
      _ -> nil
    end
  end

  defp launch_args(context, text) do
    # A `--settings <file>` launch argument names a file in the thread's
    # folder; the scenario's is written there (its `includeCoAuthoredBy` is
    # the user's, its `showThinkingSummaries` collides with HAL-C2's own).
    case Regex.run(~r/--settings[= ]([^\s'"]+\.json)/, text) do
      [_, file] ->
        path = Path.join(World.project(context).root, file)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, ~s({"includeCoAuthoredBy": false, "showThinkingSummaries": false}))
        home_settings(context, file)

      _ ->
        :ok
    end

    World.put_settings(context, %{"providers" => %{"claudeAgent" => %{"launchArgs" => text}}})
    World.reset_provider_caches()
    context
  end

  # One named by "~" is the user's, in the scenario's own home folder.
  defp home_settings(context, "~/" <> file) do
    path = Path.join(Mc.Host.home(context), file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, ~s({"cleanupPeriodDays": 41}))
  end

  defp home_settings(_context, _file), do: :ok

  step ~r/^a Claude turn runs on (?<model>(?!it |that custom model$).+)$/,
       %{args: [model]} = context do
    {slug, options} =
      case model do
        "Opus 4.6" ->
          {"claude-opus-4-6", %{}}

        "Opus 4.7" ->
          {"claude-opus-4-7", %{}}

        "a model with the 1M context window set" ->
          {"claude-sonnet-4-6", [%{"id" => "contextWindow", "value" => "1m"}]}

        "any other model" ->
          {"claude-haiku-4-5-20251001", %{}}
      end

    selection = %{"instanceId" => "claudeAgent", "model" => slug, "options" => options}

    context =
      context
      |> World.fake_providers(claude_version: "999.0.0")
      |> World.launch_on(@thread, "claudeAgent", "wait for me", %{"modelSelection" => selection})

    World.await_running(context, @thread)

    # Two requests in one turn: the meter reads the last request's usage, not
    # the result's, which totals every request of the turn.
    for {id, usage} <- [
          {"usage-first",
           %{
             "input_tokens" => 9000,
             "cache_creation_input_tokens" => 0,
             "cache_read_input_tokens" => 80_000,
             "output_tokens" => 400
           }},
          {"usage-last",
           %{
             "input_tokens" => 1000,
             "cache_creation_input_tokens" => 200,
             "cache_read_input_tokens" => 300,
             "output_tokens" => 50
           }}
        ] do
      claude_says(context, %{
        "type" => "assistant",
        "message" => %{
          "id" => id,
          "role" => "assistant",
          "content" => [%{"type" => "text", "text" => "working"}],
          "usage" => usage
        }
      })
    end

    claude_says(context, %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => false,
      "usage" => %{
        "input_tokens" => 10_000,
        "cache_creation_input_tokens" => 200,
        "cache_read_input_tokens" => 80_300,
        "output_tokens" => 450
      }
    })

    World.await_runs(context, @thread, ["completed"])
    Map.put(context, :usage, context_usage(context))
  end

  step ~r/^the context meter is out of (?<size>[\d,]+) tokens$/, %{args: [size]} = context do
    assert context.usage["maxTokens"] == size |> String.replace(",", "") |> String.to_integer()
    context
  end

  step "what is used counts the input, cached and output tokens Claude reported", context do
    assert context.usage["usedTokens"] == 1000 + 200 + 300 + 50
    assert context.usage["inputTokens"] == 1500
    assert context.usage["cachedInputTokens"] == 300
    assert context.usage["outputTokens"] == 50
    context
  end

  step "a Claude instance with no launch arguments", context do
    World.fake_providers(context)
  end

  step "a model with thinking set to off", context do
    context = World.fake_providers(context)

    Map.put(context, :model_selection, %{
      "instanceId" => "claudeAgent",
      "model" => "claude-haiku-4-5-20251001",
      "options" => [%{"id" => "thinking", "value" => false}]
    })
  end

  step "a Claude instance with the launch argument {string}", %{args: [argument]} = context do
    context |> World.fake_providers() |> launch_args(argument)
  end

  step ~r/^Claude is (?<asked>asked|not asked) for summaries of its thinking$/,
       %{args: [asked]} = context do
    argv = last_argv(context)
    context = Map.put(context, :argv, argv)

    if asked == "asked" do
      assert flag_value(argv, "--thinking-display") == "summarized"
      assert settings(context)["showThinkingSummaries"] == true
    else
      refute flag_value(argv, "--thinking-display") == "summarized"

      case Enum.find(pairs(argv), &match?(["--settings", _], &1)) do
        nil -> :ok
        _ -> refute settings(context)["showThinkingSummaries"] == true
      end
    end

    assert Enum.count(argv, &(&1 == "--thinking-display")) <= 1
    context
  end

  step "the Claude instance has launch arguments configured", context do
    context
    |> World.fake_providers()
    |> launch_args(~s(--verbose --append-system-prompt "be brief"))
  end

  step "Claude is started with those arguments", context do
    argv = last_argv(context)
    assert "--verbose" in argv
    # The user's appended instruction rides in HAL-C2's one appended prompt.
    assert Enum.count(argv, &(&1 == "--append-system-prompt")) == 1
    assert flag_value(argv, "--append-system-prompt") =~ "be brief"
    context
  end

  step "the Claude instance has the launch argument {string}", %{args: [argument]} = context do
    context |> World.fake_providers() |> launch_args(argument)
  end

  # --- launch arguments: --settings, appended instructions, --add-dir ------------------

  step "Claude runs with the user's settings and HAL-C2's settings together", context do
    merged = settings(Map.put(context, :argv, last_argv(context)))
    assert merged["includeCoAuthoredBy"] == false
    assert merged["showThinkingSummaries"] == true
    assert Enum.count(last_argv(context), &(&1 == "--settings")) == 1
    context
  end

  step "where both set the same key, HAL-C2's value is used", context do
    merged = settings(Map.put(context, :argv, last_argv(context)))
    assert merged["showThinkingSummaries"] == true
    context
  end

  # The outline's inline-JSON row: its quotes sit inside the Gherkin string.
  step ~r/^the Claude instance has the launch argument "--settings '(?<json>.+)'"$/,
       %{args: [json]} = context do
    context |> World.fake_providers() |> launch_args("--settings '#{json}'")
  end

  step "the Claude instance has the launch argument \"--settings\" with JSON that does not parse",
       context do
    context |> World.fake_providers() |> launch_args("--settings {broken-value")
  end

  step "the turn fails before Claude starts, saying its settings argument could not be read",
       context do
    assert last_error(context) =~ "--settings launch argument could not be read"
    assert World.claude_starts(context) == []
    context
  end

  step "the error and the logs name no value from those settings", context do
    refute last_error(context) =~ "broken-value"
    assert World.provider_log(context, "claude") == []
    context
  end

  step "the Claude instance's --settings launch argument turns off bypassing permissions",
       context do
    context
    |> World.fake_providers()
    |> launch_args(~s|--settings '{"permissions":{"disableBypassPermissionsMode":"disable"}}'|)
  end

  step "the thread says full access is not available and runs in the mode Claude allows",
       context do
    assert flag_value(last_argv(context), "--permission-mode") == "auto"
    assert [notice] = bypass_notices(context)
    assert notice =~ "turn off bypassing permissions"
    context
  end

  step "Claude's managed settings set \"permissions.disableBypassPermissionsMode\" to false",
       context do
    context = World.fake_providers(context)
    path = Path.join(Mc.tmp_dir(context.mc, "claude-managed"), "managed-settings.json")
    World.put_app_env(:claude_managed_settings_path, path)
    File.write!(path, ~s({"permissions": {"disableBypassPermissionsMode": false}}))
    context
  end

  step ~r/^the Claude instance has the launch argument --append-system-prompt "(?<text>[^"]+)"$/,
       %{args: [text]} = context do
    # HAL-C2's own instructions ride with its tools.
    Mc.ensure(HalC2.Mcp)
    context |> World.fake_providers() |> launch_args(~s(--append-system-prompt "#{text}"))
  end

  step ~r/^the Claude instance has the launch argument --append-system-prompt-file (?<path>.+)$/,
       %{args: [path]} = context do
    Mc.ensure(HalC2.Mcp)
    context = World.fake_providers(context)
    file = Path.join(World.project(context).root, path)
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "Always answer in Icelandic.\n")

    context
    |> launch_args("--append-system-prompt-file #{path}")
    |> Map.put(:appended_file_text, "Always answer in Icelandic.")
  end

  defp appended_prompt(context) do
    argv = last_argv(context)
    assert Enum.count(argv, &(&1 == "--append-system-prompt")) == 1
    prompt = flag_value(argv, "--append-system-prompt")
    # HAL-C2's own instructions come first (they name its tools).
    assert prompt =~ "delegate_task"
    prompt
  end

  step "Claude receives HAL-C2's instructions followed by {string}",
       %{args: [added]} = context do
    assert String.ends_with?(appended_prompt(context), added)
    context
  end

  step "Claude receives HAL-C2's instructions followed by the contents of rules.md in the thread's folder",
       context do
    assert String.ends_with?(appended_prompt(context), context.appended_file_text)
    context
  end

  step "the turn fails saying {string} could not be read", %{args: [path]} = context do
    assert last_error(context) =~ ~s("#{path}" could not be read)
    assert World.claude_starts(context) == []
    context
  end

  # The folder a scenario names ("/work/tools"), as a real folder of its own.
  defp added_root(context, shown) do
    case get_in(context, [:dir_map, shown]) do
      nil ->
        root = Mc.tmp_dir(context.mc, "add-" <> String.replace(shown, ~r/[^A-Za-z0-9]+/, "-"))
        {root, Map.update(context, :dir_map, %{shown => root}, &Map.put(&1, shown, root))}

      root ->
        {root, context}
    end
  end

  defp actual_dir(context, shown), do: get_in(context, [:dir_map, shown]) || shown

  step "Claude's launch arguments add the folder {string}", %{args: [folder]} = context do
    context = World.fake_providers(context)
    {root, context} = added_root(context, folder)
    launch_args(context, "--add-dir #{root}")
  end

  step "{string} has the skill {string}", %{args: [folder, name]} = context do
    {context, _home} = skills_home(context)
    root = actual_dir(context, folder)

    write_skill_file(
      Path.join([root, ".claude", "skills"]),
      name,
      "---\ndescription: Demo\n---\nDo it.\n"
    )

    context
  end

  step "the user types \"$\" in a Claude thread's composer", context do
    open_skill_list(context)
  end

  step "a message mentioning \"$demo\" runs it as Claude's skill", context do
    context = World.launch_on(context, @thread, "claudeAgent", "Please $demo this")
    World.await_runs(context, @thread, ["completed"])
    assert List.last(last_user_texts(context)) =~ ~r{^/demo(\s|$)}
    context
  end

  step "Claude's launch arguments are {string}", %{args: [text]} = context do
    context = World.fake_providers(context)
    {context, _home} = skills_home(context)

    # The two folders the outline names, each with a skill of its own.
    {text, context} =
      Enum.reduce(["/work/apps", "/work/lib"], {text, context}, fn shown, {text, context} ->
        if String.contains?(text, shown) do
          {root, context} = added_root(context, shown)
          skill = if shown =~ "apps", do: "apps-skill", else: "lib-skill"

          write_skill_file(
            Path.join([root, ".claude", "skills"]),
            skill,
            "---\ndescription: From #{shown}\n---\nDo it.\n"
          )

          {String.replace(text, shown, root), context}
        else
          {text, context}
        end
      end)

    launch_args(context, text)
  end

  step "a Claude session starts", context do
    context = World.launch_on(context, @thread, "claudeAgent", "hello")
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "Claude may work in {string} and {string} without asking",
       %{args: [first, second]} = context do
    dirs = HalC2.Claude.Provider.add_dirs(last_argv(context))
    assert actual_dir(context, first) in dirs
    assert actual_dir(context, second) in dirs
    context
  end

  step "Claude may work in {string} without asking", %{args: [folder]} = context do
    dirs = HalC2.Claude.Provider.add_dirs(last_argv(context))
    assert actual_dir(context, folder) in dirs
    context
  end

  step "skills under both folders are offered", context do
    context = open_skill_list(context)
    assert offered(context, "apps-skill")
    assert offered(context, "lib-skill")
    context
  end

  # --- a claude whose interpreter is not installed --------------------------------------

  step "the claude command is a script whose interpreter is not installed", context do
    context = World.fake_providers(context)
    claude = Path.join(Mc.tmp_dir(context.mc, "orphaned-claude"), "claude")
    File.write!(claude, "#!/nonexistent/interp\n")
    File.chmod!(claude, 0o755)
    World.put_app_env(:claude_command, [claude])
    World.reset_provider_caches()
    context
  end

  # `true` with the loader its ELF header names renamed away: it passes the start check
  # and fails only as it is exec'd (hal-c2/hal-c2#2930).
  step "the claude command is a program whose loader is not installed", context do
    context = World.fake_providers(context)
    true_bin = "true" |> System.find_executable() |> File.read!()
    [loader] = Regex.run(~r{/[[:alnum:]_/.-]*/ld-[[:alnum:]_.-]+}, true_bin)
    claude = Path.join(Mc.tmp_dir(context.mc, "loaderless-claude"), "claude")
    File.write!(claude, :binary.replace(true_bin, loader, String.replace(loader, "/ld-", "/xx-")))
    File.chmod!(claude, 0o755)
    World.put_app_env(:claude_command, [claude])
    World.reset_provider_caches()
    context
  end

  # Neither the runner's own Claude Code session nor anything else left its variables.
  step "the MC was started on its own", context do
    on_its_own(context)
  end

  # Agents start through `nice` only from an MC below their nice: the runner may itself
  # run niced.
  step "the MC was started on its own, at nice 0", context do
    World.put_app_env(:agent_nice_probe, "echo 0")
    on_its_own(context)
  end

  # In bubblewrap, where the check before the agent runs inside the sandbox
  # (hal-c2/hal-c2#2887). The proxy's sockets go in a folder short enough for a socket path.
  step "the MC was started on its own, with the project's agents in a sandbox", context do
    sockets = Path.join(System.tmp_dir!(), "e#{System.unique_integer([:positive])}")
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(sockets) end)
    World.put_app_env(:agent_sandbox_socket_dir, sockets)
    Mc.ensure(HalC2.AgentSandbox.Proxy)
    %{id: project} = World.project(context)

    World.update_settings(context, %{
      "projectSettingsOverrides" => %{project => %{"agentSandbox" => "os"}}
    })

    on_its_own(context)
  end

  defp on_its_own(context) do
    for key <-
          ~w(CLAUDECODE CLAUDE_CODE_SESSION_ID CLAUDE_CODE_TOOL_USE_ID CLAUDE_CODE_CHILD_SESSION),
        do: World.put_os_env(key, nil)

    context
  end

  step "the user sends Claude a message", context do
    World.launch_on(context, @thread, "claudeAgent", "hello")
  end

  step "the turn fails saying Claude could not start and where its binary path is set",
       context do
    state = World.await_runs(context, @thread, ["failed"])
    [run] = StreamState.list(state, "run")
    assert run["failure"] =~ "Claude could not start"
    assert run["failure"] =~ "Settings › Providers › Claude › Binary path"
    context
  end

  # --- who started Claude, and the session it must not join ----------------------------

  step "the MC was started from inside a Claude Code session", context do
    World.put_os_env("CLAUDECODE", "1")
    World.put_os_env("CLAUDE_CODE_ENTRYPOINT", "cli")
    World.put_os_env("CLAUDE_CODE_SESSION_ID", "the-session-that-started-the-mc")
    World.fake_providers(context)
  end

  step "the Claude instance's environment names {string} as the entrypoint",
       %{args: [name]} = context do
    context
    |> World.fake_providers()
    |> instance_env(%{"CLAUDE_CODE_ENTRYPOINT" => name})
  end

  step "Claude's settings file and the instance's environment both name one", context do
    context = World.fake_providers(context)
    {context, home} = skills_home(context)

    File.write!(
      Path.join(home, "settings.json"),
      JSON.encode!(%{"env" => %{"CLAUDE_CODE_ENTRYPOINT" => "settings-bot"}})
    )

    context
    |> instance_env(%{"CLAUDE_CODE_ENTRYPOINT" => "instance-bot"})
    |> Map.put(:settings_entrypoint, "settings-bot")
  end

  step "the MC starts Claude for a turn, a status check or a thread title", context do
    context = World.text_writers(context, [:claude])

    World.merge_settings(%{
      "textGenerationModelSelection" => %{"instanceId" => "claudeAgent", "model" => "haiku"}
    })

    :ok = HalC2.Claude.Provider.load()
    context = World.launch_on(context, @thread, "claudeAgent", "hello")
    World.await_runs(context, @thread, ["completed"])

    assert {:ok, %{"title" => _}} =
             HalC2.TextGeneration.thread_title(World.project(context).root, "Fix the login form")

    context
  end

  step "the MC starts Claude for a turn", context do
    context = World.launch_on(context, @thread, "claudeAgent", "hello")
    World.await_runs(context, @thread, ["completed"])
    context
  end

  defp start_envs(context) do
    for %{"argv" => _argv, "env" => env} <- World.provider_log(context, "claude"), do: env
  end

  step "Claude names HAL-C2 as the program that started it", context do
    for env <- start_envs(context), do: assert(env["CLAUDE_CODE_ENTRYPOINT"] == "hal-c2")
    for call <- World.text_calls(context), do: assert(call["entrypoint"] == "hal-c2")
    context
  end

  step "Claude names {string} as the program that started it", %{args: [name]} = context do
    for env <- start_envs(context), do: assert(env["CLAUDE_CODE_ENTRYPOINT"] == name)
    for call <- World.text_calls(context), do: assert(call["entrypoint"] == name)
    context
  end

  step "Claude names the one in Claude's settings file as the program that started it",
       context do
    for env <- start_envs(context),
        do: assert(env["CLAUDE_CODE_ENTRYPOINT"] == context.settings_entrypoint)

    for call <- World.text_calls(context),
        do: assert(call["entrypoint"] == context.settings_entrypoint)

    context
  end

  step "the Claude instance's environment sets \"CLAUDE_CODE_SHELL\"", context do
    context
    |> World.fake_providers()
    |> instance_env(%{"CLAUDE_CODE_SHELL" => "/bin/the-instance-shell"})
  end

  step "Claude is not part of the Claude Code session that started the MC", context do
    env = context |> start_envs() |> List.last()
    refute Map.has_key?(env, "CLAUDECODE")
    refute Map.has_key?(env, "CLAUDE_CODE_SESSION_ID")
    context
  end

  step "Claude gets the instance's \"CLAUDE_CODE_SHELL\"", context do
    env = context |> start_envs() |> List.last()
    assert env["CLAUDE_CODE_SHELL"] == "/bin/the-instance-shell"
    context
  end

  # A run confined to reading: a message dispatched with `readOnly`, the way an
  # internal sender asks for one (`Orchestration` carries it onto the turn).
  defp read_only_run(context) do
    # The fake setup does not start the MCP server the app always runs.
    Mc.ensure(HalC2.Mcp)

    context =
      context
      |> World.fake_providers()
      |> World.create_project("shop")
      |> World.create_thread(@thread)

    {{:ok, _}, context} =
      World.send_message(context, @thread, "survey the code", %{
        "modelSelection" => %{
          "instanceId" => "claudeAgent",
          "model" => "claude-haiku-4-5-20251001"
        },
        "readOnly" => true
      })

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "a Claude run that may only read the workspace and never asks for approval", context do
    Map.put(context, :read_only_run, true)
  end

  step "a Claude run that may only read the workspace and has the HAL-C2 tools", context do
    Map.put(context, :read_only_run, true)
  end

  # Another feature's scenario says how its run starts (`context.start_run`).
  step "the run starts", context do
    start = context[:start_run] || (&read_only_run/1)
    start.(context)
  end

  step "Claude can use only its tools for reading and searching files", context do
    argv = last_argv(context)
    assert flag_value(argv, "--tools") == "Read,Glob,Grep"
    assert flag_value(argv, "--permission-mode") == "dontAsk"
    context
  end

  # The session's start (later starts may be the usage probe's `claude -p`).
  defp session_argv(context) do
    context
    |> World.provider_log("claude")
    |> Enum.flat_map(fn
      %{"argv" => argv} -> [argv]
      _ -> []
    end)
    |> Enum.find(&("--output-format" in &1))
  end

  step "HAL-C2 tools that only read, such as listing threads, are allowed without asking",
       context do
    allowed = flag_value(session_argv(context), "--allowedTools")
    assert allowed =~ "mcp__hal-c2__hal_c2_thread_list"
    Map.put(context, :allowed_tools, allowed)
  end

  step "HAL-C2 tools that start threads or schedule tasks are not allowed", context do
    allowed = context.allowed_tools
    refute allowed == "mcp__hal-c2"
    refute allowed =~ "delegate_task"
    refute allowed =~ "schedule_task"
    refute allowed =~ "create_threads"
    context
  end

  step "the user sends Claude a message with an attached file", context do
    context =
      context
      |> World.fake_providers()
      |> World.create_project("shop")
      |> World.create_thread(@thread)

    bytes = "remember the milk\n"
    id = "pending-00000000-0000-4000-8000-000000000123"
    File.mkdir_p!(HalC2.Attachments.dir())
    File.write!(Path.join(HalC2.Attachments.dir(), id <> ".txt"), bytes)

    attachment = %{
      "type" => "file",
      "id" => id,
      "name" => "notes.txt",
      "mimeType" => "text/plain",
      "sizeBytes" => byte_size(bytes)
    }

    {{:ok, _}, context} =
      World.send_message(context, @thread, "read this", %{
        "modelSelection" => %{
          "instanceId" => "claudeAgent",
          "model" => "claude-haiku-4-5-20251001"
        },
        "attachments" => [attachment]
      })

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "Claude is given access to the folder the MC saved the file in", context do
    argv = last_argv(context)
    assert flag_value(argv, "--add-dir") == HalC2.Attachments.dir()

    message =
      World.stream(context, @thread)
      |> StreamState.list("message")
      |> Enum.find(& &1["attachments"])

    assert [claimed] = message["attachments"]
    assert String.starts_with?(HalC2.Attachments.path(claimed), HalC2.Attachments.dir())
    context
  end

  # --- PDFs ---------------------------------------------------------------------------------

  @mib 1024 * 1024

  step ~r/^the conversation already carries (?<carried>.+)$/, %{args: [carried]} = context do
    context = pdf_world(context)

    {messages, spec} =
      case carried do
        "100 pages of documents" ->
          {[[pdf("one.pdf", 60)], [pdf("two.pdf", 40)]], HalC2.Test.Pdf.bytes(1)}

        # In base64, as Claude takes them: 24 MiB of images and 3.9 of a document, then text
        # up to the last tenth of a MiB.
        "28 MiB of images, documents and text" ->
          pictures = for n <- 1..2, do: picture("#{n}.png", 9 * @mib)
          document = pdf("one.pdf", 1, size: 2_950_000)
          {[pictures, [document]], HalC2.Test.Pdf.bytes(1, size: 100_000)}

        ~s(two 4 MiB images, and "spec.pdf" is 19 MiB) ->
          {[for(n <- 1..2, do: picture("#{n}.png", 4 * @mib))],
           HalC2.Test.Pdf.bytes(1, size: 19 * @mib)}
      end

    text = if carried =~ "text", do: String.duplicate("word ", 20_000), else: "look at this"

    for files <- messages do
      ask_about(context, text, files)
      [message] = Enum.take(World.claude_messages(context), -1)
      # Each came as itself, so the conversation does carry it.
      assert Enum.count(message["blocks"], &(&1["type"] != "text")) == length(files)
    end

    Map.put(context, :spec, spec)
  end

  step "the user sends Claude a message with {string} attached", %{args: [name]} = context do
    context = if context[:claude_blocks], do: context, else: pdf_world(context)
    spec = context[:spec] || HalC2.Test.Pdf.bytes(3, packed: true)
    ask_about(context, "read this", [World.upload(name, "application/pdf", spec)])
    Map.put(context, :spec, spec)
  end

  step "Claude receives {string} as a document it can read without tools",
       %{args: [name]} = context do
    [message] = World.claude_messages(context)
    assert [document] = Enum.filter(message["blocks"], &(&1["type"] == "document"))
    assert document["media_type"] == "application/pdf"
    assert document["sha256"] == Base.encode16(:crypto.hash(:sha256, context.spec), case: :lower)
    # Its path comes along, for what only the file itself can answer.
    assert saved_path(message, name)
    context
  end

  step "a later message in the thread can still ask about it", context do
    # The idle sweep lets go of the thread's Claude process, so the next one has the document
    # only by resuming the conversation, which it is not sent again in.
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    ref = Process.monitor(pid)
    :ok = GenServer.call(pid, :release)
    assert_receive {:DOWN, ^ref, :process, _, _}, HalC2.Test.Wait.ms()

    ask_about(context, "what does it say?", [])
    assert [first, later] = World.claude_messages(context)
    assert later["session"] == first["session"]
    assert Enum.all?(later["blocks"], &(&1["type"] == "text"))
    context
  end

  step "Claude receives the saved path of {string} instead of the document",
       %{args: [name]} = context do
    [message] = Enum.take(World.claude_messages(context), -1)
    assert Enum.all?(message["blocks"], &(&1["type"] == "text"))
    assert File.read!(saved_path(message, name)) == context.spec
    context
  end

  step "the turn does not fail on its size", context do
    assert World.latest_run(context, @thread)["status"] == "completed"

    # What the conversation holds, with room for what Claude says before the 32 MB a request
    # may have.
    turns = context |> World.stream(@thread) |> StreamState.list("provider-turn")
    load = Enum.max_by(turns, & &1["ordinal"])["conversationLoad"]
    assert load["pages"] <= 100
    assert load["bytes"] <= 28 * @mib
    context
  end

  defp pdf_world(context) do
    context
    |> World.fake_providers()
    |> World.log_claude_blocks()
    |> World.create_project("shop")
    |> World.create_thread(@thread)
  end

  defp ask_about(context, text, files) do
    {{:ok, _}, _} =
      World.send_message(context, @thread, text, %{
        "modelSelection" => %{
          "instanceId" => "claudeAgent",
          "model" => "claude-haiku-4-5-20251001"
        },
        "attachments" => files
      })

    World.await_latest_run(context, @thread, "completed")
  end

  defp pdf(name, pages, opts \\ []),
    do: World.upload(name, "application/pdf", HalC2.Test.Pdf.bytes(pages, opts))

  defp picture(name, size), do: World.upload(name, "image/png", :binary.copy(<<7>>, size))

  defp saved_path(message, name) do
    note = ~r/\[Attached file "#{Regex.escape(name)}" is saved at: ([^\]\n]+)\]/
    [_, path] = Regex.run(note, Enum.map_join(message["blocks"], & &1["text"]))
    path
  end

  # --- health, homes, sign-in ----------------------------------------------------------------

  # A `claude` of the scenario's own making, run in place of the fake's command.
  defp claude_script(context, name, body) do
    path = Path.join(Mc.tmp_dir(context.mc, "claude-script"), name)
    File.write!(path, body)
    File.chmod!(path, 0o755)
    World.put_app_env(:claude_command, [path])
    World.reset_provider_caches()
    context
  end

  step "the claude command is not on the path", context do
    context =
      context
      |> World.fake_providers()
      |> write_settings(fn settings ->
        put_in(settings, [Access.key("providers", %{}), "claudeAgent"], %{
          "binaryPath" => "claude"
        })
      end)

    World.put_os_env("PATH", Mc.tmp_dir(context.mc, "empty-path"))
    World.reset_provider_caches()
    context
  end

  step "the claude command is found but cannot be run", context do
    context
    |> World.fake_providers()
    |> claude_script("claude", "#!/nonexistent/interpreter\necho never\n")
  end

  step "the claude version check exits with an error", context do
    context
    |> World.fake_providers()
    |> claude_script("claude", "#!/bin/sh\necho \"2.1.0 (Claude Code)\"\nexit 3\n")
  end

  step "the claude version check does not finish in time", context do
    World.put_app_env(:claude_health_timeout_ms, 300)

    context
    |> World.fake_providers()
    |> claude_script("claude", "#!/bin/sh\nsleep 5\n")
  end

  step "claude runs but does not report its sign-in", context do
    System.put_env("FAKE_CLAUDE_NO_ACCOUNT", "1")
    ExUnit.Callbacks.on_exit(fn -> System.delete_env("FAKE_CLAUDE_NO_ACCOUNT") end)
    context = World.fake_providers(context)
    # The check every MC runs at boot; it reads what `initialize` reports.
    :ok = HalC2.Claude.Provider.load()
    context
  end

  step "Claude is turned off in the provider settings", context do
    context
    |> World.fake_providers()
    |> write_settings(fn settings ->
      plugins =
        put_in(settings, [Access.key("providers", %{}), Access.key("claudeAgent", %{})], %{})

      put_in(plugins, ["providers", "claudeAgent", "enabled"], false)
    end)
  end

  step "the MC has not checked Claude yet since it started", context do
    World.put_app_env(:claude_health_timeout_ms, 10_000)

    context =
      context
      |> World.fake_providers()
      |> claude_script(
        "claude",
        "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then sleep 3; echo \"2.1.0 (Claude Code)\"; exit 0; fi\nexec python3 -u #{sh(Path.expand("../../support/fake_claude.py", __DIR__))} \"$@\"\n"
      )

    task = Task.async(fn -> HalC2.Claude.Provider.entry() end)

    # Until the check it started lands, the entry is the pending one.
    Enum.reduce_while(1..200, nil, fn _, _ ->
      case :persistent_term.get({HalC2.Claude.Provider, :health}, %{}) do
        %{} = records when map_size(records) > 0 ->
          {:halt, :probing}

        _ ->
          Process.sleep(10)
          {:cont, nil}
      end
    end)

    Map.put(context, :health_task, task)
  end

  step "Claude is shown with the message {string}", %{args: [message]} = context do
    assert claude(context.providers)["message"] == message
    if task = context[:health_task], do: Task.await(task, 15_000)
    context
  end

  defp probe_starts(context) do
    Enum.count(World.provider_log(context, "claude"), fn
      %{"argv" => argv} -> "--strict-mcp-config" in argv
      _ -> false
    end)
  end

  step "the MC read a Claude instance's account, commands and agents for a project folder",
       context do
    context = World.fake_providers(context)
    :ok = HalC2.Claude.Provider.load()
    assert {:ok, %{"account" => _}} = HalC2.Claude.Provider.capabilities("claudeAgent")
    Map.put(context, :probe_starts, probe_starts(context))
  end

  step "it checks that instance again within five minutes", context do
    {providers, context} = World.provider_list(context)
    assert claude(providers)
    assert {:ok, _} = HalC2.Claude.Provider.capabilities("claudeAgent")
    context
  end

  step "Claude is not started again to read them", context do
    assert probe_starts(context) == context.probe_starts
    context
  end

  step "refreshing the provider by hand reads them afresh", context do
    {:ok, _} =
      HalC2.Environment.refresh_providers(%{
        "instanceId" => "claudeAgent",
        "refreshModels" => true
      })

    assert probe_starts(context) > context.probe_starts
    context
  end

  step "the MC runs on Windows and {string} on its path is npm's launcher script",
       %{args: [_name]} = context do
    World.put_app_env(:os_type, {:win32, :nt})
    context = World.fake_providers(context)
    root = Mc.tmp_dir(context.mc, "claude-npm-windows")
    bin = Path.join([root, "node_modules", "@anthropic-ai", "claude-code", "bin"])
    File.mkdir_p!(bin)

    exe = Path.join(bin, "claude.exe")

    File.write!(
      exe,
      "#!/bin/sh\nexec python3 -u #{sh(Path.expand("../../support/fake_claude.py", __DIR__))} \"$@\"\n"
    )

    File.chmod!(exe, 0o755)

    launcher = Path.join(root, "claude.cmd")

    File.write!(
      launcher,
      "@echo off\r\n\"%~dp0\\node_modules\\@anthropic-ai\\claude-code\\bin\\claude.exe\" %*\r\n"
    )

    File.chmod!(launcher, 0o755)

    World.put_app_env(:claude_command, [launcher])
    World.reset_provider_caches()
    context |> Map.put(:windows_exe, exe) |> Map.put(:windows_launcher, launcher)
  end

  step "the MC starts the Claude program that script points to", context do
    # The launcher script itself cannot run here; a start happened, so the
    # program it points to is what ran.
    assert HalC2.Claude.Provider.resolve_command([context.windows_launcher]) ==
             [context.windows_exe]

    assert [%{"argv" => _}] =
             Enum.filter(World.provider_log(context, "claude"), &Map.has_key?(&1, "argv"))

    context
  end

  # Codex's "a new Codex app-server is started" names the thread whose turn ran.
  step "the turn runs", context do
    case context[:turn_thread] do
      nil ->
        World.await_runs(context, @thread, ["completed"])
        assert "Hello from claude" in World.replies(context, @thread)

      title ->
        assert "Hello from codex" in World.replies(context, title)
    end

    context
  end

  defp unquote_setting(value) do
    value |> String.trim() |> String.trim("\"")
  end

  step ~r/^the Claude instance's config directory is (?<setting>.+)$/,
       %{args: [setting]} = context do
    context = World.fake_providers(context)

    if setting == "empty" do
      context
    else
      write_settings(context, fn settings ->
        put_in(settings, [Access.key("providers", %{}), "claudeAgent"], %{
          "homePath" => unquote_setting(setting)
        })
      end)
    end
  end

  step ~r/^the MC's environment (?<inherited>sets another Claude config directory|sets the Claude config directory "[^"]+"|sets no Claude config directory)$/,
       %{args: [inherited]} = context do
    cond do
      inherited == "sets another Claude config directory" ->
        World.put_os_env("CLAUDE_CONFIG_DIR", "/other/claude")

      inherited =~ ~r/sets the Claude config directory "([^"]+)"/ ->
        [_, dir] = Regex.run(~r/"([^"]+)"/, inherited)
        World.put_os_env("CLAUDE_CONFIG_DIR", dir)

      true ->
        World.put_os_env("CLAUDE_CONFIG_DIR", nil)
    end

    context
  end

  step ~r/^Claude uses (?<directory>"[^"]+"(?: in the user's home)?)$/,
       %{args: [directory]} = context do
    env =
      World.provider_log(context, "claude")
      |> Enum.find_value(& &1["env"])

    if directory == "\".claude\" in the user's home" do
      refute Map.has_key?(env, "CLAUDE_CONFIG_DIR")
      assert HalC2.Claude.Provider.config_dir() == Path.join(System.user_home!(), ".claude")
    else
      assert env["CLAUDE_CONFIG_DIR"] == unquote_setting(directory)
    end

    context
  end

  @second_home "claude-second-home"

  step "one Claude instance has no config directory set and another is set to {string}",
       %{args: [home]} = context do
    home_dir = Mc.tmp_dir(context.mc, "user-home")
    World.put_os_env("HOME", home_dir)
    World.put_os_env("CLAUDE_CONFIG_DIR", nil)
    World.put_os_env("FAKE_SESSIONS", "1")
    context = World.fake_providers(context)

    context =
      write_settings(context, fn settings ->
        put_in(settings, [Access.key("providerInstances", %{}), @second_home], %{
          "driver" => "claudeAgent",
          "enabled" => true,
          "displayName" => "Claude (second home)",
          "config" => %{"homePath" => home}
        })
      end)

    context = World.launch_on(context, @thread, "claudeAgent", "hello")
    World.await_runs(context, @thread, ["completed"])
    Map.put(context, :user_home, home_dir)
  end

  step "a thread started on the first is moved to the second", context do
    context =
      World.send_turn(context, @thread, "where are we", %{
        "modelSelection" => %{"instanceId" => @second_home, "model" => "sonnet"}
      })

    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  step "Claude continues the same conversation", context do
    starts = for %{"argv" => argv} <- World.provider_log(context, "claude"), do: argv

    native =
      World.stream(context, @thread)
      |> StreamState.list("provider-thread")
      |> Enum.find_value(&get_in(&1, ["nativeThreadRef", "nativeId"]))

    assert ["--resume", native] in pairs(List.last(starts))
    context
  end

  step "a thread that ran on Codex", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "hello from codex")

    World.await_runs(context, @thread, ["completed"])

    assert World.stream(context, @thread)
           |> StreamState.list("provider-thread")
           |> Enum.any?(& &1["nativeThreadRef"])

    context
  end

  step "the user sends the next message to Claude", context do
    context =
      World.send_turn(context, @thread, "hello from claude", %{
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "sonnet"}
      })

    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  step "Claude starts a new conversation and the turn completes", context do
    starts = for %{"argv" => argv} <- World.provider_log(context, "claude"), do: argv
    assert starts != []
    refute "--resume" in List.last(starts)
    assert "Hello from claude" in World.replies(context, @thread)
    context
  end

  # The first turn's session is let go of, as when the MC restarts, and its transcript
  # is left as it is when Claude went down before saving the prompt: without it, or
  # never written at all.
  step ~r/^Claude went down before saving the prompt the MC sent it, leaving its transcript (?<transcript>without it|with only its metadata|nowhere at all)$/,
       %{args: [transcript]} = context do
    World.put_os_env("CLAUDE_CONFIG_DIR", Mc.tmp_dir(context.mc, "claude-unsaved"))
    World.put_os_env("FAKE_SESSIONS", "1")
    context = World.fake_providers(context) |> World.launch_on(@thread, "claudeAgent", "hello")
    World.await_runs(context, @thread, ["completed"])
    release_claude(context)
    [path] = Path.wildcard(Path.join(System.get_env("CLAUDE_CONFIG_DIR"), "projects/*/*.jsonl"))

    case transcript do
      "without it" ->
        kept = path |> File.stream!() |> Enum.reject(&(JSON.decode!(&1)["type"] == "user"))
        File.write!(path, kept)

      # What Claude writes before the message itself, as when the MC stopped in between.
      "with only its metadata" ->
        session = Path.basename(path, ".jsonl")

        File.write!(
          path,
          Enum.map_join(
            [
              %{"type" => "last-prompt", "lastPrompt" => "hello", "sessionId" => session},
              %{"type" => "atis-latch", "sessionId" => session},
              %{"type" => "cost-state", "sessionId" => session}
            ],
            &(JSON.encode!(&1) <> "\n")
          )
        )

      "nowhere at all" ->
        File.rm!(path)
    end

    Map.put(context, :unsaved, native_session(context))
  end

  step "Claude went down working on a {string} objective, before saving the prompt the MC sent it",
       %{args: ["/goal"]} = context do
    World.put_os_env("CLAUDE_CONFIG_DIR", Mc.tmp_dir(context.mc, "claude-unsaved"))
    World.put_os_env("FAKE_SESSIONS", "1")

    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "/goal make the tests pass")

    await_goal(context, &match?(%{"status" => "active", "checks" => 1}, &1))

    # A Stop hook of the user's ends the turn with the goal still open.
    claude_says(context, %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => false,
      "terminal_reason" => "stop_hook_prevented"
    })

    World.await_runs(context, @thread, ["completed"])
    release_claude(context)
    [path] = Path.wildcard(Path.join(System.get_env("CLAUDE_CONFIG_DIR"), "projects/*/*.jsonl"))
    kept = path |> File.stream!() |> Enum.reject(&(JSON.decode!(&1)["type"] == "user"))
    File.write!(path, kept)
    assert %{"status" => "active"} = goal(context)
    Map.put(context, :unsaved, native_session(context))
  end

  step "the thread shows no goal", context do
    assert goal(context) == nil
    context
  end

  step "the user sends the next message in the thread", context do
    context = World.post_message(context, @thread, "hello from claude")
    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  step "Claude is handed the whole thread", context do
    prompts =
      for %{"in" => %{"type" => "user", "message" => %{"content" => content}}} <-
            World.provider_log(context, "claude"),
          do: inspect(content)

    assert List.last(prompts) =~ "<conversation_history>"
    assert List.last(prompts) =~ "hello"
    context
  end

  # The next session after the new one resumes it, not the one Claude never saved.
  step "later messages in the thread do not fail with {string}", %{args: [_]} = context do
    fresh = native_session(context)
    assert fresh != context.unsaved
    release_claude(context)
    context = World.post_message(context, @thread, "and again")
    World.await_runs(context, @thread, ["completed", "completed", "completed"])
    starts = for %{"argv" => argv} <- World.provider_log(context, "claude"), do: argv
    assert ["--resume", fresh] in pairs(List.last(starts))
    context
  end

  defp native_session(context) do
    World.stream(context, @thread)
    |> StreamState.list("provider-thread")
    |> Enum.find_value(&get_in(&1, ["nativeThreadRef", "nativeId"]))
  end

  step "a Claude instance with its own config directory was signed in from a terminal",
       context do
    dir = Mc.tmp_dir(context.mc, "claude-mac-home")

    File.write!(
      Path.join(dir, ".claude.json"),
      JSON.encode!(%{"oauthAccount" => %{"emailAddress" => "mac@example.com"}})
    )

    context = World.fake_providers(context)

    context =
      write_settings(context, fn settings ->
        put_in(settings, [Access.key("providers", %{}), "claudeAgent"], %{"homePath" => dir})
      end)

    Map.put(context, :claude_home, dir)
  end

  step "the user sends a message to that instance", context do
    context = World.launch_on(context, @thread, "claudeAgent", "hello")

    World.await_value(context, @thread, fn state ->
      match?([%{"status" => s}] when s in ["completed", "failed"], StreamState.list(state, "run"))
    end)

    context
  end

  step "Claude runs signed in", context do
    start = Enum.find(World.provider_log(context, "claude"), &Map.has_key?(&1, "argv"))
    assert start["account"] == "mac@example.com"
    assert start["env"]["CLAUDE_CONFIG_DIR"] == context.claude_home
    # HOME is the user's own: Claude finds the login its keychain holds there.
    assert start["env"]["HOME"] == System.user_home!()
    assert "Hello from claude" in World.replies(context, @thread)
    context
  end

  step "a Claude instance with its own config directory is not signed in", context do
    System.put_env("FAKE_CLAUDE_SIGNED_OUT", "1")
    ExUnit.Callbacks.on_exit(fn -> System.delete_env("FAKE_CLAUDE_SIGNED_OUT") end)
    dir = Mc.tmp_dir(context.mc, "claude-signed-out-home")
    context = World.fake_providers(context)

    context =
      write_settings(context, fn settings ->
        put_in(settings, [Access.key("providers", %{}), "claudeAgent"], %{"homePath" => dir})
      end)

    Map.put(context, :claude_home, dir)
  end

  defp last_error(context, title \\ @thread) do
    state = World.await_runs(context, title, ["failed"])
    [session] = StreamState.list(state, "provider-session")
    session["lastError"]
  end

  step "the turn fails saying to run {string} on the MC's machine",
       %{args: [command]} = context do
    assert last_error(context) =~ "run `#{command}` on this environment's machine"
    context
  end

  step "the message names the folder to run it from and the config directory to set", context do
    project = World.project(context)

    assert last_error(context) =~
             ~s(from "#{project.root}", with CLAUDE_CONFIG_DIR set to "#{context.claude_home}")

    context
  end

  step "says to start a new thread afterwards, or to check the instance's credentials when it uses an API key",
       context do
    error = last_error(context)
    assert error =~ "then start a new thread"
    assert error =~ "check this instance's configured credentials"
    context
  end

  # --- skills --------------------------------------------------------------------------

  # Claude's own home for the scenario, so its skills and settings are the
  # scenario's, never this machine's.
  defp skills_home(context) do
    dir =
      context[:skills_home] ||
        (
          dir = Mc.tmp_dir(context.mc, "claude-skills-home")
          World.put_os_env("CLAUDE_CONFIG_DIR", dir)
          dir
        )

    {Map.put(context, :skills_home, dir), dir}
  end

  defp write_skill_file(base, name, body) do
    path = Path.join([base, name, "SKILL.md"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, body)
  end

  defp project_skill(
         context,
         name,
         body \\ "---\ndescription: Does the review\n---\nReview it.\n"
       ) do
    {context, _home} = skills_home(context)
    root = context[:workspace] || World.project(context).root
    write_skill_file(Path.join([root, ".claude", "skills"]), name, body)
    context
  end

  defp open_skill_list(context, cwd \\ nil) do
    cwd = cwd || context[:workspace] || World.project(context).root

    {:ok, _} =
      HalC2.Environment.refresh_providers(%{"instanceId" => "claudeAgent", "cwd" => cwd})

    {providers, context} = World.provider_list(context)

    snapshot =
      Enum.find(
        claude(providers)["workspaceSnapshots"] || [],
        &(&1["cwd"] == cwd)
      )

    context
    |> Map.put(:providers, providers)
    |> Map.put(:skills, (snapshot && snapshot["skills"]) || [])
    |> Map.put(:slash_commands, (snapshot && snapshot["slashCommands"]) || [])
  end

  step ~r/^a project with commands under its "\.claude\/commands"$/, context do
    root = World.project(context).root
    dir = Path.join([root, ".claude", "commands"])
    File.mkdir_p!(Path.join(dir, "db"))

    File.write!(
      Path.join(dir, "deploy.md"),
      "---\ndescription: Ships the app\nargument-hint: [env]\n---\nDeploy to $ARGUMENTS.\n"
    )

    File.write!(Path.join([dir, "db", "migrate.md"]), "\nRuns the migrations\n")
    project_skill(context, "review")
  end

  step ~r/^a Claude skill whose frontmatter description contains an unquoted ": "$/, context do
    project_skill(
      context,
      "triage",
      "---\ndescription: Sorts issues: bugs first\ndisable-model-invocation: true\n---\nSort.\n"
    )

    project_skill(context, "broken", "---\ndescription: [never closed\n---\nBody.\n")
  end

  step "the skill picker is opened", context do
    context = World.fake_providers(context)
    open_skill_list(context)
  end

  step "the skill is listed with its invocation metadata", context do
    assert %{"description" => "Sorts issues: bugs first", "userInvocationOnly" => true} =
             offered(context, "triage")

    context
  end

  step "a skill with malformed structure is still left out", context do
    refute offered(context, "broken")
    context
  end

  step "the user opens the slash menu in a thread of that project", context do
    context = World.fake_providers(context)
    open_skill_list(context)
  end

  step "those commands are listed, not only the ones found in the MC's directory", context do
    commands = Map.new(context.slash_commands, &{&1["name"], &1})

    assert %{"description" => "Ships the app", "input" => %{"hint" => "[env]"}} =
             commands["deploy"]

    assert %{"description" => "Runs the migrations"} = commands["migrate"]
    assert commands["compact"]
    context
  end

  step "if command discovery fails the workspace's skills are still listed", context do
    dir = Path.join([World.project(context).root, ".claude", "commands"])
    File.chmod!(dir, 0o000)
    ExUnit.Callbacks.on_exit(fn -> File.chmod(dir, 0o755) end)
    context = open_skill_list(context)
    File.chmod!(dir, 0o755)

    assert Enum.map(context.slash_commands, & &1["name"]) == ["compact"]
    assert offered(context, "review")
    context
  end

  defp offered(context, name),
    do: Enum.find(context.skills, &(&1["name"] == name))

  step ~r/^a Claude skill "([^"]+)" in (.+)$/, %{args: [name, folder]} = context do
    {context, home} = skills_home(context)
    root = World.project(context).root

    {base, description} =
      case folder do
        "the skills folder of Claude's config directory" ->
          {Path.join(home, "skills"), "The user's own review"}

        "the project's .claude/skills" ->
          {Path.join([root, ".claude", "skills"]), "Reviews code"}

        "the project's .agents/skills" ->
          {Path.join([root, ".agents", "skills"]), "Reviews code"}
      end

    write_skill_file(base, name, "---\ndescription: #{description}\n---\nReview it.\n")
    context
  end

  # Claude's plugin registry and `enabledPlugins`, as `/plugin install` leaves them:
  # `acme` is on, `tidy` is installed but switched off.
  step "the Claude plugin {string} is installed and enabled and has the skill {string}",
       %{args: [plugin, skill]} = context do
    {context, home} = skills_home(context)

    install = fn name ->
      path = Path.join([home, "plugins", "cache", "market", name, "1.0.0"])

      write_skill_file(Path.join(path, "skills"), if(name == plugin, do: skill, else: "fmt"), """
      ---
      description: From #{name}
      ---
      Do it.
      """)

      {"#{name}@market", [%{"scope" => "user", "installPath" => path, "version" => "1.0.0"}]}
    end

    plugins = Map.new([install.(plugin), install.("tidy")])

    File.write!(
      Path.join([home, "plugins", "installed_plugins.json"]),
      JSON.encode!(%{"version" => 2, "plugins" => plugins})
    )

    settings = Path.join(home, "settings.json")

    File.write!(
      settings,
      JSON.encode!(%{"enabledPlugins" => %{"#{plugin}@market" => true, "tidy@market" => false}})
    )

    context
  end

  # An installed `acme` plugin, and a `notes` plugin as Claude syncs one from claude.ai:
  # under the signed-in account's folder, listed by its manifest and marked in use.
  step "Claude Code has plugins synced from the user's claude.ai account", context do
    {context, home} = skills_home(context)
    World.put_os_env("CLAUDE_CODE_OAUTH_TOKEN", nil)
    org = "11111111-1111-4111-8111-111111111111"
    account = "22222222-2222-4222-8222-222222222222"
    synced = Path.join([home, "plugins", "synced"])
    bucket = Path.join(synced, "#{org}_#{account}")
    local = Path.join([home, "plugins", "cache", "market", "acme", "1.0.0"])

    write_skill_file(Path.join(local, "skills"), "review", "Review it.\n")
    write_skill_file(Path.join([bucket, "notes", "skills"]), "digest", "Sum it up.\n")

    for {path, json} <- [
          {Path.join(home, ".claude.json"),
           %{"oauthAccount" => %{"organizationUuid" => org, "accountUuid" => account}}},
          {Path.join(home, "settings.json"), %{"enabledPlugins" => %{"acme@market" => true}}},
          {Path.join([home, "plugins", "installed_plugins.json"]),
           %{
             "version" => 2,
             "plugins" => %{"acme@market" => [%{"scope" => "user", "installPath" => local}]}
           }},
          {Path.join(bucket, "manifest.json"),
           %{"plugins" => [%{"pluginId" => "p1", "name" => "notes"}]}}
        ],
        do: File.write!(path, JSON.encode!(json))

    File.write!(Path.join(synced, ".bucket-#{org}_#{account}"), "")
    context
  end

  step "HAL-C2 lists available skills for a Claude thread", context do
    context |> World.fake_providers() |> open_skill_list()
  end

  step "skills from those synced plugins are offered alongside locally installed plugin skills",
       context do
    for name <- ["notes:digest", "acme:review"],
        do: assert(%{"scope" => "plugin", "enabled" => true} = offered(context, name))

    context
  end

  step ~r/^"(?<name>[a-z0-9_-]+:[a-z0-9_-]+)" is offered$/, %{args: [name]} = context do
    assert %{"scope" => "plugin", "enabled" => true} = offered(context, name)
    context
  end

  step "the skills of a disabled plugin are not", context do
    refute Enum.any?(context.skills, &(&1["name"] in ["tidy:fmt", "fmt"]))
    context
  end

  step "the user opens the skill list in a Claude thread", context do
    context = World.fake_providers(context)
    open_skill_list(context)
  end

  step "the user opens the skill list in that thread", context do
    context = World.fake_providers(context)
    open_skill_list(context, context.workspace)
  end

  step ~r/^"([^"]+)" is (offered to Claude|not offered to Claude|shown as off)$/,
       %{args: [name, state]} = context do
    skill = offered(context, name)

    case state do
      "offered to Claude" -> assert skill && skill["enabled"] == true
      "not offered to Claude" -> assert skill == nil
      "shown as off" -> assert skill && skill["enabled"] == false
    end

    context
  end

  step "the project has the Claude skill {string}", %{args: [name]} = context do
    context = World.fake_providers(context)
    project_skill(context, name)
  end

  step "the project has the Claude skills {string} and {string}",
       %{args: [first, second]} = context do
    context = World.fake_providers(context)
    context |> project_skill(first) |> project_skill(second)
  end

  step "the project has the Claude skills {string} and {string}, which only the user may invoke",
       %{args: [first, second]} = context do
    context = World.fake_providers(context)
    body = "---\ndescription: Only on request\ndisable-model-invocation: true\n---\nDo it.\n"
    context |> project_skill(first, body) |> project_skill(second, body)
  end

  # Upstream #19485: the earlier skill is named with where its instructions are.
  step "Claude is told the user asked for {string} and where its instructions are",
       %{args: [name]} = context do
    root = World.project(context).root
    path = Path.join([root, ".claude", "skills", name, "SKILL.md"])

    assert hd(last_user_texts(context)) ==
             "/#{name} [The user invoked this skill. Follow the instructions at: #{path}] the diff, then"

    context
  end

  step "the project has the Claude skills {string} and {string}, and the header of {string} is malformed",
       %{args: [first, second, _broken]} = context do
    context = World.fake_providers(context)
    context = project_skill(context, first)
    project_skill(context, second, "---\nname: [unclosed\n---\nbody\n")
  end

  step ~r/^"([^"]+)" is offered and "([^"]+)" is not$/, %{args: [good, bad]} = context do
    assert offered(context, good)
    refute offered(context, bad)
    context
  end

  # Where each settings file of the layering lives, for this scenario.
  defp settings_file(context, which) do
    {_context, home} = skills_home(context)
    root = World.project(context).root
    workspace = context[:workspace] || root

    case which do
      "the user's Claude settings" ->
        Path.join(home, "settings.json")

      "the project's Claude settings" ->
        Path.join([workspace, ".claude", "settings.json"])

      "the project's local Claude settings" ->
        Path.join([workspace, ".claude", "settings.local.json"])

      "the repository root's local Claude settings" ->
        Path.join([context.repo_root, ".claude", "settings.local.json"])

      "the repository root's shared Claude settings" ->
        Path.join([context.repo_root, ".claude", "settings.json"])

      "the organisation's managed Claude settings" ->
        managed_file(context)
    end
  end

  defp managed_file(context) do
    case Application.get_env(:hal_c2, :claude_managed_settings_path) do
      nil ->
        path = Path.join(Mc.tmp_dir(context.mc, "claude-managed"), "managed-settings.json")
        World.put_app_env(:claude_managed_settings_path, path)
        path

      path ->
        path
    end
  end

  defp switch_skill(context, which, name, value) do
    {context, _home} = skills_home(context)
    path = settings_file(context, which)
    File.mkdir_p!(Path.dirname(path))

    settings =
      case File.read(path) do
        {:ok, text} -> JSON.decode!(text)
        _ -> %{}
      end

    overrides = Map.put(settings["skillOverrides"] || %{}, name, value)
    File.write!(path, JSON.encode!(Map.put(settings, "skillOverrides", overrides)))
    context
  end

  # A folder inside a git repository, for the layering rows that name its root:
  # the workspace the thread runs in, with the skill in it.
  defp in_repository(context) do
    if context[:repo_root] do
      context
    else
      repo = Mc.tmp_dir(context.mc, "skills-repo")
      File.mkdir_p!(Path.join(repo, ".git"))
      workspace = Path.join(repo, "shop")
      File.mkdir_p!(workspace)

      context
      |> Map.put(:repo_root, repo)
      |> Map.put(:workspace, workspace)
    end
  end

  step "the user's settings switch it off and the managed policy switches it on", context do
    context = switch_skill(context, "the user's Claude settings", "review", "off")
    switch_skill(context, "the organisation's managed Claude settings", "review", "on")
  end

  step "a settings file switches it off but holds a value Claude cannot read", context do
    {context, _home} = skills_home(context)
    path = settings_file(context, "the user's Claude settings")
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      JSON.encode!(%{"skillOverrides" => %{"review" => "off", "other" => "maybe"}})
    )

    context
  end

  step ~r/^(.+) switch(?:es)? "([^"]+)" (off|on)$/, %{args: [file, name, state]} = context do
    context =
      if file =~ "repository root", do: in_repository(context), else: context

    # The project of the layering rows is the workspace inside the repository.
    context = if context[:repo_root], do: project_skill(context, name), else: context
    switch_skill(context, file, name, state)
  end

  step "the project has a Claude skill in the folder {string} whose header names it {string}",
       %{args: [folder, header_name]} = context do
    context = World.fake_providers(context)

    project_skill(
      context,
      folder,
      "---\nname: #{header_name}\ndescription: Reviews code\n---\nReview it.\n"
    )
  end

  step "the skill is offered in the Claude thread as {string}", %{args: [name]} = context do
    assert offered(context, name)
    context
  end

  step "Claude's skill settings switch it on or off under {string}",
       %{args: [name]} = context do
    context = switch_skill(context, "the user's Claude settings", name, "off")
    context = open_skill_list(context)
    assert offered(context, name)["enabled"] == false
    context
  end

  step ~r/^another skill "([^"]+)" in the project's \.claude\/skills$/,
       %{args: [name]} = context do
    project_skill(context, name, "---\ndescription: The project's review\n---\nReview it.\n")
  end

  step ~r/^"([^"]+)" is listed once, with the description of the user's own skill$/,
       %{args: [name]} = context do
    matches = Enum.filter(context.skills, &(&1["name"] == name))
    assert [%{"description" => "The user's own review", "scope" => "user"}] = matches
    context
  end

  step "the project has a Claude skill {string} whose file has no header",
       %{args: [name]} = context do
    context = World.fake_providers(context)
    project_skill(context, name, "# Notes\n\nJust a body.\n")
  end

  step ~r/^"([^"]+)" is offered without a description$/, %{args: [name]} = context do
    skill = offered(context, name)
    assert skill
    refute Map.has_key?(skill, "description")
    context
  end

  step "its header says Claude must not start it by itself", context do
    rewrite_skill(context, "deploy", "---\ndisable-model-invocation: true\n---\nShip it.\n")
  end

  step "its header says so with {string} or {string} instead of {string}",
       %{args: [yes, on, _true]} = context do
    context =
      rewrite_skill(context, "deploy", "---\ndisable-model-invocation: #{yes}\n---\nShip it.\n")

    # The same reading for the other spelling, checked through the parser.
    assert {:ok, frontmatter} =
             HalC2.Claude.Skills.frontmatter("---\ndisable-model-invocation: #{on}\n---\n")

    assert frontmatter["disable-model-invocation"] in [true, on]
    context
  end

  step "Claude's skill settings set it to user-invocable-only", context do
    switch_skill(context, "the user's Claude settings", "deploy", "user-invocable-only")
  end

  defp rewrite_skill(context, name, body) do
    root = context[:workspace] || World.project(context).root
    write_skill_file(Path.join([root, ".claude", "skills"]), name, body)
    context
  end

  step ~r/^"([^"]+)" is offered and marked as started only by the user$/,
       %{args: [name]} = context do
    skill = offered(context, name)
    assert skill["enabled"] == true
    assert skill["userInvocationOnly"] == true
    context
  end

  step "a thread's workspace is a folder nested inside a git repository", context do
    context = context |> World.fake_providers() |> in_repository()
    project_skill(context, "review")
  end

  step "the repository root's shared Claude settings switch the skill {string} off",
       %{args: [name]} = context do
    switch_skill(context, "the repository root's shared Claude settings", name, "off")
  end

  step "Claude settings in folders above a workspace that is in no repository are not read either",
       context do
    parent = Mc.tmp_dir(context.mc, "skills-no-repo")
    child = Path.join(parent, "child")
    File.mkdir_p!(child)

    context =
      context
      |> Map.put(:workspace, child)
      |> project_skill("review")

    path = Path.join([parent, ".claude", "settings.local.json"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, JSON.encode!(%{"skillOverrides" => %{"review" => "off"}}))

    context = open_skill_list(context, child)
    assert offered(context, "review")["enabled"] == true
    context
  end

  step ~r/^the managed Claude settings at (.+) switch the skill "([^"]+)" off$/,
       %{args: [place, name]} = context do
    context = context |> World.fake_providers() |> project_skill(name)
    os = Application.get_env(:hal_c2, :os_type, :os.type())

    file =
      if place =~ "program data" do
        # Windows names its place from PROGRAMDATA, which the scenario can write.
        World.put_os_env("PROGRAMDATA", Mc.tmp_dir(context.mc, "programdata"))
        HalC2.Claude.Skills.default_managed_path(os)
      else
        expected = place |> String.trim() |> String.trim("\"")
        assert HalC2.Claude.Skills.default_managed_path(os) == expected
        path = Path.join(Mc.tmp_dir(context.mc, "claude-managed"), "managed-settings.json")
        World.put_app_env(:claude_managed_settings_path, path)
        path
      end

    File.mkdir_p!(Path.dirname(file))
    File.write!(file, JSON.encode!(%{"skillOverrides" => %{name => "off"}}))
    context
  end

  step "the project's Claude settings hold comments and a trailing comma, and switch the skill {string} off",
       %{args: [name]} = context do
    context = context |> World.fake_providers() |> project_skill(name)
    root = World.project(context).root
    path = Path.join([root, ".claude", "settings.json"])
    File.mkdir_p!(Path.dirname(path))

    File.write!(path, """
    {
      // the team's switches
      "skillOverrides": {
        /* held back for now */
        "#{name}": "off",
      },
    }
    """)

    context
  end

  step "the project's Claude settings hold a \"//\" comment ended by a lone carriage return",
       context do
    context = context |> World.fake_providers() |> project_skill("review")
    root = World.project(context).root
    path = Path.join([root, ".claude", "settings.json"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "{\n  // the team's switches" <> <<13>>)
    Map.put(context, :settings_path, path)
  end

  step "the line after it switches the skill {string} off", %{args: [name]} = context do
    File.write!(
      context.settings_path,
      "  \"skillOverrides\": {\"#{name}\": \"off\"}\n}\n",
      [:append]
    )

    context
  end

  step "the MC's environment sets the Claude config directory to {string}",
       %{args: [dir]} = context do
    World.put_os_env("CLAUDE_CONFIG_DIR", dir)
    workspace = Mc.tmp_dir(context.mc, "shop")
    write_skill_file(Path.join([workspace, "claude-config", "skills"]), "review", "body\n")
    context |> World.fake_providers() |> Map.put(:workspace, workspace)
  end

  step "the Claude instance has no config directory of its own", context do
    context
  end

  step "the user opens the skill list in a thread whose folder is {string}",
       %{args: [_folder]} = context do
    open_skill_list(context, context.workspace)
  end

  step "skills are read from {string}", %{args: [path]} = context do
    skill = offered(context, "review")
    assert skill
    assert String.ends_with?(path, "claude-config/skills")

    assert skill["path"] ==
             Path.join([context.workspace, "claude-config", "skills", "review", "SKILL.md"])

    context
  end

  step "a config directory written with a leading {string} is not expanded to the user's home",
       %{args: [_tilde]} = context do
    World.put_os_env("CLAUDE_CONFIG_DIR", "~/claude-config")

    write_skill_file(
      Path.join([context.workspace, "~", "claude-config", "skills"]),
      "tilde",
      "body\n"
    )

    context = open_skill_list(context, context.workspace)
    assert offered(context, "tilde")
    context
  end

  step "the Claude instance is disabled", context do
    context = context |> World.fake_providers() |> project_skill("review")

    write_settings(context, fn settings ->
      plugins =
        put_in(settings, [Access.key("providers", %{}), Access.key("claudeAgent", %{})], %{})

      put_in(plugins, ["providers", "claudeAgent", "enabled"], false)
    end)
  end

  step "a client asks for the skills of a project folder", context do
    open_skill_list(context)
  end

  step "no skills are listed and no skill folder is read", context do
    assert context.skills == []
    context
  end

  # --- skill mentions -----------------------------------------------------------------------

  defp last_user_texts(context) do
    World.provider_log(context, "claude")
    |> Enum.filter(&(get_in(&1, ["in", "type"]) == "user"))
    |> List.last()
    |> get_in(["in", "message", "content"])
    |> case do
      text when is_binary(text) -> [text]
      blocks -> for %{"type" => "text", "text" => text} <- blocks, do: text
    end
  end

  step "the user sends {string} to Claude", %{args: [message]} = context do
    context = Map.put(context, :sent_message, message)

    if context[:thread_open] do
      context = World.post_message(context, @thread, message)
      World.await_runs(context, @thread, ["completed", "completed"])
      context
    else
      context = World.launch_on(context, @thread, "claudeAgent", message)
      World.await_runs(context, @thread, ["completed"])
      context
    end
  end

  step "Claude runs its {string} skill", %{args: [name]} = context do
    assert List.last(last_user_texts(context)) =~ ~r{^/#{name}(\s|$)}
    context
  end

  step "the rest of the message still reaches Claude", context do
    assert hd(last_user_texts(context)) == "Please"
    assert List.last(last_user_texts(context)) == "/review the diff"
    context
  end

  step "Claude receives the message exactly as typed", context do
    assert [text] = last_user_texts(context)
    assert text == context.sent_message
    context
  end

  step "Claude receives the message as plain text", context do
    assert ["Please $review the diff"] = last_user_texts(context)
    context
  end

  step "Claude runs the skill {string} with the rest of the message as its request",
       %{args: [name]} = context do
    assert List.last(last_user_texts(context)) == "/#{name} now"
    context
  end

  step "the earlier mention reaches Claude as {string}", %{args: [mention]} = context do
    assert hd(last_user_texts(context)) =~ mention
    context
  end

  step "Claude runs the skill {string}", %{args: [name]} = context do
    assert List.last(last_user_texts(context)) =~ ~r{^/#{name}(\s|$)}
    context
  end

  step ~r/^the project has the Claude skill "([^"]+)" and (.+)$/,
       %{args: [name, state]} = context do
    context = context |> World.fake_providers() |> project_skill(name)

    case state do
      "the skill is switched off" ->
        switch_skill(context, "the user's Claude settings", name, "off")

      "the skill is marked not user-invocable" ->
        rewrite_skill(context, name, "---\nuser-invocable: false\n---\nReview it.\n")

      "the skill was removed since the last message" ->
        context = World.launch_on(context, @thread, "claudeAgent", "Please $review the diff")
        World.await_runs(context, @thread, ["completed"])

        root = World.project(context).root
        File.rm_rf!(Path.join([root, ".claude", "skills", name]))
        Map.put(context, :thread_open, true)
    end
  end

  # --- MCP tool presentation -------------------------------------------------------------

  # Claude Code names an MCP tool use in the assistant message's `tool_use_meta`; the
  # second call has no entry, as from a Claude Code that sends none.
  step "Claude calls an MCP tool", context do
    context = running_turn(context)

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-mcp",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "mcp-scrape",
            "name" => "mcp__claude_ai_Firecrawl__firecrawl_scrape",
            "input" => %{"url" => "https://example.com"}
          },
          %{
            "type" => "tool_use",
            "id" => "mcp-map",
            "name" => "mcp__claude_ai_Firecrawl__firecrawl_map",
            "input" => %{"url" => "https://example.com"}
          }
        ]
      },
      "tool_use_meta" => [
        %{
          "id" => "mcp-scrape",
          "display_name" => "Firecrawl scrape",
          "server_display_name" => "Firecrawl",
          "icon_url" => "https://www.google.com/s2/favicons?domain=firecrawl.dev&sz=64"
        }
      ]
    })

    claude_says(context, %{
      "type" => "user",
      "message" => %{
        "content" => [
          %{"type" => "tool_result", "tool_use_id" => "mcp-scrape", "content" => "scraped"},
          %{"type" => "tool_result", "tool_use_id" => "mcp-map", "content" => "mapped"}
        ]
      }
    })

    claude_says(context, %{"type" => "result", "subtype" => "success"})
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the item is titled with the tool's display name and server, with its icon", context do
    items = mcp_items(context)

    assert %{
             "type" => "dynamic_tool",
             "status" => "completed",
             "title" => "Firecrawl scrape",
             "toolSource" => %{
               "key" => "mcp:firecrawl",
               "name" => "Firecrawl",
               "kind" => "integration",
               "icon" => %{
                 "_tag" => "themed-logo",
                 "logoUrl" => "https://www.google.com/s2/favicons?domain=firecrawl.dev&sz=64"
               }
             }
           } = items["mcp-scrape"]

    context
  end

  step "the raw name like {string} is not shown", context do
    items = mcp_items(context)
    # Without Claude's own names for them, both are made from the tool's name.
    assert %{
             "title" => "Firecrawl map",
             "toolSource" => %{"key" => "mcp:firecrawl", "name" => "Firecrawl"}
           } = items["mcp-map"]

    for {_id, item} <- items, do: refute(item["title"] =~ ~r/mcp__/i)
    context
  end

  defp mcp_items(context) do
    for item <- StreamState.list(World.stream(context, @thread), "turn-item"),
        item["toolName"] in [
          "mcp__claude_ai_Firecrawl__firecrawl_scrape",
          "mcp__claude_ai_Firecrawl__firecrawl_map"
        ],
        into: %{},
        do: {if(item["toolName"] =~ "scrape", do: "mcp-scrape", else: "mcp-map"), item}
  end

  # --- MCP elicitation -----------------------------------------------------------------

  # The fake's MCP tool elicits mid-turn ("mcp confirm" and friends); the tool
  # is told the answer's action and says "elicitation ACTION" before the turn ends.
  step "a Claude thread is running", context do
    context
    |> World.fake_providers()
    |> World.launch_on(@thread, "claudeAgent", "hello")
    |> Map.put(:thread, @thread)
    |> tap(&World.await_runs(&1, @thread, ["completed"]))
  end

  step "an MCP tool asks the user to confirm what it is about to do", context do
    context = World.post_message(context, @thread, "mcp confirm")
    Map.put(context, :request, World.await_request(context, @thread))
  end

  step "the user is asked to approve, decline or cancel", context do
    assert %{"kind" => "mcp-elicitation", "status" => "pending"} = context.request

    item =
      Enum.find(
        World.entities(context, @thread, "turn-item"),
        &(&1["requestId"] == context.request["id"])
      )

    assert %{"prompt" => "Delete the file?", "appName" => "demo", "options" => options} = item

    assert options ==
             [
               %{"decision" => "cancel", "label" => "Cancel"},
               %{"decision" => "decline", "label" => "Decline"},
               %{"decision" => "acceptForSession", "label" => "Always allow this session"},
               %{"decision" => "accept", "label" => "Approve"}
             ]

    context
  end

  step "the tool waits for the user's answer", context do
    assert [%{"status" => "completed"}, %{"status" => "running"}] =
             World.runs(context, @thread)

    refute Enum.any?(World.replies(context, @thread), &(&1 =~ "elicitation"))
    context
  end

  step "an MCP tool on Claude asked the user to confirm what it is about to do", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "mcp confirm twice")
      |> Map.put(:thread, @thread)

    Map.put(context, :request, World.await_request(context, @thread))
  end

  step "the user approves", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => context.request["id"],
        "decision" => "accept"
      })

    context
  end

  step "the tool goes on with that request", context do
    # The tool was told accept: it asks its second question instead of ending denied.
    request = World.await_request(context, @thread)
    assert %{"kind" => "mcp-elicitation", "status" => "pending"} = request
    Map.put(context, :request2, request)
  end

  step "the next request from that tool asks the user again", context do
    assert context.request2["createdAt"] >= context.request["createdAt"]

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => context.request2["id"],
        "decision" => "accept"
      })

    World.await_runs(context, @thread, ["completed"])
    assert Enum.any?(World.replies(context, @thread), &(&1 == "elicitation accept"))
    context
  end

  step ~r/^an MCP tool on Claude asks the user for (?<request>.+)$/,
       %{args: [request]} = context do
    text =
      case request do
        "a sign-in at a web address" -> "mcp sign in"
        "values to fill in a form" -> "mcp form"
        "input it does not describe" -> "mcp undescribed"
      end

    context
    |> World.fake_providers()
    |> World.launch_on(@thread, "claudeAgent", text)
    |> Map.put(:thread, @thread)
  end

  step "Claude cancels it without asking the user", context do
    World.await_runs(context, @thread, ["completed"])
    assert Enum.any?(World.replies(context, @thread), &(&1 == "elicitation cancel"))
    assert World.entities(context, @thread, "runtime-request") == []
    context
  end

  # "mcp confirm twice": the demo server asks again once its first request is accepted.
  step "an MCP server asks for input through Claude", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "mcp confirm twice")
      |> Map.put(:thread, @thread)

    Map.put(context, :request, World.await_request(context, @thread))
  end

  step "the request is accepted", context do
    assert elicitation_answer(context, "elicit-1") == "accept"

    assert %{"status" => "resolved", "decision" => "acceptForSession"} =
             runtime_request(context, context.request["id"])

    context
  end

  step "the same server's later requests in that session are not asked again", context do
    # The server's second request in the turn went through without a new ask.
    World.await_runs(context, @thread, ["completed"])
    assert "elicitation accept" in World.replies(context, @thread)

    # So did a request in the session's next turn.
    context = World.post_message(context, @thread, "mcp confirm")
    World.await_runs(context, @thread, ["completed", "completed"])

    assert Enum.count(World.replies(context, @thread), &(&1 == "elicitation accept")) == 2
    assert [_asked_once] = World.entities(context, @thread, "runtime-request")
    context
  end

  # "mcp form": a form with fields the approval card cannot present.
  step "an MCP server asks Claude for a form the client cannot present", context do
    context
    |> World.fake_providers()
    |> World.launch_on(@thread, "claudeAgent", "mcp form")
    |> Map.put(:thread, @thread)
  end

  step "the MC handles the request", context do
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the server receives a cancellation without attributing a refusal to the user",
       context do
    assert elicitation_answer(context, "elicit-1") == "cancel"
    assert "elicitation cancel" in World.replies(context, @thread)
    assert World.entities(context, @thread, "runtime-request") == []
    context
  end

  defp runtime_request(context, id),
    do: Enum.find(World.entities(context, @thread, "runtime-request"), &(&1["id"] == id))

  # What the MC answered the fake CLI's control request `native` with.
  defp control_answer(context, native) do
    entry =
      World.await_provider_log(
        context,
        "claude",
        &(get_in(&1, ["in", "type"]) == "control_response" and
            get_in(&1, ["in", "response", "request_id"]) == native)
      )

    get_in(entry, ["in", "response", "response"])
  end

  defp elicitation_answer(context, native), do: control_answer(context, native)["action"]
  defp permission_answer(context, native), do: control_answer(context, native)

  # --- Approval feedback ---------------------------------------------------------------

  # "subagent and parent approve run": the subagent asks to run the command while the
  # parent asks to run "git push" beside it, each under its own request.
  step "a Claude subagent waits on approval to run a command", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "subagent and parent approve run: npm test")
      |> Map.put(:thread, @thread)

    requests =
      World.await_value(context, @thread, fn state ->
        pending =
          state
          |> HalC2.StreamState.list("runtime-request")
          |> Enum.filter(&(&1["status"] == "pending"))

        length(pending) == 2 && pending
      end)

    Map.merge(context, %{
      subagent_request: Enum.find(requests, &(&1["id"] =~ ":perm-agent-")),
      parent_request: Enum.find(requests, &(&1["id"] =~ ":perm-parent"))
    })
  end

  step "the parent thread waits on an approval of its own", context do
    assert %{"kind" => "command", "status" => "pending"} = context.parent_request
    context
  end

  step "the user types {string} and sends it as the answer to the subagent's approval",
       %{args: [feedback]} = context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => context.subagent_request["id"],
        "feedback" => feedback
      })

    Map.put(context, :feedback, feedback)
  end

  step "the subagent's command is declined with that feedback", context do
    "runtime-request:claudeAgent:" <> native = context.subagent_request["id"]
    answer = permission_answer(context, native)
    assert answer["behavior"] == "deny"
    assert answer["message"] =~ context.feedback

    assert %{"status" => "resolved", "decision" => "decline", "feedback" => feedback} =
             runtime_request(context, context.subagent_request["id"])

    assert feedback == context.feedback
    context
  end

  step "the parent's approval still waits for an answer", context do
    assert %{"status" => "pending"} =
             runtime_request(context, context.parent_request["id"])

    refute Enum.any?(
             World.provider_log(context, "claude"),
             &(get_in(&1, ["in", "response", "request_id"]) == "perm-parent")
           )

    context
  end

  step "the reply is shown in the thread without starting a parent turn", context do
    item =
      Enum.find(
        World.entities(context, @thread, "turn-item"),
        &(&1["requestId"] == context.subagent_request["id"])
      )

    assert %{"type" => "approval_request", "feedback" => feedback} = item
    assert feedback == context.feedback

    refute Enum.any?(
             World.entities(context, @thread, "message"),
             &(&1["role"] == "user" and &1["text"] =~ context.feedback)
           )

    assert [%{"status" => "running"}] = World.runs(context, @thread)
    context
  end

  step "an MCP tool on Claude is waiting for the user to confirm", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "mcp confirm")
      |> Map.put(:thread, @thread)

    Map.put(context, :request, World.await_request(context, @thread))
  end

  step "the Claude session stops", context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, @thread)
      })

    World.await_runs(context, @thread, ["interrupted"])
    context
  end

  step "the request is cancelled", context do
    assert [%{"status" => "cancelled"}] = World.entities(context, @thread, "runtime-request")
    context
  end

  step "answering it afterwards fails as no longer pending", context do
    assert {:error, _} =
             HalC2.Claude.ThreadRuntime.respond(
               World.thread_id(context, @thread),
               context.request["id"],
               %{"decision" => "accept"}
             )

    context
  end

  # --- Full access and Claude's own permission settings ------------------------------

  step "the project's or the managed Claude settings restrict bypassing permissions",
       context do
    {context, _home} = skills_home(context)
    path = settings_file(context, "the project's Claude settings")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, ~s({"permissions": {"disableBypassPermissionsMode": "disable"}}))
    context
  end

  step "a Claude thread in Full access wants to run a tool those settings guard", context do
    context = running_turn(context)
    claude_asks(context, "perm-guarded", "Bash", %{"command" => "rm -rf build"})
  end

  step "the user is asked for permission", context do
    # Those settings leave Auto allowed, so Full access falls back to it.
    assert flag_value(last_argv(context), "--permission-mode") == "auto"

    World.await_value(context, @thread, fn state ->
      match?([%{"status" => "pending"}], StreamState.list(state, "runtime-request"))
    end)

    context
  end

  step "the thread says Claude's settings limited Full access", context do
    assert [notice] = bypass_notices(context)
    assert notice =~ "Claude's settings turn off bypassing permissions"
    context
  end

  step "the project's Claude settings cannot be read", context do
    {context, _home} = skills_home(context)
    path = settings_file(context, "the project's Claude settings")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, ~s({"permissions": {"allow": [}))
    Map.put(context, :broken_settings, path)
  end

  step "a Claude thread in Full access runs a turn", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "which mode")

    World.await_runs(context, @thread, ["completed"])
    Map.put(context, :thread, @thread)
  end

  step "that turn asks the user before Claude's tools run", context do
    assert flag_value(last_argv(context), "--permission-mode") == "default"
    assert World.replies(context, @thread) == ["mode default"]
    assert [notice] = bypass_notices(context)
    assert notice =~ "could not read Claude's settings"
    context
  end

  step "the next turn reads the settings again", context do
    File.write!(context.broken_settings, ~s({"permissions": {"allow": []}}))
    context = World.post_message(context, @thread, "which mode")
    World.await_runs(context, @thread, ["completed", "completed"])
    assert World.replies(context, @thread) == ["mode default", "mode bypassPermissions"]
    context
  end

  step ~r/^Claude has bypass turned off and (?<auto>Auto turned on|Auto turned off too)$/,
       %{args: [auto]} = context do
    {context, _home} = skills_home(context)
    path = settings_file(context, "the project's Claude settings")
    File.mkdir_p!(Path.dirname(path))

    settings =
      if auto == "Auto turned off too",
        do: %{"disableAutoMode" => "disable"},
        else: %{}

    settings = Map.put(settings, "permissions", %{"disableBypassPermissionsMode" => "disable"})
    File.write!(path, Jason.encode!(settings))
    context
  end

  step "a Claude thread runs in Full access", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "which mode")

    World.await_runs(context, @thread, ["completed"])
    Map.put(context, :thread, @thread)
  end

  step ~r/^Claude runs in (?<mode>Auto|its default mode, with approvals)$/,
       %{args: [mode]} = context do
    expected = if mode == "Auto", do: "auto", else: "default"
    argv = last_argv(context)
    assert flag_value(argv, "--permission-mode") == expected
    refute Enum.any?(argv, &String.contains?(&1, "dangerously-skip-permissions"))
    assert World.replies(context, @thread) == ["mode #{expected}"]
    assert [notice] = bypass_notices(context)
    assert notice =~ "Claude's settings turn off bypassing permissions"
    assert notice =~ "Auto mode" == (mode == "Auto")
    context
  end

  defp bypass_notices(context) do
    title =
      if (context[:threads] || %{})[@thread],
        do: @thread,
        else: World.current_thread(context)

    for item <- StreamState.list(World.stream(context, title), "turn-item"),
        item["type"] == "system_notice",
        get_in(item, ["nativeItemRef", "nativeId"])
        |> to_string()
        |> String.starts_with?("bypass-"),
        do: item["message"]
  end

  # Why Claude asks in Full access, as its permission request says it.
  @full_access_causes %{
    "Claude's own safety check on a recursive delete" =>
      {"safetyCheck", "rm -rf on a path Claude could not verify always asks"},
    "an ask rule in the user's Claude permissions" =>
      {"rule", "Permission rule 'Bash(rm:*)' from user settings requires approval"},
    "a hook in the user's Claude settings" =>
      {"hook", "Hook PreToolUse:Bash asked for approval: deletes need a second look"}
  }

  step "a Claude thread in Full access", context do
    running_turn(context)
  end

  step ~r/^(?<cause>Claude's own safety check on a recursive delete|an ask rule in the user's Claude permissions|a hook in the user's Claude settings) makes Claude ask to run a command$/,
       %{args: [cause]} = context do
    {type, reason} = Map.fetch!(@full_access_causes, cause)
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))

    send(
      pid,
      {:claude, :sys.get_state(pid).session,
       {:permission, "perm-why", "Bash", %{"command" => "rm -rf build"},
        %{
          "title" => "Claude wants to run rm -rf build",
          "decision_reason" => "\e[1m#{reason}\e[0m",
          "decision_reason_type" => type
        }}}
    )

    World.await_value(context, @thread, fn state ->
      Enum.any?(StreamState.list(state, "turn-item"), &(&1["type"] == "approval_request"))
    end)

    Map.put(context, :ask_reason, reason)
  end

  defp safety_check_asks(context, request_context) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    {_type, reason} = @full_access_causes["Claude's own safety check on a recursive delete"]

    send(
      pid,
      {:claude, :sys.get_state(pid).session,
       {:permission, "perm-once", "Bash", %{"command" => "rm -rf build"},
        Map.merge(
          %{"decision_reason" => reason, "decision_reason_type" => "safetyCheck"},
          request_context
        )}}
    )

    item =
      World.await_value(context, @thread, fn state ->
        Enum.find(StreamState.list(state, "turn-item"), &(&1["type"] == "approval_request"))
      end)

    context |> Map.put(:ask_reason, reason) |> Map.put(:approval, item)
  end

  # The fake's safety check asks during the running turn, as the CLI does.
  step "Claude's safety check asks to run a command and forbids an always-allow rule", context do
    [%{"id" => run_id}] = World.runs(context, @thread)

    context =
      World.send_turn(context, @thread, "ask once", %{
        "dispatchMode" => %{"type" => "steer_active", "targetRunId" => run_id}
      })

    item =
      World.await_value(context, @thread, fn state ->
        Enum.find(StreamState.list(state, "turn-item"), &(&1["type"] == "approval_request"))
      end)

    Map.put(context, :approval, item)
  end

  step "Claude's safety check stops a delete and names a safer way to write it", context do
    steer_delete(context)

    entry =
      World.await_provider_log(
        context,
        "claude",
        &(get_in(&1, ["in", "type"]) == "control_response" and
            get_in(&1, ["in", "response", "request_id"]) == "perm-steered")
      )

    Map.put(context, :delete_answer, get_in(entry, ["in", "response", "response"]))
  end

  step "Claude sends the same delete again", context do
    steer_delete(context)
  end

  # Claude's next tool call in the running turn, as the fake's check stops it.
  defp steer_delete(context) do
    [%{"id" => run_id}] = World.runs(context, @thread)

    World.send_turn(context, @thread, "ask rewrite", %{
      "dispatchMode" => %{"type" => "steer_active", "targetRunId" => run_id}
    })
  end

  step "Claude is told how to write it, and that the user did not decline it", context do
    assert %{"behavior" => "deny", "message" => message} = context.delete_answer
    assert message =~ ~S|rewrite it as "${L:?}"/* or use a literal path|
    assert message =~ "The user was not asked and did not decline it"
    # Declining for the user would stop Claude's turn with it.
    refute context.delete_answer["interrupt"]
    context
  end

  step "the user is not asked to approve it", context do
    # The runtime answered Claude in the same step it would have asked in.
    :sys.get_state(runtime(context))
    stream = World.stream(context, @thread)
    refute Enum.any?(StreamState.list(stream, "turn-item"), &(&1["type"] == "approval_request"))
    assert [] = StreamState.list(stream, "runtime-request")
    assert [%{"status" => "running"}] = World.runs(context, @thread)
    context
  end

  step "the user is asked to approve it, with Claude's reason", context do
    request = World.await_request(context, @thread)
    assert request["status"] == "pending"
    assert approval_item(context)["reason"] =~ "possibly-empty variable path"
    context
  end

  step "the user can only decline or approve it", context do
    assert ["decline", "accept"] = Enum.map(context.approval["options"], & &1["decision"])
    context
  end

  # A client that still sends a session grant gets no rule written: the request is
  # declined.
  step "there is no way to always allow it for the session", context do
    request = World.await_request(context, @thread)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => request["id"],
        "decision" => "acceptForSession"
      })

    entry =
      World.await_provider_log(
        context,
        "claude",
        &(get_in(&1, ["in", "type"]) == "control_response" and
            get_in(&1, ["in", "response", "request_id"]) == "perm-once")
      )

    answer = get_in(entry, ["in", "response", "response"])
    assert answer["behavior"] == "deny"
    refute Map.has_key?(answer, "updatedPermissions")
    context
  end

  step "a Claude thread in Full access is waiting on an approval Claude's safety check raised",
       context do
    context |> running_turn() |> safety_check_asks(%{})
  end

  step "an agent reads the thread", context do
    context = World.create_thread(context, "Reader", "shop")

    {:ok, read} =
      World.mcp_tool(context, "Reader", "hal_c2_thread_read", %{
        "threadId" => World.thread_id(context, @thread),
        "view" => "activity"
      })

    Map.put(context, :mcp_read, read)
  end

  step "the pending approval includes Claude's reason", context do
    assert %{"status" => "waiting", "reason" => reason, "text" => text} =
             Enum.find(context.mcp_read["items"], &(&1["type"] == "approval_request"))

    assert reason == context.ask_reason
    assert text =~ "rm -rf build"
    context
  end

  # --- skill calls --------------------------------------------------------------------------------

  defp skill_items(context) do
    for item <- StreamState.list(World.stream(context, @thread), "turn-item"),
        item["toolName"] == "Skill",
        do: item
  end

  step "Claude calls a skill", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "call a skill")

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step ~S(the row reads "Skill: <name>"), context do
    assert [%{"title" => "Skill: demo"}, %{"title" => "Skill: demo"}] = skill_items(context)
    context
  end

  step "expanding it shows only the arguments as plain text", context do
    assert [%{"input" => "with care"} | _] = skill_items(context)
    context
  end

  step "a call with no arguments does not expand", context do
    assert [_with_args, %{"input" => input}] = skill_items(context)
    assert input in [nil, ""]
    context
  end

  # --- what an approval reads -------------------------------------------------------------------

  step "Claude asks to run {string} and describes it as {string}",
       %{args: [command, description]} = context do
    %{instance: instance, fields: fields} = context.pending_launch

    context =
      context
      |> Map.delete(:pending_launch)
      |> World.launch_on(@thread, instance, "wait for me", fields)

    World.await_running(context, @thread)
    World.await_provider_log(context, "claude", &(get_in(&1, ["in", "type"]) == "user"))

    context
    |> claude_asks("perm-descr-1", "Bash", %{"command" => command}, %{
      "description" => description
    })
    |> Map.put(:described_as, description)
  end

  step "the approval shows the command {string} in full", %{args: [command]} = context do
    World.await_value(context, @thread, fn state ->
      Enum.any?(StreamState.list(state, "turn-item"), &(&1["type"] == "approval_request"))
    end)

    assert approval_prompt(context, "perm-descr-1") =~ command
    context
  end

  step "Claude's description is shown only for a request that carries no command", context do
    refute approval_prompt(context, "perm-descr-1") =~ context.described_as

    # A request with nothing to run shows the description instead.
    context =
      claude_asks(context, "perm-descr-2", "NotebookEdit", %{"notebook_path" => "notes.ipynb"}, %{
        "description" => context.described_as
      })

    World.await_value(context, @thread, fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(&1["id"] == "turn-item:approval:perm-descr-2")
      )
    end)

    assert approval_prompt(context, "perm-descr-2") == context.described_as
    context
  end

  step "the approval shows Claude's reason", context do
    approval = approval_item(context)
    assert approval["prompt"] == "Claude wants to run rm -rf build"
    assert approval["reason"] == context.ask_reason

    # The session still holds the request, so the user's answer reaches Claude.
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))

    assert Enum.any?(
             Map.values(:sys.get_state(pid).requests),
             &match?({:permission, "perm-why", _, _}, &1)
           )

    context
  end

  step ~r/^the user can find out why Full access still asks, explained as (?<explanation>.+)$/,
       %{args: [explanation]} = context do
    expected =
      Map.fetch!(
        %{"Claude's own safety check" => "provider_check", "the user's ask rule" => "ask_rule"},
        explanation
      )

    assert approval_item(context)["fullAccessOverride"] == expected
    context
  end

  # Only an ask rule and Claude's own safety checks are named; a hook is neither.
  step "the approval does not say which Full access check asked", context do
    refute Map.has_key?(approval_item(context), "fullAccessOverride")
    context
  end

  step "a Claude thread in Supervised mode", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "wait for me", %{
        "runtimeMode" => "approval-required"
      })

    World.await_running(context, @thread)
    World.await_provider_log(context, "claude", &(get_in(&1, ["in", "type"]) == "user"))
    assert :sys.get_state(runtime(context)).permission_mode == "default"
    Map.put(context, :thread, @thread)
  end

  # Claude's ordinary ask outside Full access: a rule of its default mode.
  step ~r/^Claude asks to run "(?<command>[^"]+)"$/, %{args: [command]} = context do
    send(
      runtime(context),
      {:claude, :sys.get_state(runtime(context)).session,
       {:permission, "perm-plain", "Bash", %{"command" => command},
        %{
          "title" => "Claude wants to run #{command}",
          # An ask rule, which in Full access would explain why it still asked.
          "decision_reason" => "Bash(touch:*) is an ask rule",
          "decision_reason_type" => "rule"
        }}}
    )

    World.await_value(context, @thread, fn state ->
      Enum.any?(StreamState.list(state, "turn-item"), &(&1["type"] == "approval_request"))
    end)

    Map.put(context, :command, command)
  end

  step "the approval reads as an ordinary approval with no explanation of why Full access asked",
       context do
    approval = approval_item(context)
    assert approval["prompt"] == "Claude wants to run #{context.command}"
    refute Map.has_key?(approval, "fullAccessOverride")
    context
  end

  defp runtime(context) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    pid
  end

  defp approval_item(context) do
    [approval] =
      for item <- StreamState.list(World.stream(context, @thread), "turn-item"),
          item["type"] == "approval_request",
          do: item

    approval
  end

  # --- rolling back a fork's first turn ---------------------------------------------------

  @source "Claude source"

  step "a Claude thread forked from another thread's second turn", context do
    context = World.fake_providers(context)
    {context, _home} = skills_home(context)
    World.put_os_env("FAKE_SESSIONS", "1")
    context = World.launch_on(context, @source, "claudeAgent", "first question")
    World.await_runs(context, @source, ["completed"])
    context = World.post_message(context, @source, "second question")
    World.await_runs(context, @source, ["completed", "completed"])
    context = World.fork(context, @source, 2, @thread)
    assert {:ok, _} = context.reply
    World.await_row(World.thread_id(context, @thread), & &1)
    Map.put(context, :thread, @thread)
  end

  step "the fork has run one turn of its own", context do
    done = length(World.runs(context, @thread))
    context = World.post_message(context, @thread, "the fork's own question")
    World.await_latest_run(context, @thread, "completed")
    assert length(World.runs(context, @thread)) == done + 1
    Map.put(context, :own_run, World.latest_run(context, @thread))
  end

  step "the user rolls that turn back and sends another message", context do
    context =
      World.rollback(context, @thread, context.own_run["ordinal"] - 1, %{"restoreFiles" => false})

    assert {:ok, _} = context.reply
    context = World.post_message(context, @thread, "where are we")

    World.await_value(context, @thread, fn state ->
      Enum.any?(StreamState.list(state, "message"), &(&1["text"] =~ "resumed at"))
    end)

    context
  end

  step "Claude still has the conversation the fork inherited", context do
    answer = Enum.find(World.replies(context, @thread), &(&1 =~ "resumed at"))
    # The fake keeps a resumed transcript whole; `resumed at` is where Claude cuts it.
    assert answer =~ "earlier [first question | second question", answer
    refute answer =~ "resumed at None", answer
    context
  end

  # --- the goal (`/goal`, Upstream #15592, #16598, #25426) --------------------------------

  # The fake's "/goal OBJECTIVE" says "Goal set", works, gets one unmet check back as
  # Stop hook feedback ("the tests still fail") and stays open; an objective "in the
  # background" starts a background subagent (agent-1, task task-agent-1) and ends the turn.
  defp goal(context) do
    World.stream(context, @thread)
    |> StreamState.list("provider-thread")
    |> Enum.find_value(& &1["goal"])
  end

  defp await_goal(context, fun) do
    World.await_value(context, @thread, fn state ->
      state |> StreamState.list("provider-thread") |> Enum.find_value(& &1["goal"]) |> fun.()
    end)
  end

  step "the user sends {string} with an objective in a Claude thread",
       %{args: ["/goal"]} = context do
    context
    |> World.fake_providers()
    |> World.launch_on(@thread, "claudeAgent", "/goal make the tests pass")
  end

  step "the goal's state and the number of checks show in the thread", context do
    await_goal(
      context,
      &(&1 == %{
          "objective" => "make the tests pass",
          "status" => "active",
          "checks" => 1,
          "lastCheck" => "the tests still fail"
        })
    )

    context
  end

  # A Stop hook of the user's ends the turn first: Claude never ran the goal's check.
  step "the goal shows complete only when Claude ends the turn normally", context do
    claude_says(context, %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => false,
      "terminal_reason" => "stop_hook_prevented"
    })

    World.await_runs(context, @thread, ["completed"])
    assert %{"status" => "active", "checks" => 1} = goal(context)

    context = World.post_message(context, @thread, "keep going")
    World.await_runs(context, @thread, ["completed", "completed"])

    assert goal(context) == %{
             "objective" => "make the tests pass",
             "status" => "complete",
             "checks" => 1
           }

    context
  end

  step "a Claude thread is working on a {string} objective", %{args: ["/goal"]} = context do
    context
    |> World.fake_providers()
    |> World.launch_on(@thread, "claudeAgent", "/goal survey the repo in the background")
  end

  step "Claude has a subagent running in the background", context do
    World.await_value(context, @thread, fn state ->
      match?([%{"status" => "running"}], StreamState.list(state, "subagent"))
    end)

    context
  end

  step "the main turn ends normally", context do
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the goal is still shown as active", context do
    assert %{"objective" => "survey the repo in the background", "status" => "active"} =
             goal(context)

    context
  end

  # A turn of the user's ends while the subagent runs, then the subagent's end wakes Claude.
  step "it shows complete only after a later turn ends normally with no subagent running",
       context do
    context = World.post_message(context, @thread, "keep going")
    World.await_runs(context, @thread, ["completed", "completed"])
    assert %{"status" => "active"} = goal(context)

    subagent_notification(context, "completed", "lib has three modules")

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-goal-wake",
        "content" => [%{"type" => "text", "text" => "The survey is done"}]
      }
    })

    World.await_value(context, @thread, fn _state ->
      match?([_, _, %{"status" => "running"}], World.runs(context, @thread))
    end)

    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, @thread, ["completed", "completed", "completed"])
    await_goal(context, &match?(%{"status" => "complete"}, &1))
    context
  end

  step "the user sends {string} in a Claude thread", %{args: [command]} = context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "claudeAgent", "hello")

    World.await_runs(context, @thread, ["completed"])
    context = World.post_message(context, @thread, command)
    World.await_runs(context, @thread, ["completed", "failed"])
    Map.put(context, :goal_command, command)
  end

  step "the command is refused, saying Claude cannot pause or resume a goal", context do
    assert Enum.any?(
             StreamState.list(World.stream(context, @thread), "turn-item"),
             &(&1["type"] == "error" and &1["failure"]["code"] == "goal_unsupported" and
                 &1["failure"]["message"] ==
                   "Claude goals cannot be paused or resumed. Send /goal clear to remove the goal.")
           )

    # The command never reached Claude.
    refute Enum.any?(
             World.provider_log(context, "claude"),
             &(get_in(&1, ["in", "message", "content"]) == context.goal_command)
           )

    context
  end

  step "no goal named {string} is set", %{args: [_word]} = context do
    assert goal(context) == nil
    context
  end

  # --- how a Claude turn and its tools end (Upstream #33008, #26086, #34183, #29801) ----

  @unreadable "Invalid settings: ~/.claude/settings.json is not valid JSON"

  step "the user sent a message to a Claude thread", context do
    context |> World.fake_providers() |> Map.put(:claude_message, "hello")
  end

  # The CLI gives its reason on stderr and exits before it answers the MC at all.
  step "the Claude CLI exits before it sends anything", context do
    World.put_env("FAKE_CLAUDE_EXIT_AT_START", @unreadable)
    World.launch_on(context, @thread, "claudeAgent", context.claude_message)
  end

  step "the turn fails with the reason the CLI gave", context do
    World.await_runs(context, @thread, ["failed"])
    assert turn_failure(context) =~ @unreadable
    context
  end

  step "the thread is no longer shown as working", context do
    refute Enum.any?(
             World.runs(context, @thread),
             &(&1["status"] in ["preparing", "starting", "running", "waiting"])
           )

    World.await_row(World.thread_id(context, @thread), &(&1["activeRunId"] == nil))
    context
  end

  # The fake exits with the code written beside its trace on SIGUSR1; a signal is sent to
  # the pid its start traced.
  step ~r/^the Claude process (?<ends>is killed with SIGABRT|exits with code [03])$/,
       %{args: [ends]} = context do
    trace = context.fakes.logs["claude"]

    %{"pid" => pid} =
      context
      |> World.provider_log("claude")
      |> Enum.filter(&(is_map_key(&1, "pid") and "stream-json" in (&1["argv"] || [])))
      |> List.last()

    signal =
      case ends do
        "is killed with SIGABRT" ->
          "-ABRT"

        "exits with code " <> code ->
          File.write!(trace <> ".exit", code)
          "-USR1"
      end

    {_, 0} = System.cmd("kill", [signal, to_string(pid)])
    context
  end

  step ~r/^the turn fails saying (?<says>Claude (?:was terminated|exited) .+)$/,
       %{args: [says]} = context do
    World.await_runs(context, @thread, ["failed"])
    assert String.starts_with?(turn_failure(context), says), turn_failure(context)
    context
  end

  # The fake's turn calls Bash (tool-pending-1) and the call runs on until a steer, which
  # Claude marks as interrupting it.
  step "Claude is waiting in a long tool call", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "wait in a long tool call")

    World.await_state(context, @thread, fn state ->
      Enum.any?(
        StreamState.list(state, "turn-item"),
        &(&1["type"] == "command_execution" and &1["status"] == "running")
      )
    end)

    [run] = World.runs(context, @thread)
    Map.merge(context, %{thread: @thread, active_run: run["id"]})
  end

  step "the user sends a message that steers the turn and Claude cancels the call", context do
    World.send_turn(context, @thread, "Look at this instead", %{
      "dispatchMode" => %{"type" => "steer_active", "targetRunId" => context.active_run}
    })

    World.await_provider_log(context, "claude", &(get_in(&1, ["in", "priority"]) == "now"))
    context
  end

  step "the call shows as stopped, not failed", context do
    state =
      World.await_state(context, @thread, fn state ->
        Enum.any?(
          StreamState.list(state, "turn-item"),
          &(&1["type"] == "command_execution" and &1["status"] != "running")
        )
      end)

    items = StreamState.list(state, "turn-item")
    assert %{"status" => "interrupted"} = Enum.find(items, &(&1["type"] == "command_execution"))
    context
  end

  # Two calls run in the turn and three in its workflow member when the user stops:
  # Claude answers one of each as cut short by the Stop, one of each with an error of
  # its own, and leaves the member's third open until the member's own call ends.
  step "a Claude turn or workflow member is running a foreground tool", context do
    World.put_env("FAKE_CLAUDE_HOLD_INTERRUPT", "1")
    context = running_turn(context)

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-fg",
        "content" => [
          bash_use("fg-1", "sleep 60"),
          bash_use("fg-2", "npm run lint"),
          %{
            "type" => "tool_use",
            "id" => "agent-fg",
            "name" => "Agent",
            "input" => %{"description" => "Check the build", "prompt" => "Check the build"}
          }
        ]
      }
    })

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_started",
      "task_id" => "task-agent-fg",
      "tool_use_id" => "agent-fg",
      "description" => "Check the build",
      "task_type" => "local_agent",
      "is_backgrounded" => false
    })

    claude_says(context, %{
      "type" => "assistant",
      "parent_tool_use_id" => "agent-fg",
      "message" => %{
        "id" => "m-member",
        "content" => [
          bash_use("mb-1", "sleep 61"),
          bash_use("mb-2", "npm test"),
          bash_use("mb-3", "tail -f build.log")
        ]
      }
    })

    World.await_value(context, @thread, &(length(command_items_in(&1)) == 2))
    World.await_stream(member_thread(context), &(length(command_items_in(&1)) == 3))
    context
  end

  step "the user presses Stop and Claude returns an error tool result marked {string}",
       %{args: [kind]} = context do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, @thread)
      })

    World.await_provider_log(
      context,
      "claude",
      &(get_in(&1, ["in", "request", "subtype"]) == "interrupt")
    )

    for id <- ["fg-1", "mb-1"] do
      error = tool_error(id, [%{"id" => id, "non_execution_kind" => kind}])
      claude_says(context, member_says(error, id))
    end

    context
  end

  step "the work log records that tool as interrupted rather than failed", context do
    assert tool_status(context, "sleep 60") == "interrupted"
    assert member_tool_status(context, "sleep 61") == "interrupted"
    context
  end

  # The member's own call erring unmarked fails the member, but the call it still had
  # open was cut short by the Stop, not by that error.
  step "a genuine unmarked tool error arriving after Stop still records as failed", context do
    claude_says(context, tool_error("fg-2", nil))
    assert tool_status(context, "npm run lint") == "failed"
    claude_says(context, member_says(tool_error("mb-2", nil), "mb-2"))
    assert member_tool_status(context, "npm test") == "failed"

    claude_says(context, tool_error("agent-fg", nil))
    assert member_tool_status(context, "tail -f build.log") == "interrupted"

    assert %{"status" => "failed"} =
             World.await_value(context, @thread, fn state ->
               Enum.find(StreamState.list(state, "subagent"), &(&1["status"] != "running"))
             end)

    context
  end

  defp bash_use(id, command),
    do: %{"type" => "tool_use", "id" => id, "name" => "Bash", "input" => %{"command" => command}}

  # A result for one of the member's calls ("mb-") comes under the member's Agent call.
  defp member_says(message, "mb-" <> _), do: Map.put(message, "parent_tool_use_id", "agent-fg")
  defp member_says(message, _id), do: message

  defp member_thread(context) do
    [%{"childThreadId" => child}] =
      World.await_value(context, @thread, fn state ->
        match?([_], StreamState.list(state, "subagent")) && StreamState.list(state, "subagent")
      end)

    child
  end

  # The status the member's command running `command` settles on.
  defp member_tool_status(context, command) do
    item = &Enum.find(command_items_in(&1), fn item -> inspect(item) =~ command end)

    context
    |> member_thread()
    |> World.await_stream(&(item.(&1)["status"] not in [nil, "running"] && item.(&1)))
    |> Map.fetch!("status")
  end

  defp tool_error(id, meta) do
    content = [
      %{
        "type" => "tool_result",
        "tool_use_id" => id,
        "is_error" => true,
        "content" => "Interrupted"
      }
    ]

    message = %{"type" => "user", "message" => %{"role" => "user", "content" => content}}
    if meta, do: Map.put(message, "tool_result_meta", meta), else: message
  end

  # --- session fidelity (Upstream #35037, #35054, #33806, #35737, #36569, #34621) --------

  # The fake starts the turn and says nothing more ("wait"); the reply then comes here as
  # Claude streams it with partial messages: a message start, a text block, its deltas.
  step "Claude streams a root assistant reply as text deltas", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "wait for the stream")

    World.await_running(context, @thread)
    stream_event(context, %{"type" => "message_start", "message" => %{"id" => "m-stream"}})

    stream_event(context, %{
      "type" => "content_block_start",
      "index" => 0,
      "content_block" => %{"type" => "text", "text" => ""}
    })

    stream_event(context, text_delta("First paragraph.\n\nSec"))
    context
  end

  step "the running assistant message updates incrementally so paragraph streaming works",
       context do
    # The finished paragraph shows while the next one is still being written.
    first = await_streaming(context, &(&1 =~ "First paragraph." and not (&1 =~ "Sec")))
    stream_event(context, text_delta("ond paragraph.\n\nThi"))
    second = await_streaming(context, &(&1 =~ "Second paragraph."))
    assert first["id"] == second["id"]
    Map.put(context, :streamed_message, second["id"])
  end

  step "when the finished block snapshot arrives, it corrects the text only if it differs without duplicating the message",
       context do
    final = "First paragraph.\n\nSecond paragraph.\n\nThird, as Claude settled it."

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{"id" => "m-stream", "content" => [%{"type" => "text", "text" => final}]}
    })

    claude_says(context, %{"type" => "result", "subtype" => "success"})
    state = World.await_runs(context, @thread, ["completed"])

    assert [%{"id" => id, "text" => ^final, "streaming" => false}] = assistant_messages(state)
    assert id == context.streamed_message

    assert [%{"text" => ^final}] =
             state
             |> StreamState.list("turn-item")
             |> Enum.filter(&(&1["type"] == "assistant_message"))

    context
  end

  defp stream_event(context, event),
    do: claude_says(context, %{"type" => "stream_event", "event" => event})

  defp text_delta(text),
    do: %{
      "type" => "content_block_delta",
      "index" => 0,
      "delta" => %{"type" => "text_delta", "text" => text}
    }

  # The one assistant message of the turn once it is still streaming with text `fun` likes.
  defp await_streaming(context, fun) do
    World.await_value(context, @thread, fn state ->
      case assistant_messages(state) do
        [%{"streaming" => true, "text" => text} = message] -> fun.(text) && message
        _ -> nil
      end
    end)
  end

  defp assistant_messages(state),
    do: state |> StreamState.list("message") |> Enum.filter(&(&1["role"] == "assistant"))

  # Claude keeps transcripts (`FAKE_SESSIONS`) in a config directory of the test's own.
  step "a Claude thread is running on an existing Claude session", context do
    on_existing_session(context)
  end

  defp on_existing_session(context) do
    context = World.fake_providers(context)
    World.put_os_env("CLAUDE_CONFIG_DIR", Mc.tmp_dir(context.mc, "claude-clear"))
    World.put_os_env("FAKE_SESSIONS", "1")
    context = World.launch_on(context, @thread, "claudeAgent", "before the clear")
    World.await_runs(context, @thread, ["completed"])
    Map.put(context, :cleared_session, native_session(context))
  end

  step "its project's folder was changed since", context do
    Map.put(context, :moved_to, World.move_project(context))
  end

  step "the user sends the moved thread a message", context do
    World.post_message(context, @thread, "where are we")
    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  step "Claude continues the conversation in the project's current folder", context do
    said = List.last(World.replies(context, @thread))
    assert said =~ "history False earlier [before the clear"
    assert native_session(context) in sessions_in(context.moved_to)
    context
  end

  step "the messages after it continue there too", context do
    session = native_session(context)
    # A new process each time, as after a while without a message.
    let_go(context)
    World.post_message(context, @thread, "where are we")
    World.await_runs(context, @thread, ["completed", "completed", "completed"])

    assert List.last(World.replies(context, @thread)) =~
             "earlier [before the clear | where are we"

    assert native_session(context) == session
    assert sessions_in(context.moved_to) == [session]
    context
  end

  # The sessions Claude keeps for `folder`.
  defp sessions_in(folder) do
    [
      System.fetch_env!("CLAUDE_CONFIG_DIR"),
      "projects",
      HalC2.PortableSessions.claude_folder(folder)
    ]
    |> Path.join()
    |> File.ls!()
    |> Enum.map(&Path.rootname/1)
  end

  # The same, reverted to its first turn first: the /clear turn starts at that turn's message.
  step "a Claude thread was reverted to an earlier turn of its Claude session", context do
    context = on_existing_session(context)
    context = World.post_message(context, @thread, "second question")
    World.await_runs(context, @thread, ["completed", "completed"])
    context = World.rollback(context, @thread, 1, %{"restoreFiles" => false})
    assert {:ok, _} = context.reply
    context
  end

  step "the user runs native {string} and Claude initializes a new session id",
       %{args: [command]} = context do
    Map.put(context, :clear_run, completed_run(context, command))
  end

  step "the /clear turn records no message from the cleared session as where to resume",
       context do
    turn =
      World.stream(context, @thread)
      |> StreamState.list("provider-turn")
      |> Enum.find(&(&1["ordinal"] == context.clear_run["ordinal"]))

    assert get_in(turn, ["nativeTurnRef", "nativeId"]) == nil
    assert native_session(context) not in [nil, context.cleared_session]
    context
  end

  step "once Claude answered in the new session, reverting to the /clear turn is refused",
       context do
    completed_run(context, "after the clear")

    context =
      World.rollback(context, @thread, context.clear_run["ordinal"], %{"restoreFiles" => false})

    assert {:error, message} = context.reply
    assert message =~ "no message was recorded for that turn"
    context
  end

  # A new process resumes the new session, which Claude wrote in, at no message.
  step "a new Claude process resumes the post-clear session whole", context do
    session = native_session(context)
    :ok = HalC2.Orchestration.release_session(World.thread_id(context, @thread))
    completed_run(context, "where are we")

    argv = last_argv(context)
    assert flag_value(argv, "--resume") == session
    refute Enum.any?(argv, &String.starts_with?(&1, "--resume-session-at"))
    reply = List.last(World.replies(context, @thread))
    assert reply =~ "resumed at None" and reply =~ "after the clear"
    refute reply =~ "before the clear"
    context
  end

  step "Claude answers in the new session", context do
    completed_run(context, "after the clear")
    context
  end

  step "the user reverts to the turn before the /clear", context do
    target = context.clear_run["ordinal"] - 1
    context = World.rollback(context, @thread, target, %{"restoreFiles" => false})
    assert {:ok, _} = context.reply

    head =
      World.stream(context, @thread)
      |> StreamState.list("provider-turn")
      |> Enum.find_value(&(&1["ordinal"] == target && get_in(&1, ["nativeTurnRef", "nativeId"])))

    assert is_binary(head)
    Map.put(context, :reverted_head, head)
  end

  # Claude resumes the session the turn's message is in, at that message, not the
  # post-clear session (which holds no such message).
  step "the next Claude process resumes the cleared session at that turn's message", context do
    assert native_session(context) == context.cleared_session
    completed_run(context, "where are we")

    argv = last_argv(context)
    assert flag_value(argv, "--resume") == context.cleared_session
    assert "--resume-session-at=#{context.reverted_head}" in argv
    reply = List.last(World.replies(context, @thread))
    assert reply =~ "resumed at #{context.reverted_head}" and reply =~ "before the clear"
    refute reply =~ "after the clear"
    context
  end

  # Sends `text` and waits for its run to complete, which it gives.
  defp completed_run(context, text) do
    before = length(World.runs(context, @thread))
    World.post_message(context, @thread, text)

    World.await_value(context, @thread, fn state ->
      runs = StreamState.list(state, "run")
      latest = Enum.max_by(runs, & &1["ordinal"])
      length(runs) == before + 1 and latest["status"] == "completed" and latest
    end)
  end

  step "the thread records the new session id", context do
    session = native_session(context)
    assert is_binary(session) and session != context.cleared_session
    # It is the session Claude now writes its transcript under.
    assert [_] =
             Path.wildcard(
               Path.join([
                 System.get_env("CLAUDE_CONFIG_DIR"),
                 "projects",
                 "*",
                 session <> ".jsonl"
               ])
             )

    Map.put(context, :new_session, session)
  end

  # The process goes between the turns, so the next one starts Claude anew on the
  # session the thread recorded.
  step "reopening or continuing the thread later resumes the post-clear session instead of the cleared one",
       context do
    context = World.post_message(context, @thread, "after the clear")
    World.await_runs(context, @thread, ["completed", "completed", "completed"])
    :ok = HalC2.Orchestration.release_session(World.thread_id(context, @thread))
    context = World.post_message(context, @thread, "where are we")
    World.await_runs(context, @thread, ["completed", "completed", "completed", "completed"])

    assert flag_value(last_argv(context), "--resume") == context.new_session
    reply = List.last(World.replies(context, @thread))
    assert reply =~ "after the clear"
    refute reply =~ "before the clear"

    refute Enum.any?(
             StreamState.list(World.stream(context, @thread), "provider-session"),
             &(to_string(&1["lastError"]) =~ "No conversation found")
           )

    context
  end

  # On a model with a window larger than either size, so the marker is the size's.
  step "Auto-compact after is blank and CLAUDE_CODE_AUTO_COMPACT_WINDOW is {int}",
       %{args: [size]} = context do
    context
    |> World.fake_providers(claude_version: "999.0.0")
    |> instance_env(%{"CLAUDE_CODE_AUTO_COMPACT_WINDOW" => to_string(size)})
    |> Map.put(:model, "claude-opus-5-5")
  end

  step "the user checks Claude's context meter", context do
    context
    |> World.launch_on(@thread, "claudeAgent", "report your usage", %{
      "modelSelection" => %{"instanceId" => "claudeAgent", "model" => context.model}
    })
    |> tap(&World.await_runs(&1, @thread, ["completed"]))
  end

  step "the compaction marker uses the {int} token window", %{args: [size]} = context do
    assert %{"maxTokens" => 1_000_000, "autoCompactThreshold" => at} = context_usage(context)
    assert at == size - 33_000
    context
  end

  step "CLAUDE_CODE_AUTO_COMPACT_WINDOW is {int}", %{args: [size]} = context do
    context
    |> World.fake_providers(claude_version: "999.0.0")
    |> instance_env(%{"CLAUDE_CODE_AUTO_COMPACT_WINDOW" => to_string(size)})
    |> Map.put(:model, "claude-opus-5-5")
  end

  step "the user sets Auto-compact after to {int} and starts Claude", %{args: [size]} = context do
    context
    |> World.put_settings(%{
      "providers" => %{"claudeAgent" => %{"autoCompactWindow" => to_string(size)}}
    })
    |> World.launch_on(@thread, "claudeAgent", "report your usage", %{
      "modelSelection" => %{"instanceId" => "claudeAgent", "model" => context.model}
    })
    |> tap(&World.await_runs(&1, @thread, ["completed"]))
  end

  # Claude ranks the variable above its autoCompactWindow setting, so the size goes as
  # both, in the settings Claude starts with.
  step "Claude and the context meter both use {int} tokens", %{args: [size]} = context do
    assert [settings] =
             for(["--settings", json] <- pairs(last_argv(context)), do: JSON.decode!(json))

    assert settings["autoCompactWindow"] == size
    assert settings["env"]["CLAUDE_CODE_AUTO_COMPACT_WINDOW"] == to_string(size)
    assert %{"autoCompactThreshold" => at} = context_usage(context)
    assert at == size - 33_000
    context
  end

  # The fake's "in the background" turn ends with its subagent (task task-agent-1) and a
  # command still running; the MC then lets the session go.
  step "the MC releases a Claude session with background subagents still running", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "survey in the background")

    World.await_runs(context, @thread, ["completed"])

    World.await_value(context, @thread, fn state ->
      match?([%{"status" => "running"}], StreamState.list(state, "subagent"))
    end)

    :ok = HalC2.Orchestration.release_session(World.thread_id(context, @thread))
    context
  end

  step "the thread shows those subagents as interrupted", context do
    state =
      World.await_state(context, @thread, fn state ->
        match?([%{"status" => "interrupted"}], StreamState.list(state, "subagent"))
      end)

    [subagent] = StreamState.list(state, "subagent")
    assert %{"status" => "interrupted"} = subagent_item(state, subagent)
    assert World.row(context, @thread)["pendingBackgroundTasks"] == []
    context
  end

  # The background subagent of a finished turn still runs while the next turn ("wait",
  # held open by the fake) runs on the same process; Force stop kills its runtime.
  step "the user force stops a Claude turn while an earlier turn's background subagents still run",
       context do
    context = background_subagent(context)
    context = World.post_message(context, @thread, "wait for me")
    %{"id" => run_id} = World.await_running(context, @thread)

    World.await_provider_log(
      context,
      "claude",
      &(get_in(&1, ["in", "message", "content"]) == "wait for me")
    )

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.force-stop",
        "threadId" => World.thread_id(context, @thread),
        "runId" => run_id
      })

    World.await_runs(context, @thread, ["completed", "interrupted"])
    context
  end

  # A Claude run as root refuses Full access before it says anything (`FAKE_CLAUDE_AS_ROOT`).
  @root_refusal "--dangerously-skip-permissions cannot be used with root/sudo privileges for security reasons"

  step "Claude exits before starting a turn because it refuses to bypass permissions as root",
       context do
    context = World.fake_providers(context)
    World.put_env("FAKE_CLAUDE_AS_ROOT", "1")

    World.launch_on(context, @thread, "claudeAgent", "hello", %{
      "runtimeMode" => "full-access"
    })
  end

  step "the user sees Claude's explanation of the refusal", context do
    World.await_runs(context, @thread, ["failed"])
    assert turn_failure(context) =~ @root_refusal
    context
  end

  # The status the command running `command` settles on.
  defp tool_status(context, command) do
    item = &Enum.find(command_items_in(&1), fn item -> inspect(item) =~ command end)

    context
    |> World.await_state(@thread, &(item.(&1)["status"] not in [nil, "running"]))
    |> item.()
    |> Map.fetch!("status")
  end

  defp command_items_in(state),
    do:
      state |> StreamState.list("turn-item") |> Enum.filter(&(&1["type"] == "command_execution"))

  # The failure the thread's failed run shows.
  defp turn_failure(context) do
    [%{"failure" => failure}] =
      Enum.filter(World.runs(context, @thread), &(&1["status"] == "failed"))

    failure
  end

  # --- resuming a stopped turn ----------------------------------------------------

  # The user stops a turn Claude had taken up, then resumes the thread with nothing new
  # to say. Claude keeps its transcript (FAKE_SESSIONS) and traces what it reads.
  step "the user resumes an interrupted Claude turn whose input was accepted", context do
    World.put_os_env("FAKE_SESSIONS", "1")
    World.put_os_env("CLAUDE_CONFIG_DIR", Mc.tmp_dir(context.mc, "claude-resume"))
    trace = Path.join(context.mc.home, "claude-resume-trace.jsonl")
    World.put_os_env("FAKE_CLAUDE_TRACE", trace)

    context =
      context
      |> World.agents()
      |> World.launch_on("Resumed", "claudeAgent", "start and wait for it")

    World.await_thread(context, "Resumed", fn state ->
      Enum.any?(StreamState.list(state, "run"), &(&1["startedAt"] != nil))
    end)

    [running] = World.runs(context, "Resumed")

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, "Resumed"),
        "runId" => running["id"]
      })

    World.await_runs(context, "Resumed", ["interrupted"])

    context =
      World.dispatch_message(context, "Resumed", "", %{
        "manualContinuationOfRunId" => running["id"]
      })

    assert {:ok, _} = context.reply
    Map.merge(context, %{stopped_run: running["id"], claude_trace: trace})
  end

  # A fresh process resumes the session at the stopped prompt, behind the interruption
  # marker the stop left, and is sent an empty message that tells it to go on.
  step "Claude continues from the last valid history entry without interruption markers or another user message",
       context do
    World.await_runs(context, "Resumed", ["interrupted", "completed"])
    [_, resumed] = World.runs(context, "Resumed")
    assert resumed["id"] != context.stopped_run

    trace =
      context.claude_trace
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)

    [again] = for %{"argv" => argv} = start <- trace, "--resume" in argv, do: start
    sent = for %{"in" => %{"type" => "user"} = message} <- trace, do: message

    {before, [%{"message" => %{"content" => []}}]} =
      Enum.split_while(sent, &(&1["message"]["content"] != []))

    %{"uuid" => prompt} = List.last(before)
    assert "--resume-session-at=#{prompt}" in again["argv"]
    assert again["env"]["CLAUDE_CODE_RESUME_INTERRUPTED_TURN"] == "1"
    assert again["env"]["CLAUDE_CODE_RESUME_REASON"] == "user_resume"

    messages = context |> World.stream("Resumed") |> StreamState.list("message")
    shown = for m <- messages, m["role"] == "user", m["text"] != "", do: m["text"]
    assert shown == ["start and wait for it"]
    # Claude went on from the prompt with no interruption marker left in its history.
    assert Enum.any?(
             messages,
             &(&1["role"] == "assistant" and &1["text"] =~ "markers 0 resume 1")
           )

    assert Enum.any?(
             context |> World.stream("Resumed") |> StreamState.list("turn-item"),
             &(&1["type"] == "notification" and &1["summary"] == "Resumed thread")
           )

    context
  end

  # A turn sent after the one that left background work running (`left_running/1`),
  # on the same selection, taken up and then stopped.
  step "the user stops the Claude turn that came after it", context do
    stop_waiting_turn(context, %{
      "modelSelection" => %{
        "instanceId" => "claudeAgent",
        "model" => "claude-opus-4-6",
        "options" => []
      }
    })
  end

  # A subagent Claude still runs after the stop launches a command in the background
  # (`sidechain/3`): this thread's Claude process runs it, between the MC's turns.
  step "a background subagent then starts a command of its own", context do
    claude_says(context, %{
      "type" => "assistant",
      "parent_tool_use_id" => "agent-1",
      "message" => %{
        "id" => "m-sub-late",
        "role" => "assistant",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "bash-late",
            "name" => "Bash",
            "input" => %{"command" => "npm run watch", "run_in_background" => true}
          }
        ]
      }
    })

    World.await_thread(context, @thread, fn _state -> late_command_running?(context) end)
    context
  end

  step "the subagent's command and the Claude process running it are untouched", context do
    assert late_command_running?(context)
    assert :sys.get_state(context.runtime).session == context.first_session
    assert Process.alive?(context.first_session)
    context
  end

  defp late_command_running?(context),
    do:
      Enum.any?(
        command_items(context),
        &(&1["nativeItemRef"]["nativeId"] == "bash-late" and &1["status"] == "running")
      )

  # Claude stopped before the MC kept its session: the provider thread names none.
  step "a stopped Claude thread whose Claude session was never saved", context do
    context = context |> World.fake_providers() |> World.launch_on(@thread, "claudeAgent", "hi")
    World.await_runs(context, @thread, ["completed"])
    context = stop_waiting_turn(context, %{})

    for %{"id" => id} <- StreamState.list(World.stream(context, @thread), "provider-thread") do
      World.put_entity(context, @thread, "provider-thread", id, %{
        "s" => %{"nativeThreadRef" => nil, "nativeConversationHeadRef" => nil}
      })
    end

    context
  end

  step "the user resumes the stopped Claude thread", context do
    runs = World.runs(context, @thread)
    stopped = last_run(World.stream(context, @thread))

    context
    |> Map.put(:runs_before_resume, runs)
    |> World.dispatch_message(@thread, "", %{"manualContinuationOfRunId" => stopped["id"]})
  end

  # Only the runtime knows Claude's background work, so the resume's run starts and fails.
  step "the resume fails, saying resuming would end the background work", context do
    assert {:ok, _} = context.reply
    World.await_runs(context, @thread, ["completed", "interrupted", "failed"])
    assert_nothing_resumed(context)
    [session] = StreamState.list(World.stream(context, @thread), "provider-session")

    assert session["lastError"] ==
             "Claude is still running background work, which resuming would end. Send a message to continue."

    context
  end

  # The thread itself names no saved session, so the resume is refused with nothing added.
  step "the resume fails, asking for a message to continue", context do
    assert {:error, "Claude has no saved session to resume. Send a message to continue.", _} =
             context.reply

    assert World.runs(context, @thread) == context.runs_before_resume
    assert_nothing_resumed(context)
    context
  end

  defp stop_waiting_turn(context, extra) do
    statuses = Enum.map(World.runs(context, @thread), & &1["status"])
    context = World.post_message(context, @thread, "start and wait for it", extra)

    World.await_thread(context, @thread, fn state ->
      match?(%{"status" => "running", "startedAt" => s} when s != nil, last_run(state))
    end)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, @thread),
        "runId" => last_run(World.stream(context, @thread))["id"]
      })

    World.await_runs(context, @thread, statuses ++ ["interrupted"])
    context
  end

  defp last_run(state),
    do: state |> StreamState.list("run") |> Enum.max_by(& &1["ordinal"], fn -> nil end)

  # Nothing reached Claude: no empty message, as a resume sends, and no new process
  # resuming the session.
  defp assert_nothing_resumed(context) do
    log = World.provider_log(context, "claude")
    refute Enum.any?(log, &(get_in(&1, ["in", "message", "content"]) == []))

    refute Enum.any?(
             log,
             &Enum.any?(&1["argv"] || [], fn arg -> arg =~ "--resume-session-at" end)
           )
  end

  defp prompt_uuid(context) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    :sys.get_state(pid).turn.prompt.uuid
  end

  defp claude_says(context, message, title \\ @thread) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, title))
    send(pid, {:claude, :sys.get_state(pid, :infinity).session, {:message, message}})
  end

  # --- what a closed session leaves (upstream #34505, #25159, #22834) ----------------

  # Without a user manager there is no scope to hold what the session starts, so only
  # the program's mark reaches a job that left its group.
  defp without_user_manager(context) do
    FakeSystemd.install!(probe: {:error, "Failed to connect to bus: No such file or directory"})
    ExUnit.Callbacks.on_exit(&FakeSystemd.uninstall!/0)
    context
  end

  step "a Claude turn spawned a background job that moved into its own process group", context do
    context =
      context
      |> World.fake_providers()
      |> without_user_manager()
      |> World.launch_on(@thread, "claudeAgent", "leave a job in its own group")

    World.await_runs(context, @thread, ["completed"])
    [%{"text" => "job " <> job}] = assistant_messages(World.stream(context, @thread))
    job = String.to_integer(job)

    # The job goes with the scenario, by its pid and only while it is still this job.
    started = Orphans.started(job)

    ExUnit.Callbacks.on_exit(fn ->
      if Orphans.started(job) == started, do: Exile.Process.Nif.nif_kill(job, :sigkill)
    end)

    [%{"pid" => claude}] = claude_processes(context)
    {:ok, stat} = File.read("/proc/#{job}/stat")
    # After the command's name: state, parent, group.
    [_state, _parent, group | _] =
      stat |> String.split(") ") |> List.last() |> String.split(" ")

    assert group == "#{job}"
    Map.merge(context, %{job: job, claude: claude})
  end

  step "the Claude session closes", context do
    refute Orphans.gone?(context.job)
    release_claude(context)
    assert Orphans.gone?(context.claude)
    context
  end

  step "the MC also terminates that descendant background job", context do
    assert Orphans.gone?(context.job), "the job outlived the session"
    context
  end

  # The interrupt is the runtime's next message when its session goes, as when a handoff
  # closes it: the runtime learns of the exit only after it has tried to interrupt.
  step "a Claude session is torn down while a turn is still streaming", context do
    context = running_turn(context)
    runtime = runtime(context)
    session = :sys.get_state(runtime).session
    :ok = :sys.suspend(runtime)
    Map.merge(context, %{claude_runtime: runtime, closing: session})
  end

  step "cleanup attempts to interrupt that turn", context do
    %{claude_runtime: runtime, closing: session} = context
    [%{"id" => run}] = World.runs(context, @thread)
    id = World.thread_id(context, @thread)
    :erlang.trace(runtime, true, [:receive])

    interrupt =
      Task.async(fn -> HalC2.Claude.ThreadRuntime.interrupt(id, run) end)

    assert_receive {:trace, ^runtime, :receive, {:"$gen_call", _, {:interrupt, ^run}}}, 5_000
    :erlang.trace(runtime, false, [:receive])
    :ok = GenServer.stop(session)
    ref = Process.monitor(runtime)
    :ok = :sys.resume(runtime)
    Map.merge(context, %{interrupt: Task.await(interrupt), runtime_ref: ref})
  end

  step "it skips writing to the closed transport without raising an error", context do
    assert context.interrupt == :ok
    World.await_runs(context, @thread, ["interrupted"])
    %{runtime_ref: ref, claude_runtime: runtime} = context
    assert %{session: nil, turn: nil} = :sys.get_state(runtime)
    refute_received {:DOWN, ^ref, :process, _, _}

    refute Enum.any?(
             World.provider_log(context, "claude"),
             &match?(%{"in" => %{"request" => %{"subtype" => "interrupt"}}}, &1)
           )

    context
  end

  # The workers are the CLI the MC runs, started as it starts them and holding the test's
  # pipes, so they outlive "the MC": their records name one that is gone. A turn was
  # running too, for recovery to settle.
  step "the MC runs on Linux without a systemd user manager and recorded active Claude worker processes",
       context do
    context = context |> World.fake_providers() |> without_user_manager()
    argv = Application.get_env(:hal_c2, :claude_command) ++ ["--output-format", "stream-json"]

    workers =
      for _ <- 1..2 do
        {:ok, sub} = HalC2.Subprocess.start(argv)
        assert sub.scope == nil
        recorded_by_a_gone_mc(sub)
        sub
      end

    context
    |> World.launch_on(@thread, "claudeAgent", "wait for me")
    |> tap(&World.await_running(&1, @thread))
    |> Map.put(:workers, workers)
  end

  defp recorded_by_a_gone_mc(sub) do
    pid = HalC2.Subprocess.os_pid(sub)
    [path] = Path.wildcard(Path.join(Orphans.dir(), "#{pid}-*.json"))
    record = path |> File.read!() |> JSON.decode!()
    gone = Map.put(record["mc"], "started", "an earlier boot")
    File.write!(path, JSON.encode!(%{record | "mc" => gone}))
  end

  # `Mc.restart/1` taken apart, to look between the services' start and the recovery.
  step "the MC restarts after an abrupt exit", context do
    pids = Enum.map(context.workers, &HalC2.Subprocess.os_pid/1)
    refute Enum.any?(pids, &Orphans.gone?/1)
    %{home: home, port: port} = Mc.stop(context.mc)
    refute Enum.any?(pids, &Orphans.gone?/1), "the stop ended the workers"
    mc = Mc.start(home, port)
    # What recovery finds as it starts: the thread's run, still as the MC left it.
    before = %{gone: Enum.map(pids, &Orphans.gone?/1), run: hd(World.runs(context, @thread))}
    HalC2.Orchestration.Recovery.run()
    Map.merge(context, %{mc: mc, clients: %{}, before_recovery: before})
  end

  step "it reaps any surviving recorded Claude processes before running turn recovery",
       context do
    assert context.before_recovery.gone == [true, true]
    assert context.before_recovery.run["status"] == "running"
    assert [%{"status" => "interrupted"}] = World.runs(context, @thread)

    # The application starts them in that order.
    ids = Enum.map(HalC2.Application.children(), &Supervisor.child_spec(&1, []).id)
    assert Enum.find_index(ids, &(&1 == Orphans)) < Enum.find_index(ids, &(&1 == :recovery))
    context
  end

  # --- a finished delegate's process (upstream #34934) ---------------------------------

  # A delegated Claude child of the thread "caller", its task over; its process is the
  # newest Claude's.
  defp finished_delegate(context, name, task, caller \\ "codex") do
    input = %{"task" => task, "target" => %{"providerInstanceId" => "claudeAgent"}}

    assert {:ok, %{"taskId" => id, "childThreadId" => child}} =
             World.mcp_tool(context, "caller", "delegate_task", input, caller)

    context = put_in(context, [:threads, name], child)
    task = &StreamState.get(&1, "subagent")[id]
    ended = World.await_state(context, "caller", &(task.(&1)["completedAt"] != nil)) |> task.()
    assert ended["status"] == "completed"
    assert %{"state" => "delivered"} = ended["completionDelivery"]
    World.await_runs(context, name, ["completed"])

    # What the end of its run started is done once these are.
    for task <- Task.Supervisor.children(HalC2.Streams.Tasks) do
      ref = Process.monitor(task)
      assert_receive {:DOWN, ^ref, _, _, _}, 10_000
    end

    {context, List.last(claude_processes(context))["pid"]}
  end

  step "a delegated Claude child task has finished and delivered its result", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on("caller", "codex", "wait for it")

    World.await_runs(context, "caller", ["running"])
    World.await_row(World.thread_id(context, "caller"), & &1)
    {context, pid} = finished_delegate(context, "child", "say Done")
    Map.put(context, :child_pid, pid)
  end

  step "it has no pending background commands or monitors", context do
    state = World.state(context, "child")
    refute Enum.any?(StreamState.list(state, "turn-item"), &(&1["status"] == "running"))
    context
  end

  # The idle timer, half an hour, has not even been looked at.
  step "its Claude CLI process is released without waiting for the idle timer", context do
    assert Orphans.gone?(context.child_pid)
    sessions = StreamState.list(World.state(context, "child"), "provider-session")
    assert [%{"status" => "stopped"}] = sessions
    refute HalC2.Orchestration.IdleSessions.live?(World.thread_id(context, "child"))

    # A follow-up resumes the conversation in a process of its own.
    World.send_turn(context, "child", "say More")
    World.await_runs(context, "child", ["completed", "completed"])
    assert [_, %{"argv" => again}] = claude_processes(context)
    assert flag_value(again, "--resume") == "fake-session-1"
    context
  end

  step "if a background command or monitor is still running, the process stays pinned until it finishes",
       context do
    {context, pid} = finished_delegate(context, "watcher", "start a monitor")
    id = World.thread_id(context, "watcher")
    refute Orphans.gone?(pid)
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, id)

    # The idle timer passes over it too while the monitor runs, and has it after.
    World.put_app_env(:session_idle_ms, 0)
    World.await_row(id, &match?([_], &1["runningBackgroundTasks"]))
    Mc.ensure(HalC2.Orchestration.IdleSessions)
    HalC2.Orchestration.IdleSessions.check()
    refute Orphans.gone?(pid)

    send(
      runtime,
      {:claude, :sys.get_state(runtime).session,
       {:message,
        %{
          "type" => "system",
          "subtype" => "task_notification",
          "task_id" => "task-mon-1",
          "tool_use_id" => "mon-1",
          "status" => "completed",
          "summary" => "Monitor ended"
        }}}
    )

    World.await_row(id, &(&1["runningBackgroundTasks"] == []))
    assert id in HalC2.Orchestration.IdleSessions.check()
    assert Orphans.gone?(pid)
    context
  end

  # --- skills named in a handoff's history (upstream #34497) ---------------------------------

  step "a thread is handed off to Claude with inline history containing {string}",
       %{args: ["$" <> name = mention]} = context do
    context = context |> project_skill(name) |> World.fake_providers()
    context = World.launch_on(context, @thread, "codex", "Please run #{mention} once it is green")
    World.await_runs(context, @thread, ["completed"])

    # The skill is one the user may run in this folder.
    skills =
      HalC2.Claude.Skills.user_invocable(
        "claudeAgent",
        context[:workspace] || World.project(context).root
      )

    assert {nil, "/" <> ^name} = HalC2.Claude.Skills.dispatch(mention, skills)
    switch_provider(context, "claudeAgent", "claude-opus-4-6")
  end

  step "the user sends a new message that does not invoke {string}",
       %{args: [mention]} = context do
    text = "where are we"
    refute text =~ mention
    context = World.post_message(context, @thread, text)
    World.await_runs(context, @thread, ["completed", "completed"])
    context
  end

  step "Claude does not dispatch the {string} skill from the handoff history",
       %{args: ["$" <> name = mention]} = context do
    [content] =
      for %{"in" => %{"type" => "user", "message" => %{"content" => content}}} <-
            World.provider_log(context, "claude"),
          do: content

    # Claude Code expands a command only at the start of a message's last block.
    prompt = if is_binary(content), do: content, else: List.last(content)["text"]
    refute String.trim_leading(prompt) =~ ~r{^/}
    refute inspect(content) =~ "/#{name}"

    # The mention is still there to read, and the user's message is last.
    assert last_prompt(context) =~ "Please run #{mention} once it is green"
    assert String.ends_with?(prompt, "where are we")
    context
  end

  # --- the name a model goes to Claude Code by (upstream #34938, #24695) ----------------------

  step "a custom Claude model is named {string}", %{args: [name]} = context do
    context =
      context
      |> World.fake_providers()
      |> write_settings(fn settings ->
        put_in(
          settings,
          [Access.key("providerInstances", %{}), "claudeAgent"],
          %{"driver" => "claudeAgent", "config" => %{"customModels" => [name]}}
        )
      end)

    {providers, context} = World.provider_list(context)
    assert %{"isCustom" => true} = Enum.find(claude(providers)["models"], &(&1["slug"] == name))
    Map.put(context, :custom_model, name)
  end

  step "a Claude turn runs on that custom model", context do
    context =
      World.launch_on(context, @thread, "claudeAgent", "hello", %{
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => context.custom_model}
      })

    World.await_runs(context, @thread, ["completed"])
    context
  end

  # `ANTHROPIC_DEFAULT_<ALIAS>_MODEL` says what the alias runs.
  step "Claude Code is configured so the {string} alias resolves to {string} instead of a built-in model",
       %{args: [alias_name, model]} = context do
    argv = last_argv(context)
    assert flag_value(argv, "--model") == model
    assert alias_env(argv) == %{alias_variable(alias_name) => model}
    context
  end

  # `--settings` comes ahead of the user's, project's and local settings files, so only the
  # user's own `--settings` could get in its way.
  step "a user's settings environment cannot override that mapping", context do
    name = context.custom_model
    release_claude(context)

    context =
      write_settings(context, fn settings ->
        put_in(
          settings,
          ["providerInstances", "claudeAgent", "config", "launchArgs"],
          "--settings '" <>
            JSON.encode!(%{
              "env" => %{alias_variable(name) => "claude-opus-4-6", "MINE" => "kept"}
            }) <> "'"
        )
      end)

    context = World.post_message(context, @thread, "again")
    World.await_runs(context, @thread, ["completed", "completed"])

    assert alias_env(last_argv(context)) == %{alias_variable(name) => name, "MINE" => "kept"}
    context
  end

  defp alias_variable(name), do: "ANTHROPIC_DEFAULT_#{String.upcase(name)}_MODEL"
  defp alias_env(argv), do: JSON.decode!(flag_value(argv, "--settings"))["env"]

  # The rows Claude Code reports there: upstream #24695's, for `ANTHROPIC_DEFAULT_*_MODEL` and
  # an `availableModels` list of the same ids.
  step "Claude Code is configured against Bedrock or Vertex with a reported model allowlist",
       context do
    World.put_os_env("CLAUDE_CODE_USE_BEDROCK", "1")

    World.put_os_env(
      "FAKE_CLAUDE_MODELS",
      JSON.encode!([
        %{"value" => "default", "resolvedModel" => "global.anthropic.claude-opus-4-6-v1"},
        %{"value" => "opus", "resolvedModel" => "global.anthropic.claude-opus-4-6-v1"},
        %{"value" => "haiku", "resolvedModel" => "global.anthropic.claude-haiku-4-5"}
      ])
    )

    context = World.fake_providers(context)
    :ok = HalC2.Claude.Provider.load()
    context
  end

  step "the user selects a catalog model in the composer and sends a prompt", context do
    context =
      World.launch_on(context, @thread, "claudeAgent", "hello", %{
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "claude-haiku-4-5"}
      })

    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the MC maps the selection to the allowlist row's reported model alias so Claude runs that chosen model",
       context do
    assert flag_value(last_argv(context), "--model") == "haiku"
    # The thread keeps the model that was picked.
    assert [%{"modelSelection" => %{"model" => "claude-haiku-4-5"}}] =
             World.runs(context, @thread)

    context
  end

  # --- a HAL-C2 tool called in plan mode (upstream #34343) --------------------------------------

  step "a Claude thread is running in Plan mode", context do
    Mc.ensure(HalC2.Mcp)

    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "wait for me", %{"interactionMode" => "plan"})

    World.await_running(context, @thread)
    World.await_provider_log(context, "claude", &(get_in(&1, ["in", "type"]) == "user"))
    assert flag_value(last_argv(context), "--permission-mode") == "plan"
    context
  end

  # Claude waits on a command it left running in the background.
  step ~r/^Claude calls "(?<tool>hal_c2_background_wait)"$/, %{args: [tool]} = context do
    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-plan-build",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "plan-build",
            "name" => "Bash",
            "input" => %{"command" => "make check", "run_in_background" => true}
          }
        ]
      }
    })

    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_started",
      "task_id" => "task-plan-build",
      "tool_use_id" => "plan-build",
      "description" => "make check",
      "task_type" => "local_bash"
    })

    called =
      call_in_plan_mode(context, "perm-plan-wait", tool, %{"taskIds" => ["task-plan-build"]})

    Map.put(context, :called, called)
  end

  step "the call runs without showing an approval prompt", context do
    assert {:ran, %{"matched" => ["task-plan-build"], "unmatched" => []}} = context.called

    # The thread waits on the command from here on.
    assert [%{"awaited" => true}] = command_items(World.stream(context, @thread))
    assert StreamState.list(World.stream(context, @thread), "runtime-request") == []

    # A HAL-C2 tool that writes still asks the user, and has not run.
    assert :asked =
             call_in_plan_mode(context, "perm-plan-send", "hal_c2_thread_send", %{
               "threadId" => World.thread_id(context, @thread),
               "message" => "carry on"
             })

    assert %{"status" => "pending"} = World.await_request(context, @thread)
    assert [%{"status" => "running"}] = World.runs(context, @thread)
    context
  end

  # A HAL-C2 tool called as Claude Code in plan mode calls one: at once when the server it
  # was handed lists the tool as `readOnlyHint`, else only once the user allows it.
  defp call_in_plan_mode(context, id, name, arguments) do
    %{"result" => %{"tools" => tools}} = hal_c2_request(context, "tools/list", %{})
    tool = Enum.find(tools, &(&1["name"] == name)) || flunk("#{name} is not listed")

    if get_in(tool, ["annotations", "readOnlyHint"]) == true do
      call = %{"name" => name, "arguments" => arguments}
      {:ran, hal_c2_request(context, "tools/call", call)["result"]["structuredContent"]}
    else
      claude_asks(context, id, "mcp__hal-c2__" <> name, arguments)
      :asked
    end
  end

  defp hal_c2_request(context, method, params) do
    auth = hal_c2_server(context)["headers"]["Authorization"]
    body = %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}
    assert {200, reply} = HalC2.Mcp.handle(auth, JSON.encode!(body))
    reply
  end

  # --- a CLI slow to boot (upstream #30166) ------------------------------------------------------

  # Claude has no time at all to answer about its servers, so any of its boot that counted
  # against that would end the turn.
  step "the host is heavily loaded so the Claude CLI takes tens of seconds to boot", context do
    Mc.ensure(HalC2.Mcp)
    context = World.fake_providers(context)
    booted = Path.join(Mc.tmp_dir(context.mc, "claude-boot"), "booted")
    World.put_os_env("FAKE_CLAUDE_BOOT_HOLD", booted)
    World.put_os_env("FAKE_CLAUDE_MCP_HOLD", "1")
    World.put_app_env(:claude_mcp_deadline_ms, 0)
    Map.put(context, :booted, booted)
  end

  step "a Claude turn starts and registers its MCP tools", context do
    context = World.launch_on(context, @thread, "claudeAgent", "hello")
    World.await_running(context, @thread)
    World.await_provider_log(context, "claude", &Map.has_key?(&1, "argv"))
    context
  end

  step "MCP tool registration gets its own deadline after CLI initialization rather than timing out during boot",
       context do
    # Still booting, and the turn waits on it.
    assert %{booting: true, mcp_wait: true, held: [_]} = claude_channel(context)
    assert [%{"status" => "running"}] = World.runs(context, @thread)

    # Booted, Claude owes an answer about its servers: none in its time ends the turn.
    File.write!(context.booted, "")
    World.await_runs(context, @thread, ["failed"])
    assert last_error(context) =~ "never confirmed the MCP servers"

    # A turn whose Claude answers in time runs, however long it took to boot.
    File.rm!(context.booted)
    System.delete_env("FAKE_CLAUDE_MCP_HOLD")
    World.put_app_env(:claude_mcp_deadline_ms, 90_000)
    context = World.post_message(context, @thread, "which tools")
    World.await_running(context, @thread)
    assert %{booting: true} = claude_channel(context)

    File.write!(context.booted, "")
    World.await_runs(context, @thread, ["failed", "completed"])
    said = List.last(assistant_messages(World.stream(context, @thread)))
    assert said["text"] == "tools: hal-c2"
    context
  end

  # What the MC holds about the Claude process it is talking to.
  defp claude_channel(context), do: :sys.get_state(:sys.get_state(runtime(context)).session)

  # --- what a Stop hook says (upstream #22964) ---------------------------------------------------

  # As Claude Code 2.1.303 sends a plugin's `systemMessage`.
  step "a Claude plugin's Stop hook reports {string} as a notice", %{args: [summary]} = context do
    context = running_turn(context)
    claude_informs(context, "notice", summary)
    Map.put(context, :summary, summary)
  end

  step "a Claude turn ends", context do
    context = claude_ends_turn(context)
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the thread shows no warning for that summary", context do
    assert claude_notices(context) == []
    refute inspect(World.stream(context, @thread).entities, limit: :infinity) =~ context.summary
    context
  end

  step "a Stop hook warning or one that stops the agent continuing is still shown", context do
    context = World.post_message(context, @thread, "wait for me")
    World.await_running(context, @thread)
    claude_informs(context, "warning", "Stop says: the secrets scan did not run")

    claude_informs(context, "notice", "Stop says: the budget is spent", %{
      "prevent_continuation" => true
    })

    claude_informs(context, "notice", "Another notice")
    context = claude_ends_turn(context)
    World.await_runs(context, @thread, ["completed", "completed"])

    assert claude_notices(context) == [
             "Another notice",
             "Stop says: the budget is spent",
             "Stop says: the secrets scan did not run"
           ]

    context
  end

  defp claude_informs(context, level, text, more \\ %{}) do
    claude_says(
      context,
      Map.merge(
        %{
          "type" => "system",
          "subtype" => "informational",
          "level" => level,
          "content" => text,
          "uuid" => "informs-#{:erlang.phash2({level, text})}"
        },
        more
      )
    )
  end

  defp claude_notices(context) do
    for(
      %{"type" => "system_notice"} = item <-
        StreamState.list(World.stream(context, @thread), "turn-item"),
      do: item["message"]
    )
    |> Enum.sort()
  end

  # --- a subagent's answer without Claude Code's note (upstream #34821) ---------------------------

  # An Agent call of the running turn, or of its subagent `parent`, as Claude Code sends it.
  defp claude_starts_agent(context, id, input, parent \\ nil) do
    input = Map.merge(%{"description" => "Helper", "prompt" => "Look around"}, input)

    claude_says(context, %{
      "type" => "assistant",
      "parent_tool_use_id" => parent,
      "message" => %{
        "id" => "m-#{id}",
        "role" => "assistant",
        "content" => [
          %{"type" => "tool_use", "id" => id, "name" => "Agent", "input" => input}
        ]
      }
    })

    started = fn state ->
      Enum.find(StreamState.list(state, "subagent"), &(&1["nativeTaskRef"]["nativeId"] == id))
    end

    context |> World.await_state(@thread, started) |> started.()
  end

  step "a Claude subagent finishes with a leading tools-used-before-summary note followed by {string}",
       %{args: [answer]} = context do
    context = running_turn(context)
    %{"id" => id} = claude_starts_agent(context, "agent-noted", %{})

    note = "<tools-used-before-summary>Read, Bash</tools-used-before-summary>\n\n"
    Map.merge(context, %{subagent: id, noted: note <> answer})
  end

  step "the parent receives the subagent's result", context do
    claude_says(context, %{
      "type" => "user",
      "parent_tool_use_id" => nil,
      "message" => %{
        "role" => "user",
        "content" => [
          %{
            "type" => "tool_result",
            "tool_use_id" => "agent-noted",
            "content" => [%{"type" => "text", "text" => context.noted}]
          }
        ]
      }
    })

    context
  end

  step "the summary reads {string} without the leading tools-used note",
       %{args: [answer]} = context do
    state =
      World.await_state(context, @thread, fn state ->
        StreamState.get(state, "subagent")[context.subagent]["status"] == "completed"
      end)

    subagent = StreamState.get(state, "subagent")[context.subagent]
    assert subagent["result"] == answer
    assert subagent_item(state, subagent)["result"] == answer
    context
  end

  # --- the model an agent file picks -------------------------------------------------------------

  step "a subagent whose agent file sets its own model", context do
    {context, _home} = skills_home(context)
    agents = Path.join([World.project(context).root, ".claude", "agents"])
    File.mkdir_p!(agents)

    File.write!(
      Path.join(agents, "review.md"),
      "---\nname: reviewer\ndescription: Reviews\nmodel: haiku\n---\nReview it.\n"
    )

    context
  end

  step "the subagent runs", context do
    context = running_turn(context)
    subagent = claude_starts_agent(context, "agent-review", %{"subagent_type" => "reviewer"})
    Map.put(context, :subagent, subagent)
  end

  step "its row and thread show that model, not the parent's", context do
    refute World.thread(context, @thread)["modelSelection"]["model"] =~ "haiku"
    assert context.subagent["model"] == "haiku"
    assert shown_model(context.subagent) == "haiku"
    context
  end

  step "an agent it spawns starts with its owner's model", context do
    nested =
      claude_starts_agent(
        context,
        "agent-nested",
        %{"subagent_type" => "general-purpose", "run_in_background" => true},
        "agent-review"
      )

    assert nested["model"] == "haiku"
    assert shown_model(nested) == "haiku"
    context
  end

  # The model a subagent's own thread shows, once that thread exists: it is written
  # after the row in its parent.
  defp shown_model(%{"childThreadId" => id}) do
    World.await_stream(id, &StreamState.get(&1, "thread")[id])["modelSelection"]["model"]
  end

  # --- where a signed-out instance signs in (upstream #32951) -------------------------------------

  step "a Claude instance uses the config directory {string}", %{args: [dir]} = context do
    context = World.fake_providers(context)
    HalC2.Test.Mc.Host.home(context)
    World.put_os_env("CLAUDE_CONFIG_DIR", nil)

    write_settings(context, fn settings ->
      put_in(settings, [Access.key("providerInstances", %{}), @work], %{
        "driver" => "claudeAgent",
        "enabled" => true,
        "config" => %{"homePath" => dir}
      })
    end)
  end

  step "the CLI is not signed in there", context do
    signed_out(context)
  end

  step "the instance's sign-in hint names {string}", %{args: [dir]} = context do
    work = claude(await_claude_auth(context, "unauthenticated", @work).providers, @work)
    assert work["message"] =~ "claude auth login"
    assert work["message"] =~ "CLAUDE_CONFIG_DIR set to #{dir}"

    # The built-in instance keeps Claude's own directory, which needs no naming.
    own = claude(await_claude_auth(context, "unauthenticated").providers)
    assert own["message"] =~ "claude auth login"
    refute own["message"] =~ "CLAUDE_CONFIG_DIR"
    context
  end

  # --- a custom endpoint that rewrites the version (upstream #34176) ------------------------------

  step "Claude Code {word} runs through the custom API endpoint {string}",
       %{args: [version, host]} = context do
    World.put_os_env("ANTHROPIC_BASE_URL", nil)
    World.put_os_env("FAKE_CLAUDE_VERSION", version)

    context
    |> World.fake_providers(claude_version: version)
    |> instance_env(%{"ANTHROPIC_BASE_URL" => "https://#{host}/v1"})
    |> Map.put(:claude_version, version)
  end

  step "a turn fails because the model needs a newer Claude Code than the {word} the endpoint reported",
       %{args: [reported]} = context do
    refusal =
      "API Error: 400 Claude Code #{reported} does not support this model; version 2.1.290 " <>
        "or newer is required. Run 'claude update', or update the Claude desktop app, then try again."

    context |> Map.put(:refusal, refusal) |> refused_model(@thread)
  end

  step "the turn's error says {string} rewrote the version and updating Claude Code will not fix it",
       %{args: [host]} = context do
    error = last_error(context)
    assert error =~ "endpoint #{host}"
    assert error =~ "rewrote the version"
    assert error =~ "Updating Claude Code will not fix this"
    refute error =~ "claude update"
    context
  end

  step "without a custom endpoint the error is Claude's own", context do
    context = context |> instance_env(%{}) |> refused_model("Direct")
    assert last_error(context, "Direct") == context.refusal
    context
  end

  # Until Claude has read a message with `text`.
  defp await_sent(context, text) do
    World.await_provider_log(context, "claude", fn entry ->
      content = get_in(entry, ["in", "message", "content"])
      content != nil and String.contains?(JSON.encode!(content), text)
    end)
  end

  # A turn of a new thread that ends as Claude Code ends one the API refused.
  defp refused_model(context, title) do
    text = "wait for me on #{title}"
    context = World.launch_on(context, title, "claudeAgent", text)
    await_sent(context, text)

    # The fake opens a turn with this too, but maybe not before the test speaks.
    claude_says(
      context,
      %{
        "type" => "system",
        "subtype" => "init",
        "claude_code_version" => context.claude_version
      },
      title
    )

    claude_says(
      context,
      %{
        "type" => "result",
        "subtype" => "success",
        "is_error" => true,
        "terminal_reason" => "api_error",
        "result" => context.refusal
      },
      title
    )

    context
  end

  # --- which login pays (upstream #29855) ---------------------------------------------------------

  step "a Claude instance authenticates via ANTHROPIC_API_KEY, apiKeyHelper or a Console managed key",
       context do
    for name <- ~w(ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL),
        do: World.put_os_env(name, nil)

    context |> World.fake_providers() |> Map.put(:managed, "/login managed key")
  end

  step "provider status is probed", context do
    Mc.ensure(HalC2.ProviderUsageLimits)

    labels =
      for {name, source, env} <- [
            {:key, "ANTHROPIC_API_KEY", %{"ANTHROPIC_API_KEY" => "sk-ant-test"}},
            {:helper, "apiKeyHelper", %{}},
            {:managed, context.managed, %{}},
            {:bedrock, context.managed, %{"CLAUDE_CODE_USE_BEDROCK" => "1"}},
            {:endpoint, context.managed, %{"ANTHROPIC_BASE_URL" => "https://proxy.test"}}
          ],
          into: %{} do
        # Beside a subscription, as a login kept from before the key was set.
        World.put_os_env("FAKE_CLAUDE_API_KEY_SOURCE", source)
        for {name, value} <- env, do: World.put_os_env(name, value)
        World.reset_provider_caches()
        :ok = HalC2.ProviderUsageLimits.refresh(["claudeAgent"])
        :sys.get_state(HalC2.ProviderUsageLimits)
        auth = claude(HalC2.Environment.providers())["auth"]
        for {name, _} <- env, do: World.put_os_env(name, nil)
        {name, auth}
      end

    Map.put(context, :logins, labels)
  end

  step "it shows the {string} auth label while Bedrock and custom-endpoint labels still take precedence",
       %{args: [label]} = context do
    for login <- [:key, :helper, :managed] do
      assert %{"status" => "authenticated", "label" => ^label} = context.logins[login]
    end

    assert context.logins.bedrock["label"] == "Amazon Bedrock"
    assert context.logins.endpoint["label"] == "Custom API endpoint"
    context
  end

  # --- a delegated child's prompt cache (upstream #22841) -----------------------------------------

  @cache_ttl "CLAUDE_CODE_PROMPT_CACHE_TTL"

  defp subagent_cache_setting(context, settings) do
    {context, home} = context |> World.fake_providers() |> skills_home()
    File.write!(Path.join(home, "settings.json"), JSON.encode!(settings))
    context
  end

  step "the user's Claude settings set the subagent prompt cache lifetime to 5 minutes",
       context do
    subagent_cache_setting(context, %{"subagentPromptCacheTtl" => "5m"})
  end

  step "the user has no subagent prompt cache setting", context do
    subagent_cache_setting(context, %{})
  end

  step "the instance sets a 1 hour prompt cache and the subagent setting is 5 minutes", context do
    context
    |> subagent_cache_setting(%{"subagentPromptCacheTtl" => "5m"})
    |> instance_env(%{@cache_ttl => "1h"})
  end

  step "a Claude thread delegates a task to a Claude child thread", context do
    context = World.launch_on(context, "caller", "claudeAgent", "wait for it")
    await_sent(context, "wait for it")
    World.await_row(World.thread_id(context, "caller"), & &1)
    parents = length(start_envs(context))
    {context, _pid} = finished_delegate(context, "child", "say Done", "claudeAgent")
    {parents, children} = Enum.split(start_envs(context), parents)
    assert parents != [] and children != []
    Map.merge(context, %{parent_envs: parents, child_envs: children})
  end

  step ~r/^the child runs with (?<cache>a 5 minute prompt cache|a 1 hour prompt cache|Claude's default prompt cache)$/,
       %{args: [cache]} = context do
    ttl =
      %{
        "a 5 minute prompt cache" => "5m",
        "a 1 hour prompt cache" => "1h",
        "Claude's default prompt cache" => nil
      }[cache]

    assert Enum.map(context.child_envs, & &1[@cache_ttl]) == [ttl]
    context
  end

  step "the parent keeps Claude's usual prompt cache", context do
    for env <- context.parent_envs, do: assert(env[@cache_ttl] == nil)
    context
  end

  # --- the size Claude compacts at (upstream #22654, #29220) --------------------------------------

  step ~r/^HAL-C2 sets Claude to compact at (?<ours>[\d,]+) tokens and Claude's settings say (?<theirs>[\d,]+)$/,
       %{args: [ours, theirs]} = context do
    context = World.fake_providers(context, claude_version: "999.0.0")
    {context, home} = skills_home(context)
    size = &(&1 |> String.replace(",", "") |> String.to_integer())

    File.write!(
      Path.join(home, "settings.json"),
      JSON.encode!(%{"autoCompactWindow" => size.(theirs)})
    )

    context
    |> World.put_settings(%{
      "providers" => %{"claudeAgent" => %{"autoCompactWindow" => to_string(size.(ours))}}
    })
    |> Map.merge(%{model: "claude-opus-5-5", window: size.(ours)})
  end

  step "a Claude turn runs", context do
    context
    |> World.launch_on(@thread, "claudeAgent", "report your usage", %{
      "modelSelection" => %{"instanceId" => "claudeAgent", "model" => context.model}
    })
    |> tap(&World.await_runs(&1, @thread, ["completed"]))
  end

  step ~r/^the context meter says the conversation compacts at about (?<size>[\d,]+) tokens$/,
       %{args: [size]} = context do
    assert %{"maxTokens" => 1_000_000, "autoCompactThreshold" => at} = context_usage(context)
    assert at == size |> String.replace(",", "") |> String.to_integer()

    # Claude compacts there too: what it starts with ranks over its own settings files.
    assert [settings] =
             for(["--settings", json] <- pairs(last_argv(context)), do: JSON.decode!(json))

    assert settings["autoCompactWindow"] == context.window
    context
  end

  # 600,000 characters of answers, about 150,000 tokens, on another provider.
  step "a thread's history is handed to a new Claude session", context do
    context = World.launch_on(context, @thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    [run] = World.runs(context, @thread)
    on = Map.take(run, ~w(providerInstanceId modelSelection providerThreadId))

    context =
      for n <- 1..20, reduce: context do
        context ->
          id = "handed-run-#{n}"
          extra = Map.merge(on, %{"id" => id, "ordinal" => run["ordinal"] + n})
          answer = "answer #{n} " <> String.duplicate("x", 30_000)

          context
          |> World.add_run(@thread, "completed", nil, extra)
          |> World.add_message(@thread, "user", "ask #{n}", nil, %{"runId" => id})
          |> World.add_message(@thread, "assistant", answer, nil, %{"runId" => id})
      end

    context =
      context
      |> switch_provider("claudeAgent", context.model)
      |> World.post_message(@thread, "Carry on")

    World.await_state(context, @thread, fn state ->
      match?(
        %{"status" => "completed", "providerInstanceId" => "claudeAgent"},
        HalC2.Projection.Shell.latest_run(StreamState.list(state, "run"))
      )
    end)

    context
  end

  step ~r/^at most (?<size>[\d,]+) tokens of history are brought along$/,
       %{args: [size]} = context do
    prompt = last_prompt(context)
    assert prompt =~ "<conversation_history>"
    assert prompt =~ "answer 20"
    # Four characters to a token, as the MC counts them.
    assert div(String.length(prompt) + 3, 4) <=
             size |> String.replace(",", "") |> String.to_integer()

    context
  end
end
