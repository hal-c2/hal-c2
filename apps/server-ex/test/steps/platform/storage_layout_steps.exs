defmodule HalC2.Steps.Platform.StorageLayout do
  @moduledoc """
  Steps for features/mc/platform/storage-layout.feature, and the storage
  steps mc-startup.feature and storage-migration.feature share.

  Linux and macOS users start a real MC (`HalC2.Test.Storage`) with the
  scenario's `/home/sam` as their home. A Windows user is resolved with
  `HalC2.Paths.app_dirs/4` under Windows path rules, since the MC cannot start
  as one here.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Paths
  alias HalC2.Test.{Mc, Storage}
  alias HalC2.Test.Mc.World

  # --- the user ------------------------------------------------------------------------

  step ~r/^an? (?<platform>Linux|macOS|Windows) user with no XDG variables and no HAL-C2 home configured$/,
       %{args: [platform]} = context do
    Storage.user(context, platform)
  end

  step ~r/^an? (?<platform>Linux|macOS|Windows) user with (?<var>XDG_[A-Z_]+) set to "(?<value>[^"]*)"$/,
       %{args: [platform, var, value]} = context do
    context |> Storage.user(platform) |> set_xdg(var, value)
  end

  step ~r/^(?<var>XDG_[A-Z_]+) is set to "(?<value>[^"]*)"$/, %{args: [var, value]} = context do
    context |> Storage.user() |> set_xdg(var, value)
  end

  step ~r/^a Linux user whose (?<kind>config|data|state|cache|runtime) directory does not exist yet$/,
       %{args: [kind]} = context do
    context = Storage.user(context)
    refute File.exists?(dir(kind))
    context
  end

  step "no HAL-C2 home is configured", context do
    Storage.user(context)
  end

  step "HAL_C2_HOME is {string}", %{args: [home]} = context do
    context = Storage.user(context)
    World.put_os_env("HAL_C2_HOME", Storage.path(context, home))
    put_in(context, [:mc, :spec], Storage.release_spec())
  end

  step "HAL_C2_HOME is {string} in the developer's shell", %{args: [home]} = context do
    context = Storage.user(context)
    World.put_os_env("HAL_C2_HOME", Storage.path(context, home))
    context
  end

  step "HAL_C2_MC_HOME is {string}", %{args: [home]} = context do
    context = Storage.user(context)
    World.put_os_env("HAL_C2_MC_HOME", Storage.path(context, home))
    put_in(context, [:mc, :spec], Storage.release_spec())
  end

  step "HAL_C2_MC_HOME is {string} and HAL_C2_HOME is {string}",
       %{args: [mc_home, home]} = context do
    context = Storage.user(context)
    World.put_os_env("HAL_C2_MC_HOME", Storage.path(context, mc_home))
    World.put_os_env("HAL_C2_HOME", Storage.path(context, home))
    put_in(context, [:mc, :spec], Storage.release_spec())
  end

  # --- starting ------------------------------------------------------------------------

  step "HAL-C2 starts", context do
    context = Storage.user(context)

    if context.storage_user.platform == "Windows" do
      env =
        Map.merge(
          %{
            "APPDATA" => Storage.path(context, "%APPDATA%"),
            "LOCALAPPDATA" => Storage.path(context, "%LOCALAPPDATA%")
          },
          context[:windows_env] || %{}
        )

      Map.put(context, :resolved, Paths.app_dirs(nil, env, "C:\\Users\\sam", :windows))
    else
      Storage.start(context)
    end
  end

  step "HAL-C2 starts and saves its settings", context do
    context = Storage.start(context)
    :ok = World.merge_settings(%{"providers" => %{"grok" => %{"enabled" => false}}})
    context
  end

  # --- settings that are symbolic links ------------------------------------------------

  step "settings.json is a symbolic link into a dotfiles repository", context do
    link_settings(context, 1)
  end

  step "settings.json is reached through a chain of {int} symbolic links",
       %{args: [count]} = context do
    link_settings(context, count)
  end

  step "settings are saved", context do
    saved = %{"providers" => %{"grok" => %{"enabled" => false}}}
    {settings, version} = HalC2.Settings.get()
    reply = HalC2.Settings.put(Map.merge(settings, saved), version)
    Map.merge(context, %{saved: saved, save_reply: reply})
  end

  step "the target file is rewritten and the link remains", context do
    assert {:ok, _} = context.save_reply
    assert_rewritten(context)
  end

  step "the file at the end is rewritten and the links remain", context do
    assert {:ok, _} = context.save_reply
    assert_rewritten(context)
  end

  step "the save is refused, as reading the path would be", context do
    assert {:error, _} = context.save_reply
    # Linux reads a path of 41 links as ELOOP too.
    assert {:error, :eloop} = File.read(context.settings_link)
    assert File.read!(context.settings_target) == context.original
    context
  end

  # The MC's settings.json becomes the first of `count` links, the last of which leads
  # to a file in a dotfiles folder of the scenario's own. The system counts every link in
  # the whole path, so a folder above the scenario that is itself a link (a scratch
  # TMPDIR often is) counts too: the chain is shorter by those.
  defp link_settings(context, count) do
    context = Storage.start(context)
    Mc.ensure(HalC2.Settings)
    :ok = World.merge_settings(%{"timestampFormat" => "24-hour"})
    path = Path.join(Paths.config_dir(), "settings.json")
    dotfiles = Paths.canonical(Mc.tmp_dir(context.mc, "dotfiles"))
    target = Path.join(dotfiles, "settings.json")
    File.rename!(path, target)
    original = File.read!(target)
    above = Enum.find(0..count, &Paths.canonical(Path.dirname(path), &1))

    last =
      Enum.reduce((count - above)..2//-1, target, fn n, to ->
        link = Path.join(dotfiles, "link-#{n}")
        File.ln_s!(to, link)
        link
      end)

    File.ln_s!(last, path)
    assert {:ok, %{type: :symlink}} = File.lstat(path)
    Map.merge(context, %{settings_link: path, settings_target: target, original: original})
  end

  defp assert_rewritten(context) do
    {:ok, %{type: :symlink}} = File.lstat(context.settings_link)
    assert File.read!(context.settings_target) != context.original

    assert %{"providers" => %{"grok" => %{"enabled" => false}}} =
             JSON.decode!(File.read!(context.settings_target))

    # The directory beside the target holds no temporary file.
    refute Enum.any?(
             File.ls!(Path.dirname(context.settings_target)),
             &String.ends_with?(&1, ".tmp")
           )

    context
  end

  step "HAL-C2 stores a secret for the first time", context do
    context = Storage.start(context)
    :ok = HalC2.Secrets.put("relay-token", "s3cret")
    context
  end

  step ~r/^a developer starts HAL-C2 from a linked git worktree$/, context do
    Storage.start_checkout(context, :worktree)
  end

  step "the server is started from a linked worktree", context do
    context |> Storage.user() |> Map.put(:checkout_kind, :worktree)
  end

  step "a developer starts a development server from a linked git worktree", context do
    Storage.start_checkout(context, :worktree)
  end

  step "the installed app's {string} is not touched", %{args: [dir]} = context do
    Storage.assert_untouched(context, Storage.path(context, dir))
    context
  end

  step "a developer starts a development server", context do
    Storage.start_checkout(
      context,
      context[:checkout_kind] || :worktree,
      context[:server_args] || []
    )
  end

  step ~r/^the server is given (?<flag>--home-dir|--base-dir) "(?<dir>[^"]+)"$/,
       %{args: [flag, dir]} = context do
    context = Storage.user(context)
    Map.put(context, :server_args, [flag, Storage.path(context, dir)])
  end

  # The development runner is `mix hal_c2.server` from the worktree; the server is the
  # release's start command, which reads the flags in its shell script.
  step ~r/^a developer starts (?<what>the development runner|the server) from a linked git worktree with (?<flag>--home-dir|--base-dir) "(?<dir>[^"]+)"$/,
       %{args: [what, flag, dir]} = context do
    args = [flag, Storage.path(context, dir)]

    if what == "the server",
      do: Storage.start_release(context, args),
      else: Storage.start_checkout(context, :worktree, args)
  end

  # What `take_home_flags/1` makes of the flags: the home the command then resolves its
  # files in, worked out here without changing this VM's own.
  step ~r/^an operator runs "doctor" with (?<flag>--home-dir|--base-dir) "(?<dir>[^"]+)"$/,
       %{args: [flag, dir]} = context do
    {:ok, home, ["doctor"]} = Paths.home_flags(["doctor", flag, Storage.path(context, dir)])
    Map.put(context, :command_dirs, Paths.mc_dirs(home, System.get_env(), Paths.user_home()))
  end

  step "the command looks only in {string}", %{args: [root]} = context do
    root = Storage.path(context, root)

    for {_kind, dir} <- context.command_dirs do
      assert String.starts_with?(dir, root <> "/"), "#{dir} is not under #{root}"
    end

    context
  end

  step "every kind lives under {string}", %{args: [root]} = context do
    root = Storage.path(context, root)

    for kind <- [:config, :data, :state, :cache] do
      dir = Map.fetch!(Paths.dirs(), kind)
      assert String.starts_with?(dir, root <> "/"), "#{dir} is not under #{root}"
      assert File.dir?(dir)
    end

    assert String.starts_with?(HalC2.Store.home_path(), root <> "/")
    context
  end

  # --- pairing with whichever server runs -------------------------------------------------

  # An MC started as a release (the installed profile) or from a checkout (the
  # development profile), with its runtime record in that profile's state directory.
  step ~r/^(?<which>the installed|a development) server is running with no HAL-C2 home configured$/,
       %{args: [which]} = context do
    context = Storage.user(context)
    for var <- ~w(HAL_C2_HOME HAL_C2_MC_HOME), do: World.put_os_env(var, nil)

    {context, home} =
      if which == "the installed",
        do: {Storage.start(context), nil},
        else: {Storage.start_checkout(context, :checkout), :dev}

    assert Application.get_env(:hal_c2, :home) == home
    assert File.exists?(HalC2.RuntimeRecord.path())
    Map.put(context, :running_profile, home)
  end

  # `the user runs "hal-c2 pair"` is the shared step in common_steps.exs
  # (`HalC2.Test.Storage.pair/1`).
  # The command's lines, one entry per line of output.
  defp pair_lines(output), do: Enum.flat_map(output, &String.split(&1, "\n"))

  step "it prints a pairing link for that server", context do
    [link] = pair_lines(context.pair_output)
    base = "http://127.0.0.1:#{context.mc.port}/pair#token="
    assert String.starts_with?(link, base), link
    # The token is in the running server's store: it pairs a client with that server.
    token = String.replace_prefix(link, base, "")
    assert {200, %{"access_token" => access}} = Mc.exchange(context.mc, token)
    assert is_binary(access)
    # Nothing was made for the profile the command was run from.
    other = if context.running_profile == nil, do: :dev, else: nil
    dirs = Paths.mc_dirs(other, System.get_env(), Paths.user_home())
    refute File.exists?(Path.join(dirs.data, "hal-c2.sqlite"))
    context
  end

  step "no server is running for the HAL-C2 home {string}", %{args: [home]} = context do
    context = Storage.user(context)
    dir = Storage.path(context, home)
    World.put_os_env("HAL_C2_HOME", dir)
    refute HalC2.RuntimeRecord.running({:root, dir})
    context
  end

  # The installed server's own command, which looks only at the home the environment names.
  step "the user runs \"hal-c2 pair\" for the HAL-C2 home {string}", %{args: [home]} = context do
    assert System.get_env("HAL_C2_HOME") == Storage.path(context, home)
    Storage.pair_from_release(context)
  end

  step "it says no running server was found", context do
    assert {:error, message} = context.pair_output
    assert message =~ "No running server was found"
    context
  end

  step "the command it suggests to start one names the HAL-C2 home {string}",
       %{args: [home]} = context do
    assert {:error, message} = context.pair_output
    assert [_, command] = Regex.run(~r/Start one with `([^`]+)`/, message)
    assert command == "HAL_C2_HOME=#{Storage.path(context, home)} hal-c2-service"
    context
  end

  step ~r/^(?:a development|the installed) server is running beside it$/, context do
    Storage.running_beside(context)
  end

  step "a developer asks a checkout for the installed server's pairing link", context do
    Storage.pair_release(context)
  end

  # Serve on 443 already fronts the running server, but as localhost, not the
  # 127.0.0.1 address the pair command would publish: reusing it must be decided
  # by that server's identity, not the checkout profile's.
  step "Tailscale already serves that server at another loopback address", context do
    HalC2.Test.TailnetFront.join(Mc.tmp_dir(context.mc, "tailscale"), "box.tail5e3a.ts.net", %{
      "serve" => %{"box.tail5e3a.ts.net:443" => "http://localhost:#{context.mc.port}"}
    })

    context
  end

  step "a developer asks a checkout for the installed server's pairing link over Tailscale",
       context do
    Storage.pair_checkout(context, ["--release", "--tailscale"])
  end

  step "it prints a Tailscale pairing link for that server", context do
    [link] = pair_lines(context.pair_output)
    base = "https://box.tail5e3a.ts.net/pair#token="
    assert String.starts_with?(link, base), link
    token = String.replace_prefix(link, base, "")
    assert {200, %{"access_token" => access}} = Mc.exchange(context.mc, token)
    assert is_binary(access)
    context
  end

  step "a developer asks a checkout for a pairing link", context do
    Storage.pair_checkout(context, [])
  end

  step "an operator runs the installed server's own pair command", context do
    Storage.pair_from_release(context)
  end

  # A chosen home is named, so the start command it suggests pairs with what it starts;
  # with none chosen it is the installed MC.
  step ~r/^the (?:developer|operator) is told the installed server is not running$/, context do
    assert {:error, message} = context.pair_output

    case System.get_env("HAL_C2_MC_HOME") || System.get_env("HAL_C2_HOME") do
      nil -> assert message =~ "The installed MC is not running"
      home -> assert message =~ "No running server was found for the HAL-C2 home #{home}."
    end

    context
  end

  step "the developer is not told to leave --release out", context do
    assert {:error, message} = context.pair_output
    refute message =~ "leave --release out"
    context
  end

  # Starts the MC as a release does with the home the scenario chose.
  step "the server of that home is running", context do
    context = Storage.start(context)
    assert File.exists?(HalC2.RuntimeRecord.path())
    Map.put(context, :running_profile, context.mc.spec)
  end

  step "no store is made at the chosen home", context do
    dirs = Paths.mc_dirs(context.mc.spec, System.get_env(), Paths.user_home())
    refute File.exists?(Path.join(dirs.data, "hal-c2.sqlite"))
    context
  end

  step "no pairing token is made", context do
    assert HalC2.Auth.pairing_links() == []
    installed = Paths.mc_dirs(nil, System.get_env(), Paths.user_home())
    refute File.exists?(Path.join(installed.data, "hal-c2.sqlite"))
    context
  end

  # --- where things are ----------------------------------------------------------------

  step ~r/^its (?<kind>config|data|state|cache|runtime) directory is (?<path>.+)$/,
       %{args: [kind, path]} = context do
    expected = expected_path(context, path)

    case context[:resolved] do
      %{} = resolved ->
        assert Map.fetch!(resolved, String.to_atom(kind)) == expected

      nil ->
        assert dir(kind) == expected

        # The MC keeps nothing in the runtime directory, so it only resolves it; its
        # own files are under an `elixir` level in each of the other kinds.
        if kind != "runtime" do
          assert File.dir?(expected), "#{expected} was not created"
          assert Map.fetch!(Paths.dirs(), String.to_atom(kind)) == Path.join(expected, "elixir")
        end
    end

    context
  end

  step "nothing is written under {string}", %{args: [path]} = context do
    real = Storage.path(context, path)
    Storage.assert_untouched(context, real)
    context
  end

  step ~r/^HAL-C2 creates its (?<kind>config|data|state|cache|runtime) directory readable only by the user$/,
       %{args: [kind]} = context do
    assert private?(dir(kind)), "#{dir(kind)} is not private"

    if kind != "runtime" do
      mc_dir = Map.fetch!(Paths.dirs(), String.to_atom(kind))
      assert private?(mc_dir), "#{mc_dir} is not private"
    end

    context
  end

  step "its {string} directory in the data directory is readable only by the user",
       %{args: [name]} = context do
    dir = Path.join(Paths.data_dir(), name)
    assert private?(dir)
    assert File.regular?(Path.join(dir, "relay-token.bin"))
    assert mode(Path.join(dir, "relay-token.bin")) == 0o600
    context
  end

  step "every kind lives under the worktree's {string} directory", %{args: [name]} = context do
    root = Path.join(context.checkout, name)

    for kind <- [:config, :data, :state, :cache] do
      dir = Map.fetch!(Paths.dirs(), kind)
      assert dir == Path.join([root, Atom.to_string(kind), "elixir"])
      assert File.dir?(dir)
    end

    assert HalC2.Store.home_path() == Path.join(root, "data/elixir/hal-c2.sqlite")
    context
  end

  step "there is no {string} or {string} level inside it", %{args: names} = context do
    data = Storage.app_dirs().data

    for name <- names,
        do: refute(File.exists?(Path.join(data, name)), "#{data} has a #{name} level")

    context
  end

  # --- the MC's files ----------------------------------------------------------------

  step(~r/^the MC keeps (?<what>.+) at "(?<path>[^"]+)"$/, context, do: keeps(context))

  step "its database is {string}", %{args: [path]} = context do
    expected = Storage.path(context, path)
    assert HalC2.Store.home_path() == expected
    assert File.regular?(expected)
    context
  end

  step "the MC has threads, settings, provider sign-ins and secrets", context do
    context = context |> Storage.start() |> World.create_thread("Kept")
    :ok = World.merge_settings(%{"providers" => %{"grok" => %{"enabled" => false}}})
    credentials = HalC2.Acp.cursor_credentials("cursor")
    File.mkdir_p!(Path.dirname(credentials))
    File.write!(credentials, ~s({"accessToken":"cursor-sign-in"}))
    :ok = HalC2.Secrets.put("relay-token", "s3cret")

    # A downloaded tool: the registry agent "acme", installed into the cache.
    context = context |> HalC2.Test.AcpFixtures.publish() |> prepare_acme()
    assert File.dir?(Path.join([Paths.cache_dir(), "tools", "acme"]))
    Map.put(context, :archive_fetches, archive_fetches(context))
  end

  step "the user deletes {string} and restarts the MC", %{args: [path]} = context do
    File.rm_rf!(Storage.path(context, path))
    :persistent_term.erase({HalC2.Acp.Catalog, :index})
    Storage.restart(context)
  end

  step "the threads, settings, provider sign-ins and secrets are all still there", context do
    assert World.thread(context, "Kept")["title"] == "Kept"
    assert get_in(HalC2.Settings.settings(), ["providers", "grok", "enabled"]) == false
    assert File.read!(HalC2.Acp.cursor_credentials("cursor")) =~ "cursor-sign-in"
    assert HalC2.Secrets.get("relay-token") == "s3cret"
    context
  end

  step "downloaded tools are fetched again when they are next needed", context do
    refute File.exists?(Path.join([Paths.cache_dir(), "tools", "acme"]))
    context = prepare_acme(context)
    assert {:ok, _} = context.reply
    assert File.dir?(Path.join([Paths.cache_dir(), "tools", "acme"]))
    assert archive_fetches(context) == context.archive_fetches + 1
    context
  end

  # --- helpers -------------------------------------------------------------------------

  defp set_xdg(context, var, value) do
    if context.storage_user.platform == "Windows" do
      Map.update(context, :windows_env, %{var => value}, &Map.put(&1, var, value))
    else
      # Relative values stay as they are: the MC must ignore them.
      value = if String.starts_with?(value, "/"), do: Storage.path(context, value), else: value
      World.put_os_env(var, value)
      context
    end
  end

  # HAL-C2's own directory for `kind` (runtime included) as the running MC resolves it.
  defp dir(kind), do: Map.fetch!(Storage.app_dirs(), String.to_atom(kind))

  defp expected_path(context, ~s(the worktree's ") <> rest),
    do: Path.join(context.checkout, String.trim_trailing(rest, "\""))

  defp expected_path(context, ~s(") <> rest),
    do: Storage.path(context, String.trim_trailing(rest, "\""))

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)
  defp private?(dir), do: File.dir?(dir) and mode(dir) == 0o700

  defp keeps(%{args: [what, path]} = context) do
    expected = Storage.path(context, path)
    under = &String.starts_with?(&1, expected <> "/")

    case what do
      "its settings" ->
        :ok = World.merge_settings(%{"providers" => %{"grok" => %{"enabled" => false}}})
        assert File.regular?(expected)

      "temporary files" ->
        assert under.(HalC2.Scratch.dir("hal-c2-step"))

      "its keybindings" ->
        assert HalC2.Environment.server_config()["keybindingsConfigPath"] == expected

      "its themes" ->
        Mc.ensure(HalC2.EnvironmentThemes)
        assert File.dir?(expected)

      "its database" ->
        assert HalC2.Store.home_path() == expected
        assert File.regular?(expected)

      "its environment id" ->
        assert File.read!(expected) == context.mc.environment

      "its access token" ->
        assert File.regular?(expected)

      "attachments" ->
        assert HalC2.Attachments.dir() == expected

      "browser captures" ->
        assert HalC2.Mcp.Preview.artifacts_dir() == expected

      "the worktrees it creates" ->
        assert under.(elem(HalC2.Vcs.worktree_path("/code/app", "feature/login"), 1))

      "installed plugins" ->
        Mc.ensure(HalC2.Settings)
        Mc.ensure(HalC2.Plugins)
        assert :sys.get_state(HalC2.Plugins).dir == expected

      "secrets" ->
        :ok = HalC2.Secrets.put("relay-token", "s3cret")
        assert File.regular?(Path.join(expected, "relay-token.bin"))

      "provider sign-ins" ->
        assert under.(HalC2.Acp.cursor_credentials("cursor"))

      "provider data" ->
        assert under.(HalC2.Acp.Antigravity.profile("antigravity"))

      "cluster membership" ->
        # The MC makes its cluster certificate when `HalC2.Cluster` starts.
        Mc.ensure(HalC2.Cluster)
        assert HalC2.Cluster.dir(Paths.data_dir()) == expected
        assert File.regular?(Path.join(expected, "mc.pem"))

      "staged upgrades" ->
        assert under.(HalC2.Upgrade.Source.cache_dir("9.9.9"))

      "scheduled tasks" ->
        Mc.ensure(HalC2.ScheduledTasks)
        Mc.ensure(HalC2.Flows.Supervisor)
        assert :sys.get_state(HalC2.ScheduledTasks).path == expected

      "device hub state" ->
        assert under.(HalC2.Devices.agent_state_dir())

      "the pids of its programs" ->
        assert HalC2.Subprocess.Orphans.dir() == expected
        assert File.dir?(expected)

      logs when logs in ["server, trace and provider logs", "its logs"] ->
        assert HalC2.Environment.server_config()["observability"]["logsDirectoryPath"] == expected
        assert under.(HalC2.Traces.path())
        assert under.(HalC2.ProviderLog.path("thread-1"))

      "downloaded tools" ->
        assert under.(HalC2.Acp.Antigravity.managed_dir())

      "the ACP registry" ->
        assert Path.dirname(HalC2.Acp.Catalog.cache_path()) == expected

      "the Pi cache" ->
        assert under.(HalC2.Pi.extension_path())

      "the usage scan cache" ->
        # The file name's `*` is the cache's version, a number a new scan format raises.
        name = expected |> Path.basename() |> Regex.escape() |> String.replace("\\*", "\\d+")
        assert Path.dirname(HalC2.Usage.cache_path()) == Path.dirname(expected)
        assert Path.basename(HalC2.Usage.cache_path()) =~ Regex.compile!("\\A#{name}\\z")

      "model rates for usage" ->
        assert HalC2.Usage.Pricing.snapshot_path() == expected
    end

    context
  end

  defp prepare_acme(context) do
    context =
      if Map.has_key?(context.clients, "ops"),
        do: context,
        else: World.put_client(context, "ops", Mc.connect(context.mc))

    {reply, context} =
      World.call(context, "server.prepareAcpRegistryAgent", %{"agentId" => "acme"}, "ops")

    Map.put(context, :reply, reply)
  end

  defp archive_fetches(context),
    do:
      context
      |> HalC2.Test.AcpFixtures.registry_requests()
      |> Enum.count(&(&1 != "registry.json"))
end
