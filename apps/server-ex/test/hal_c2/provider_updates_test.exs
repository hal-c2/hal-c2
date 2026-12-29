defmodule HalC2.ProviderUpdatesTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  setup do
    # The latest release, as if already read from the registry.
    for driver <- ["codex", "claudeAgent"],
        do:
          :persistent_term.put(
            {HalC2.ProviderUpdates, driver},
            {"9.9.9", System.monotonic_time(:millisecond)}
          )

    on_exit(fn ->
      for driver <- ["codex", "claudeAgent"],
          do: :persistent_term.erase({HalC2.ProviderUpdates, driver})

      # What `advisory` offered here: a later test's update of another install would be
      # refused for it.
      for driver <- ["codex", "claudeAgent", "opencode", "grok", "pi"],
          do: :persistent_term.erase({HalC2.ProviderUpdates, driver, :offered})
    end)
  end

  # An executable at `real`, found through a symlink at `link`.
  defp install(dir, real, link) do
    real = Path.join(dir, real)
    link = Path.join(dir, link)
    File.mkdir_p!(Path.dirname(real))
    File.mkdir_p!(Path.dirname(link))
    File.write!(real, "")
    File.ln_s!(real, link)
    link
  end

  # A fake `name` in `<dir>/bin`, first on the PATH, that logs its arguments to
  # `<name>.log` and runs `script`.
  defp installer(dir, name, script \\ "exit 1") do
    path = Path.join([dir, "bin", name])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, ~s(#!/bin/sh\necho "$*" >> "#{dir}/#{name}.log"\n#{script}\n))
    File.chmod!(path, 0o755)
    HalC2.Test.Env.put_system("PATH", Path.dirname(path) <> ":" <> System.get_env("PATH"))
    path
  end

  defp asked(dir, name) do
    case File.read(Path.join(dir, name <> ".log")) do
      {:ok, log} -> String.split(log, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  # What the source `key` said, `ago` milliseconds ago.
  defp known(key, answer, ago \\ 0) do
    key = {HalC2.ProviderUpdates, key}
    :persistent_term.put(key, {answer, System.monotonic_time(:millisecond) - ago})
    on_exit(fn -> :persistent_term.erase(key) end)
  end

  # Version checks run (tests turn them off), with settings of the test's own.
  defp checks_on(dir) do
    HalC2.Test.Env.put_app(:home, dir)
    HalC2.Test.Env.put_app(:provider_update_checks, true)
    start_supervised!(HalC2.Settings)
    :ok = HalC2.Settings.watch(self())
  end

  # The advisory once what it had to ask for in the background has been answered.
  defp checked(driver, path, current) do
    HalC2.ProviderUpdates.advisory(driver, path, current)
    assert_receive {:hal_c2_providers_changed, _}, HalC2.Test.Wait.ms()
    HalC2.ProviderUpdates.advisory(driver, path, current)
  end

  # The advisory once it shows `command`: each answer that arrives is announced.
  defp shown(driver, path, current, command, instance \\ nil) do
    case HalC2.ProviderUpdates.advisory(driver, path, current, instance) do
      %{"updateCommand" => ^command} = advisory ->
        advisory

      _ ->
        assert_receive {:hal_c2_providers_changed, _}, HalC2.Test.Wait.ms()
        shown(driver, path, current, command, instance)
    end
  end

  # What an answer of pnpm's is kept by, for an instance with no variables of its own.
  defp no_env, do: :crypto.hash(:sha256, :erlang.term_to_binary([]))

  # Whatever is kept, or being asked, of the pnpm at `program`.
  defp pnpm_terms(program) do
    for {key, _} <- :persistent_term.get(),
        is_tuple(key) and elem(key, 0) == HalC2.ProviderUpdates,
        is_tuple(elem(key, 1)) and program in Tuple.to_list(elem(key, 1)),
        do: key
  end

  defp forget_after(program),
    do: on_exit(fn -> Enum.each(pnpm_terms(program), &:persistent_term.erase/1) end)

  test "a Homebrew install updates with brew", %{tmp_dir: dir} do
    path = install(dir, "Cellar/codex/0.1.0/bin/codex", "bin/codex")
    known({:homebrew, installer(dir, "brew"), "--formula", "codex"}, "9.9.9")

    assert %{
             "status" => "behind_latest",
             "latestVersion" => "9.9.9",
             "canUpdate" => true,
             "updateCommand" => "brew upgrade codex"
           } = HalC2.ProviderUpdates.advisory("codex", path, "0.1.0")
  end

  test "a Homebrew install is compared with what its brew says it would install, never npm",
       %{tmp_dir: dir} do
    checks_on(dir)

    brew =
      installer(dir, "brew", """
      case "$3 $4" in
        "--formula codex") echo '{"formulae":[{"versions":{"stable":"0.1.0"}}]}' ;;
        "--cask pi") echo '{"casks":[{"version":"latest"}]}' ;;
        "--cask claude-code") echo '{"casks":[{"version":"2.2.0,abc"}]}' ;;
        *) exit 1 ;;
      esac
      """)

    for {name, kind} <- [
          {"codex", "--formula"},
          {"pi", "--cask"},
          {"claude-code", "--cask"},
          {"opencode", "--formula"}
        ],
        key = {HalC2.ProviderUpdates, {:homebrew, brew, kind, name}},
        do:
          on_exit(fn ->
            :persistent_term.erase(key)
            :persistent_term.erase(Tuple.insert_at(key, 2, :reading))
          end)

    codex = install(dir, "Cellar/codex/0.1.0/bin/codex", "bin/codex")
    claude = install(dir, "Caskroom/claude-code/2.1.0/claude", "bin/claude")
    pi = install(dir, "Caskroom/pi/latest/pi", "bin/pi")
    opencode = install(dir, "Cellar/opencode/1.0.0/bin/opencode", "bin/opencode")

    assert %{"status" => "current", "latestVersion" => "0.1.0"} =
             checked("codex", codex, "0.1.0")

    assert %{"status" => "behind_latest", "latestVersion" => "2.2.0"} =
             checked("claudeAgent", claude, "2.1.0")

    # A cask with no version of its own, and a formula brew does not answer for.
    for {driver, path} <- [{"pi", pi}, {"opencode", opencode}] do
      assert %{"status" => "unknown", "latestVersion" => nil, "canUpdate" => true} =
               checked(driver, path, "1.0.0")
    end

    # Each was asked for once.
    assert asked(dir, "brew") == [
             "info --json=v2 --formula codex",
             "info --json=v2 --cask claude-code",
             "info --json=v2 --cask pi",
             "info --json=v2 --formula opencode"
           ]
  end

  test "a refresh by hand asks brew again within the hour, and with checks off nothing does",
       %{tmp_dir: dir} do
    checks_on(dir)
    installer(dir, "npm", "echo '\"9.9.9\"'")
    brew = installer(dir, "brew", ~s(echo '{"formulae":[{"versions":{"stable":"0.3.0"}}]}'))
    key = {:homebrew, brew, "--formula", "codex"}
    path = install(dir, "Cellar/codex/0.1.0/bin/codex", "bin/codex")
    other = install(dir, "lib/node_modules/@openai/codex/bin/codex.js", "npm/codex")
    for path <- [path, other], do: File.chmod!(path, 0o755)
    HalC2.Test.Env.put_app(:codex_command, [path])
    versions = {HalC2.Codex.Provider, :version}
    :persistent_term.put(versions, %{path => "0.1.0", other => "0.1.0"})
    on_exit(fn -> :persistent_term.erase(versions) end)

    latest = fn path ->
      HalC2.ProviderUpdates.advisory("codex", path, "0.1.0")["latestVersion"]
    end

    switch = fn on ->
      {:ok, _} = HalC2.Settings.update(&Map.put(&1, "enableProviderUpdateChecks", on))
    end

    known(key, "0.2.0")
    assert latest.(path) == "0.2.0"

    switch.(false)
    :ok = HalC2.ProviderUpdates.reread_installers(["codex"])
    assert latest.(path) == nil
    assert asked(dir, "brew") == []

    switch.(true)
    :ok = HalC2.ProviderUpdates.reread_installers(["claudeAgent"])
    assert latest.(path) == "0.2.0"
    :ok = HalC2.ProviderUpdates.reread_installers(["codex"])
    assert latest.(path) == "0.3.0"
    assert asked(dir, "brew") == ["info --json=v2 --formula codex"]

    # A registry is still read hourly.
    known("codex", "0.2.0")
    HalC2.Test.Env.put_app(:codex_command, [other])
    :ok = HalC2.ProviderUpdates.reread_installers(:all)
    assert latest.(other) == "0.2.0"
    assert asked(dir, "npm") == []
  end

  test "a brew that does not answer is stopped at the bound, and what it said before stays",
       %{tmp_dir: dir} do
    checks_on(dir)
    HalC2.Test.Env.put_app(:installer_lookup_timeout, 500)
    brew = installer(dir, "brew", ~s(echo $$ > "#{dir}/brew.pid"; exec sleep 600))
    path = install(dir, "Cellar/codex/0.1.0/bin/codex", "bin/codex")
    known({:homebrew, brew, "--formula", "codex"}, "0.2.0", :timer.seconds(3601))

    assert %{"status" => "behind_latest", "latestVersion" => "0.2.0"} =
             checked("codex", path, "0.1.0")

    pid = dir |> Path.join("brew.pid") |> File.read!() |> String.trim()
    assert {_, code} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
    assert code != 0, "brew #{pid} is still running"
    # And it is not asked again within the hour.
    assert asked(dir, "brew") == ["info --json=v2 --formula codex"]
  end

  test "a keg of another Homebrew than the brew on the PATH is offered nothing",
       %{tmp_dir: dir} do
    installer(dir, "brew")
    path = install(dir, "other/Cellar/codex/0.1.0/bin/codex", "other/bin/codex")

    assert %{
             "canUpdate" => false,
             "updateCommand" => nil,
             "status" => "unknown",
             "latestVersion" => nil
           } = HalC2.ProviderUpdates.advisory("codex", path, "0.1.0")

    # The same prefix by another name is the same Homebrew.
    File.ln_s!(dir, Path.join(dir, "alias"))
    aliased = Path.join(dir, "alias/Cellar/codex/0.1.0/bin/codex")
    install(dir, "Cellar/codex/0.1.0/bin/codex", "bin/codex")
    assert HalC2.ProviderUpdates.advisory("codex", aliased, "0.1.0")["canUpdate"]
  end

  test "a provider that is off or does not say its version is not looked up", %{tmp_dir: dir} do
    checks_on(dir)
    installer(dir, "npm", "echo '\"9.9.9\"'")
    :persistent_term.erase({HalC2.ProviderUpdates, "codex"})
    path = install(dir, "own/codex/run", "own/bin/codex")
    reading = {HalC2.ProviderUpdates, "codex", :reading}

    for unknown <- [nil, "unknown"] do
      assert %{"status" => "unknown"} = HalC2.ProviderUpdates.advisory("codex", path, unknown)
      refute :persistent_term.get(reading, false)
    end

    switch = fn enabled ->
      {:ok, _} =
        HalC2.Settings.update(&Map.put(&1, "providers", %{"codex" => %{"enabled" => enabled}}))
    end

    switch.(false)

    assert %{"status" => "unknown", "latestVersion" => nil} =
             HalC2.ProviderUpdates.advisory("codex", path, "0.1.0")

    refute :persistent_term.get(reading, false)
    assert asked(dir, "npm") == []

    switch.(true)
    assert checked("codex", path, "0.1.0")["latestVersion"] == "9.9.9"
  end

  test "a Codex from its own installer follows the channel, one beside it npm",
       %{tmp_dir: dir} do
    key = {HalC2.ProviderUpdates, :codex_channel, "latest"}
    :persistent_term.put(key, {"8.8.8", System.monotonic_time(:millisecond)})
    on_exit(fn -> :persistent_term.erase(key) end)
    own = install(dir, ".codex/packages/standalone/current/bin/codex", "own/codex")
    npm = install(dir, "lib/node_modules/@openai/codex/bin/codex.js", "bin/codex")

    assert HalC2.ProviderUpdates.advisory("codex", own, "0.1.0")["latestVersion"] == "8.8.8"
    assert HalC2.ProviderUpdates.advisory("codex", npm, "0.1.0")["latestVersion"] == "9.9.9"
  end

  test "a Codex from its own installer updates itself", %{tmp_dir: dir} do
    own = install(dir, "home/packages/standalone/releases/1/bin/codex", "own/codex")

    assert %{"canUpdate" => true, "updateCommand" => command} =
             HalC2.ProviderUpdates.advisory("codex", own, "0.1.0")

    assert command == "#{own} update"
  end

  # The advisory is read with every provider list, and an unreachable channel used to be
  # asked again each time.
  test "a release channel that does not answer is asked once an hour, keeping what it said",
       %{tmp_dir: dir} do
    key = {HalC2.ProviderUpdates, :codex_channel, "latest"}
    mark = Tuple.insert_at(key, 3, :reading)
    on_exit(fn -> :persistent_term.erase(key) end)
    {url, channel} = HalC2.Test.FakeHttp.start(%{"/latest" => {503, %{}}})
    HalC2.Test.Env.put_app(:codex_channels_url, url)
    HalC2.Test.Env.put_app(:provider_update_checks, true)
    HalC2.Test.CallTrace.calls({HalC2.PersistentTerm, :put, 2}, [[mark, :_]])
    own = install(dir, ".codex/packages/standalone/current/bin/codex", "own/codex")

    # In a process of its own: the test's own calls are not traced.
    latest = fn ->
      Task.await(
        Task.async(fn ->
          HalC2.ProviderUpdates.advisory("codex", own, "0.1.0")["latestVersion"]
        end)
      )
    end

    # An hour and a second after "8.8.8" was read, and with nothing read before.
    an_hour_ago = System.monotonic_time(:millisecond) - :timer.seconds(3601)

    for {before, asked} <- [{nil, 1}, {"8.8.8", 2}] do
      :persistent_term.erase(key)
      if before, do: :persistent_term.put(key, {before, an_hour_ago})
      assert latest.() == before
      assert_receive {:trace, _, :call, {_, :put, [^mark, true]}}
      assert_receive {:trace, _, :call, {_, :put, [^mark, false]}}, HalC2.Test.Wait.ms()

      assert latest.() == before
      HalC2.Test.CallTrace.delivered()
      refute_received {:trace, _, :call, _}
      assert length(HalC2.Test.FakeHttp.requests(channel)) == asked
    end
  end

  test "a global npm install updates its own prefix", %{tmp_dir: dir} do
    path = install(dir, "lib/node_modules/@openai/codex/bin/codex.js", "bin/codex")
    advisory = HalC2.ProviderUpdates.advisory("codex", path, "9.9.9")

    assert advisory["status"] == "current"
    assert advisory["updateCommand"] == "npm install -g --prefix #{dir} @openai/codex@latest"
  end

  test "OpenCode own install upgrades itself, and an npm one updates opencode-ai",
       %{tmp_dir: dir} do
    own = install(dir, "home/.opencode/bin/opencode", "home/bin/opencode")

    assert HalC2.ProviderUpdates.advisory("opencode", own, "1.14.19")["updateCommand"] ==
             "#{own} upgrade --method curl"

    # A script there is not what the curl installer leaves: OpenCode tells for itself what
    # installed it, so the installer does not write over the script.
    File.write!(own, "#!/bin/sh\nexec opencode-elsewhere \"$@\"\n")

    assert HalC2.ProviderUpdates.advisory("opencode", own, "1.14.19")["updateCommand"] ==
             "#{own} upgrade"

    npm = install(dir, "lib/node_modules/opencode-ai/bin/opencode", "bin/opencode")

    assert HalC2.ProviderUpdates.advisory("opencode", npm, "1.14.19")["updateCommand"] ==
             "npm install -g --prefix #{dir} opencode-ai@latest"
  end

  test "an install nothing here owns is reported without an update", %{tmp_dir: dir} do
    path = install(dir, "opt/codex", "bin/codex")

    assert %{"canUpdate" => false, "updateCommand" => nil, "status" => "unknown"} =
             HalC2.ProviderUpdates.advisory("codex", path, "unknown")
  end

  test "a version manager shim in a Homebrew keg is not updated through brew",
       %{tmp_dir: dir} do
    path = install(dir, "Cellar/mise/2025.1.0/bin/mise", "shims/codex")

    assert %{"canUpdate" => false, "updateCommand" => nil} =
             HalC2.ProviderUpdates.advisory("codex", path, "0.1.0")
  end

  test "dotted and semver versions order together: core first, then prerelease" do
    import HalC2.ProviderUpdates, only: [newer?: 2]

    # A dotted version is a release of its core: above the core's prereleases.
    assert newer?("1.2.3.0", "1.2.3-beta.1")
    refute newer?("1.2.3-beta.1", "1.2.3.0")
    # The fourth part outranks the same core's prerelease, not the other way round.
    assert newer?("1.2.3.1", "1.2.3")
    assert newer?("1.2.4-rc.1", "1.2.3.9")
    refute newer?("1.2.3", "1.2.3.0")
    refute newer?("1.2.3.0", "1.2.3")
  end

  test "a prerelease that extends another is newer, and a release beats every prerelease" do
    import HalC2.ProviderUpdates, only: [newer?: 2]

    assert newer?("1.0.0-alpha.1", "1.0.0-alpha")
    refute newer?("1.0.0-alpha", "1.0.0-alpha.1")
    assert newer?("1.0.0", "1.0.0-alpha.1")
    refute newer?("1.0.0-alpha.1", "1.0.0")

    # The semver spec's precedence chain, every pair in order.
    chain =
      ~w(1.0.0-alpha 1.0.0-alpha.1 1.0.0-alpha.beta 1.0.0-beta 1.0.0-beta.2 1.0.0-beta.11 1.0.0-rc.1 1.0.0)

    for {low, i} <- Enum.with_index(chain), {high, j} <- Enum.with_index(chain), i != j do
      assert newer?(high, low) == j > i, "#{high} vs #{low}"
    end
  end

  # A mise install of Codex configured by its backend name, and a `mise` first on the PATH
  # that runs `script` (after logging its arguments to `mise.log`) for every call.
  defp mise_install(dir, script) do
    installs = Path.join(dir, "mise/installs/npm-openai-codex/0.1.0")
    path = install(dir, "mise/installs/npm-openai-codex/0.1.0/bin/codex", "bin/codex")
    bin = Path.join(dir, "mise-bin")
    File.mkdir_p!(bin)

    File.write!(Path.join(bin, "mise"), """
    #!/bin/sh
    echo "$@" >> "#{Path.join(dir, "mise.log")}"
    #{String.replace(script, "INSTALLS", installs)}
    """)

    File.chmod!(Path.join(bin, "mise"), 0o755)
    old = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> old)
    on_exit(fn -> System.put_env("PATH", old) end)

    # Version checks run (tests turn them off), with settings of the test's own.
    home = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :provider_update_checks, true)

    on_exit(fn ->
      Application.put_env(:hal_c2, :home, home)
      Application.put_env(:hal_c2, :provider_update_checks, false)
      :persistent_term.erase({HalC2.ProviderUpdates, :mise_tool, path})
      :persistent_term.erase({HalC2.ProviderUpdates, :mise_tool, path, :reading})
    end)

    start_supervised!(HalC2.Settings)
    :ok = HalC2.Settings.watch(self())
    path
  end

  @mise_lists ~s(echo '{"npm:@openai/codex":[{"install_path":"INSTALLS","active":true,"requested_version":"latest"}]}')

  test "the shown mise command names the tool mise upgrades, once a version check read it",
       %{tmp_dir: dir} do
    path = mise_install(dir, @mise_lists)

    # Listing providers never waits on mise: the read runs beside it.
    assert HalC2.ProviderUpdates.advisory("codex", path, "0.1.0")["updateCommand"] ==
             "mise upgrade codex"

    assert_receive {:hal_c2_providers_changed, _}, 15_000

    assert HalC2.ProviderUpdates.advisory("codex", path, "0.1.0")["updateCommand"] ==
             "mise upgrade npm:@openai/codex"
  end

  test "with version checks off, listing providers runs no mise and shows the short name",
       %{tmp_dir: dir} do
    path = mise_install(dir, @mise_lists)

    {:ok, _} =
      HalC2.Settings.put(%{"enableProviderUpdateChecks" => false}, elem(HalC2.Settings.get(), 1))

    assert HalC2.ProviderUpdates.advisory("codex", path, "0.1.0")["updateCommand"] ==
             "mise upgrade codex"

    # A read is marked before it starts; none was, so mise never runs for this listing.
    refute :persistent_term.get({HalC2.ProviderUpdates, :mise_tool, path, :reading}, false)
    refute File.exists?(Path.join(dir, "mise.log"))
  end

  test "a tool mise holds at a chosen version is offered no update once mise says so",
       %{tmp_dir: dir} do
    path =
      mise_install(
        dir,
        ~s(echo '{"codex":[{"install_path":"INSTALLS","active":true,"requested_version":"0.1.0"}]}')
      )

    HalC2.ProviderUpdates.advisory("codex", path, "0.1.0")
    assert_receive {:hal_c2_providers_changed, _}, 15_000

    assert %{"updateCommand" => nil, "canUpdate" => false} =
             HalC2.ProviderUpdates.advisory("codex", path, "0.1.0")
  end

  test "a mise shim is offered nothing while what it runs is unknown", %{tmp_dir: dir} do
    shim = install(dir, "mise-bin/mise", "mise/shims/codex")

    assert %{"updateCommand" => nil, "canUpdate" => false} =
             HalC2.ProviderUpdates.advisory("codex", shim, "0.1.0")
  end

  test "what npm put under mise's Node is npm's to update", %{tmp_dir: dir} do
    path =
      install(
        dir,
        "mise/installs/node/22.0.0/lib/node_modules/@openai/codex/bin/codex.js",
        "bin/codex"
      )

    assert "npm install -g --prefix " <> _ =
             HalC2.ProviderUpdates.advisory("codex", path, "0.1.0")["updateCommand"]
  end

  test "a mise that never answers is stopped at the bound and the short name stays",
       %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :mise_lookup_timeout, 500)
    on_exit(fn -> Application.delete_env(:hal_c2, :mise_lookup_timeout) end)
    pid_file = Path.join(dir, "mise.pid")
    path = mise_install(dir, ~s(echo $$ > "#{pid_file}"; exec sleep 600))

    assert HalC2.ProviderUpdates.advisory("codex", path, "0.1.0")["updateCommand"] ==
             "mise upgrade codex"

    # The read ends at the bound, with mise stopped and reaped by then.
    assert_receive {:hal_c2_providers_changed, _}, 15_000
    pid = pid_file |> File.read!() |> String.trim()
    assert {_, code} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
    assert code != 0, "mise #{pid} is still running"

    assert HalC2.ProviderUpdates.advisory("codex", path, "0.1.0")["updateCommand"] ==
             "mise upgrade codex"
  end

  test "npm updates global packages kept in a Homebrew Node, not brew", %{tmp_dir: dir} do
    path =
      install(
        dir,
        "Cellar/node/22.1.0/lib/node_modules/@openai/codex/bin/codex.js",
        "bin/codex"
      )

    prefix = Path.join(dir, "Cellar/node/22.1.0")

    assert HalC2.ProviderUpdates.advisory("codex", path, "0.1.0")["updateCommand"] ==
             "npm install -g --prefix #{prefix} @openai/codex@latest"

    # A formula that carries its own node_modules is still brew's.
    installer(dir, "brew")
    own = install(dir, "Cellar/codex/0.1.0/libexec/lib/node_modules/@openai/codex/x", "own/codex")

    assert HalC2.ProviderUpdates.advisory("codex", own, "0.1.0")["updateCommand"] ==
             "brew upgrade codex"
  end

  test "the update command quotes arguments a shell would split", %{tmp_dir: dir} do
    path = install(dir, "my node/lib/node_modules/@openai/codex/bin/codex.js", "bin/codex")
    prefix = Path.join(dir, "my node")

    assert HalC2.ProviderUpdates.advisory("codex", path, "0.1.0")["updateCommand"] ==
             "npm install -g --prefix '#{prefix}' @openai/codex@latest"
  end

  test "Bun and pnpm global installs update through their own manager", %{tmp_dir: dir} do
    bun =
      install(
        dir,
        "home/.bun/install/global/node_modules/@openai/codex/bin/codex.js",
        "bin/codex"
      )

    assert HalC2.ProviderUpdates.advisory("codex", bun, "0.1.0")["updateCommand"] ==
             "bun add -g @openai/codex@latest"

    pnpm =
      install(
        dir,
        "share/pnpm/global/5/node_modules/@openai/codex/bin/codex.js",
        "pnpm/codex"
      )

    program = installer(dir, "pnpm")
    command = fn -> HalC2.ProviderUpdates.advisory("codex", pnpm, "0.1.0")["updateCommand"] end

    # Nothing is known of this pnpm yet.
    assert command.() == "pnpm add -g @openai/codex@latest"

    known({{:pnpm, no_env()}, program, "@openai/codex"}, "0.2.0")
    known({{:pnpm_version, no_env()}, program}, "10.3.9")
    assert command.() == "pnpm add -g @openai/codex@0.2.0"

    known({{:pnpm_version, no_env()}, program}, "10.4.0")
    assert command.() == "pnpm add -g --allow-build=@openai/codex @openai/codex@0.2.0"

    # What pnpm offers may be a prerelease; what is no version is never put in a command.
    known({{:pnpm, no_env()}, program, "@openai/codex"}, "0.2.0-beta.1+b7")

    assert command.() ==
             "pnpm add -g --allow-build=@openai/codex @openai/codex@0.2.0-beta.1+b7"

    known({{:pnpm, no_env()}, program, "@openai/codex"}, "0.2.0-beta.1 --force")
    assert command.() == "pnpm add -g --allow-build=@openai/codex @openai/codex@latest"
  end

  test "a pnpm install is compared with what pnpm would install, or has when that is all",
       %{tmp_dir: dir} do
    checks_on(dir)

    pnpm =
      installer(dir, "pnpm", """
      case "$*" in
        --version) echo 10.4.1 ;;
        *@openai/codex) [ "$1" = outdated ] && echo '{"@openai/codex":{"latest":"0.2.0"}}'; exit 1 ;;
        "outdated -g --format json opencode-ai") echo '{}' ;;
        "ls -g --json --depth 0 opencode-ai")
          echo '[{"dependencies":{}},{"dependencies":{"opencode-ai":{"version":"1.0.0"}}}]' ;;
        *) exit 1 ;;
      esac
      """)

    forget_after(pnpm)

    for {driver, package, current, latest} <- [
          {"codex", "@openai/codex", "0.1.0", "0.2.0"},
          {"opencode", "opencode-ai", "1.0.0", "1.0.0"}
        ] do
      real = "share/pnpm/global/5/node_modules/#{package}/bin/cli"
      path = install(dir, real, "pnpm/#{driver}")
      command = "pnpm add -g --allow-build=#{package} #{package}@#{latest}"
      # What it would install and which pnpm it is are asked for apart.
      assert %{"latestVersion" => ^latest} = shown(driver, path, current, command)
    end
  end

  test "pnpm is asked with each instance's own variables", %{tmp_dir: dir} do
    checks_on(dir)

    pnpm =
      installer(dir, "pnpm", """
      case "$*" in
        --version) echo 10.4.1 ;;
        *) echo '{"@openai/codex":{"latest":"'"${npm_config_registry:-0.2.0}"'"}}'; exit 1 ;;
      esac
      """)

    forget_after(pnpm)
    path = install(dir, "share/pnpm/global/5/node_modules/@openai/codex/bin/cli", "pnpm/codex")

    environment = [%{"name" => "npm_config_registry", "value" => "0.3.0", "sensitive" => false}]

    instances = %{"codex-work" => %{"driver" => "codex", "environment" => environment}}
    {:ok, _} = HalC2.Settings.update(&Map.put(&1, "providerInstances", instances))

    for {instance, latest} <- [{"codex", "0.2.0"}, {"codex-work", "0.3.0"}] do
      command = "pnpm add -g --allow-build=@openai/codex @openai/codex@#{latest}"

      assert %{"latestVersion" => ^latest} =
               shown("codex", path, "0.1.0", command, instance)
    end
  end

  test "with version checks off, or its provider off, listing asks pnpm nothing",
       %{tmp_dir: dir} do
    checks_on(dir)
    pnpm = installer(dir, "pnpm", "echo 10.4.1")
    forget_after(pnpm)
    path = install(dir, "share/pnpm/global/5/node_modules/@openai/codex/bin/cli", "pnpm/codex")

    for settings <- [
          %{"enableProviderUpdateChecks" => false},
          %{
            "enableProviderUpdateChecks" => true,
            "providers" => %{"codex" => %{"enabled" => false}}
          }
        ] do
      {:ok, _} = HalC2.Settings.update(&Map.merge(&1, settings))

      assert HalC2.ProviderUpdates.advisory("codex", path, "0.1.0")["updateCommand"] ==
               "pnpm add -g @openai/codex@latest"

      # Nothing is being asked in the background either.
      assert pnpm_terms(pnpm) == []
    end
  end

  test "a package in a project, or in another package, is no global install",
       %{tmp_dir: dir} do
    # A project in a folder called `lib` looks like npm's global folder but for its manifest.
    project = install(dir, "app/lib/node_modules/@openai/codex/bin/codex.js", "app/codex")
    File.write!(Path.join(dir, "app/lib/package.json"), "{}")
    plain = install(dir, "shop/node_modules/@openai/codex/bin/codex.js", "shop/codex")

    carried =
      install(
        dir,
        "lib/node_modules/tool/node_modules/x/lib/node_modules/@openai/codex/bin/codex.js",
        "bin/codex"
      )

    other = install(dir, "lib/node_modules/tool/bin/codex.js", "bin/other")

    for path <- [project, plain, carried, other] do
      assert %{"canUpdate" => false, "updateCommand" => nil} =
               HalC2.ProviderUpdates.advisory("codex", path, "0.1.0")
    end
  end

  test "Volta's command scripts update through Volta only where Volta holds the package",
       %{tmp_dir: dir} do
    bin = Path.join(dir, "Volta/bin")
    File.mkdir_p!(bin)
    cmd = Path.join(bin, "codex.cmd")
    File.write!(cmd, "@echo off\r\nvolta run %~n0 %*\r\n")
    other = Path.join(bin, "opencode.cmd")
    File.write!(other, "@echo off\r\nnode opencode.js %*\r\n")

    # No image for the package yet: Volta did not install it.
    assert HalC2.ProviderUpdates.advisory("codex", cmd, "0.1.0")["updateCommand"] == nil

    for package <- ["@openai/codex", "opencode-ai"],
        do: File.mkdir_p!(Path.join([dir, "Volta/tools/image/packages", package]))

    assert %{"canUpdate" => true, "updateCommand" => "volta install @openai/codex@latest"} =
             HalC2.ProviderUpdates.advisory("codex", cmd, "0.1.0")

    # A script Volta did not write is not Volta's to update.
    assert HalC2.ProviderUpdates.advisory("opencode", other, "1.0.0")["updateCommand"] == nil

    # On Unix, Volta's shims are links to `volta-shim`.
    shim = install(dir, "Volta/bin/volta-shim", "Volta/bin/pi")
    File.mkdir_p!(Path.join(dir, "Volta/tools/image/packages/@earendil-works/pi-coding-agent"))

    assert HalC2.ProviderUpdates.advisory("pi", shim, "1.0.0")["updateCommand"] ==
             "volta install @earendil-works/pi-coding-agent@latest"
  end

  test "only a global npm install can pin a version", %{tmp_dir: dir} do
    npm = install(dir, "lib/node_modules/@openai/codex/bin/codex.js", "bin/codex")
    assert HalC2.ProviderUpdates.advisory("codex", npm, "0.1.0")["canInstallVersion"]

    brew = install(dir, "Cellar/codex/0.1.0/bin/codex", "brew/codex")
    refute HalC2.ProviderUpdates.advisory("codex", brew, "0.1.0")["canInstallVersion"]
  end

  test "a WinGet Claude install is updated by hand, with the winget command shown",
       %{tmp_dir: dir} do
    path =
      install(
        dir,
        "Microsoft/WinGet/Packages/Anthropic.ClaudeCode/claude.exe",
        "Microsoft/WinGet/Links/claude.exe"
      )

    assert %{
             "status" => "behind_latest",
             "canUpdate" => false,
             "updateCommand" => "winget upgrade Anthropic.ClaudeCode"
           } = HalC2.ProviderUpdates.advisory("claudeAgent", path, "2.1.0")
  end

  # Upstream #14170: `claude update` said it worked and left the Claude a launcher starts.
  test "a launcher where Claude's own installer puts a link is updated by hand",
       %{tmp_dir: dir} do
    launcher = Path.join(dir, "home/.local/bin/claude")
    elsewhere = install(dir, "tools/claude/run", "other/.local/bin/claude")
    File.mkdir_p!(Path.dirname(launcher))
    File.write!(launcher, "#!/bin/sh\nexec /opt/claude-code/bin/claude \"$@\"\n")

    for path <- [launcher, elsewhere] do
      assert %{"canUpdate" => false, "updateCommand" => nil, "status" => "behind_latest"} =
               HalC2.ProviderUpdates.advisory("claudeAgent", path, "2.1.0")
    end

    # A data folder of the user's choosing (XDG_DATA_HOME) is still the installer's own,
    # and so is the program it puts there on Windows.
    native = install(dir, "xdg/claude/versions/2.1.0", "xdg-home/.local/bin/claude")

    for path <- [native, "C:\\Users\\me\\.local\\bin\\claude.exe"] do
      assert %{"canUpdate" => true, "updateCommand" => command} =
               HalC2.ProviderUpdates.advisory("claudeAgent", path, "2.1.0")

      assert command =~ "update"
    end
  end

  test "a native Claude install is compared with its release channel, not npm",
       %{tmp_dir: dir} do
    # The channel is read from the instance's Claude settings; none here, so latest.
    HalC2.Test.Env.put_system("CLAUDE_CONFIG_DIR", Path.join(dir, "claude-config"))
    path = install(dir, ".local/share/claude/versions/2.1.0/claude", ".local/bin/claude")

    # npm is at 9.9.9 (setup), but the channel still offers the installed one.
    assert %{"status" => "unknown", "latestVersion" => nil} =
             HalC2.ProviderUpdates.advisory("claudeAgent", path, "2.1.0")

    :persistent_term.put(
      {HalC2.ProviderUpdates, :claude_channel, "latest"},
      {"2.1.0", System.monotonic_time(:millisecond)}
    )

    on_exit(fn -> :persistent_term.erase({HalC2.ProviderUpdates, :claude_channel, "latest"}) end)

    assert %{"status" => "current", "latestVersion" => "2.1.0"} =
             HalC2.ProviderUpdates.advisory("claudeAgent", path, "2.1.0")
  end

  # Review of #1322: a lookup npm could not answer was not remembered, so every
  # provider snapshot ran `npm view` again and logged again.
  test "a failed npm lookup is not tried again within the hour", %{tmp_dir: dir} do
    bin = Path.join(dir, "path-bin")
    log = Path.join(dir, "npm.log")
    File.mkdir_p!(bin)
    File.write!(Path.join(bin, "npm"), "#!/bin/sh\necho \"$*\" >> #{log}\nexit 1\n")
    File.chmod!(Path.join(bin, "npm"), 0o755)
    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    previous = Application.fetch_env(:hal_c2, :provider_update_checks)
    Application.put_env(:hal_c2, :provider_update_checks, true)

    on_exit(fn ->
      System.put_env("PATH", path)

      case previous do
        {:ok, value} -> Application.put_env(:hal_c2, :provider_update_checks, value)
        :error -> Application.delete_env(:hal_c2, :provider_update_checks)
      end
    end)

    HalC2.Test.LogTap.attach()
    :persistent_term.erase({HalC2.ProviderUpdates, "codex"})
    codex = install(dir, "opt/codex/run", "bin/codex")

    assert HalC2.ProviderUpdates.advisory("codex", codex, "0.1.0")["status"] == "unknown"

    assert_receive {:logged, :warning, "Configured npm version lookup failed for @openai/codex"},
                   15_000

    assert HalC2.ProviderUpdates.advisory("codex", codex, "0.1.0")["status"] == "unknown"
    # Only the npm lookup's own line: the tap sees every warning the VM logs, and an
    # earlier test's client can still be logging its reconnects.
    refute_received {:logged, :warning, "Configured npm version lookup failed" <> _}
    assert [_] = log |> File.read!() |> String.split("\n", trim: true)
  end

  test "a release channel's answer is a plain version or nothing" do
    assert HalC2.ProviderUpdates.parse_channel_version("2.1.300\n") == "2.1.300"
    assert HalC2.ProviderUpdates.parse_channel_version("v2.1.300") == "2.1.300"
    assert HalC2.ProviderUpdates.parse_channel_version("<html>nope</html>") == nil
    assert HalC2.ProviderUpdates.parse_channel_version("") == nil
  end

  test "a version to install must be a plain release", %{tmp_dir: dir} do
    path = install(dir, "lib/node_modules/@openai/codex/bin/codex.js", "bin/codex")
    File.chmod!(path, 0o755)
    Application.put_env(:hal_c2, :codex_command, [path])
    on_exit(fn -> Application.delete_env(:hal_c2, :codex_command) end)

    assert {:error, %{"reason" => "This installation cannot install v1.0.0; rm -rf /."}} =
             HalC2.ProviderUpdates.update(%{
               "provider" => "codex",
               "targetVersion" => "1.0.0; rm -rf /"
             })
  end

  # Grok's latest is seeded like the others'.
  setup do
    :persistent_term.put(
      {HalC2.ProviderUpdates, "grok"},
      {"9.9.9", System.monotonic_time(:millisecond)}
    )

    on_exit(fn -> :persistent_term.erase({HalC2.ProviderUpdates, "grok"}) end)
  end

  test "Grok updates through its own updater, npm installs included", %{tmp_dir: dir} do
    own = install(dir, "home/.grok/bin/grok", "home/bin/grok")

    assert HalC2.ProviderUpdates.advisory("grok", own, "1.0.0")["updateCommand"] ==
             "#{own} update"

    npm = install(dir, "lib/node_modules/@xai-official/grok/bin/grok", "bin/grok")

    assert HalC2.ProviderUpdates.advisory("grok", npm, "1.0.0")["updateCommand"] ==
             "#{npm} update"
  end

  test "a Grok binary that cannot be resolved has no update command", %{tmp_dir: dir} do
    missing = Path.join(dir, "gone/grok")
    advisory = HalC2.ProviderUpdates.advisory("grok", missing, "1.0.0")
    assert advisory["status"] == "behind_latest"
    assert advisory["updateCommand"] == nil
    assert HalC2.ProviderUpdates.advisory("grok", nil, "1.0.0")["updateCommand"] == nil
  end

  test "a Grok in a Homebrew cask upgrades through brew only where brew owns the prefix",
       %{tmp_dir: dir} do
    path = install(dir, "brew/Caskroom/grok-build/1.0.0/grok", "brew/bin/grok")
    assert HalC2.ProviderUpdates.advisory("grok", path, "1.0.0")["updateCommand"] == nil

    brew = Path.join(dir, "brew/bin/brew")
    File.write!(brew, "#!/bin/sh\necho '{\"casks\":[{\"version\":\"1.0.60\"}]}'\n")
    File.chmod!(brew, 0o755)

    assert HalC2.ProviderUpdates.advisory("grok", path, "1.0.0")["updateCommand"] ==
             "#{brew} upgrade --cask grok-build"
  end

  test "a CLI in the Nix store is offered no update, whatever led there", %{tmp_dir: dir} do
    store = Path.join(dir, "store")
    Application.put_env(:hal_c2, :nix_store, store <> "/")
    on_exit(fn -> Application.delete_env(:hal_c2, :nix_store) end)

    # As npm lays a package out, so only the store says npm cannot replace it.
    npm = "abc-codex-0.1.0/lib/node_modules/@openai/codex/bin/codex.js"
    linked = install(dir, "store/" <> npm, "bin/codex")
    grok = install(dir, "store/def-grok/bin/grok", "bin/grok")

    # A profile links the directory, not the program in it.
    File.mkdir_p!(Path.join(store, "ghi-profile/bin"))
    File.ln_s!(Path.join(store, npm), Path.join(store, "ghi-profile/bin/codex"))
    File.ln_s!(Path.join(store, "ghi-profile"), Path.join(dir, "profile"))
    File.ln_s!(Path.join(store, "def-grok"), Path.join(dir, "grok-profile"))

    for {driver, path} <- [
          {"codex", linked},
          {"codex", Path.join(dir, "profile/bin/codex")},
          {"codex", Path.join(store, npm)},
          {"grok", grok},
          {"grok", Path.join(dir, "grok-profile/bin/grok")}
        ] do
      assert %{"status" => "behind_latest", "canUpdate" => false, "updateCommand" => nil} =
               HalC2.ProviderUpdates.advisory(driver, path, "0.1.0")
    end

    # The same package outside the store is npm's.
    outside = install(dir, "npm/lib/node_modules/@openai/codex/bin/codex.js", "npm/bin/codex")
    assert HalC2.ProviderUpdates.advisory("codex", outside, "0.1.0")["canUpdate"]
  end

  # A `port` beside the CLIs of the prefix `dir`/macports, answering `provides` as `answer`
  # once `port_answers/1` lets it.
  defp macports(dir, answer) do
    port = Path.join(dir, "macports/bin/port")
    File.mkdir_p!(Path.dirname(port))
    held = ~s(while [ -d "#{dir}" ] && ! rm "#{dir}/port.go" 2>/dev/null; do sleep 0.05; done)
    File.write!(port, ~s(#!/bin/sh\necho "$@" >> "#{dir}/port.log"\n#{held}\n#{answer}\n))
    File.chmod!(port, 0o755)
    home = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, dir)
    on_exit(fn -> Application.put_env(:hal_c2, :home, home) end)
    start_supervised!(HalC2.Settings)
    :ok = HalC2.Settings.watch(self())
  end

  defp port_answers(dir) do
    File.touch!(Path.join(dir, "port.go"))
    assert_receive {:hal_c2_providers_changed, _}, HalC2.Test.Wait.ms()
  end

  defp by_macports(dir, name, real) do
    path = install(dir, "macports/" <> real, "macports/bin/" <> name)
    key = {HalC2.ProviderUpdates, :macport, HalC2.Paths.canonical(path)}

    on_exit(fn ->
      :persistent_term.erase(key)
      :persistent_term.erase({key, :reading})
    end)

    path
  end

  test "a CLI MacPorts installed is updated by hand, with its port's command shown",
       %{tmp_dir: dir} do
    macports(dir, ~s(echo "$2 is provided by: agent-cli"))
    codex = by_macports(dir, "codex", "lib/node_modules/@openai/codex/bin/codex.js")
    grok = by_macports(dir, "grok", "share/grok/grok")

    for {driver, path} <- [{"codex", codex}, {"grok", grok}] do
      # Not offered to npm or Grok's own updater while MacPorts is still asked.
      assert %{"canUpdate" => false, "updateCommand" => nil} =
               HalC2.ProviderUpdates.advisory(driver, path, "0.1.0")

      port_answers(dir)

      assert %{"canUpdate" => false, "updateCommand" => "sudo port upgrade agent-cli"} =
               HalC2.ProviderUpdates.advisory(driver, path, "0.1.0")
    end

    # Asked once for each, and nothing but whose they are.
    assert dir |> Path.join("port.log") |> File.read!() |> String.split("\n", trim: true) ==
             for(path <- [codex, grok], do: "provides #{HalC2.Paths.canonical(path)}")
  end

  test "a package npm put under MacPorts' prefix is still npm's to update", %{tmp_dir: dir} do
    macports(dir, ~s(echo "$2 is not provided by a MacPorts port."))
    path = by_macports(dir, "codex", "lib/node_modules/@openai/codex/bin/codex.js")
    refute HalC2.ProviderUpdates.advisory("codex", path, "0.1.0")["canUpdate"]
    port_answers(dir)

    assert %{"canUpdate" => true, "updateCommand" => "npm install -g" <> _} =
             HalC2.ProviderUpdates.advisory("codex", path, "0.1.0")
  end

  describe "a check for updates a client asks for" do
    setup %{tmp_dir: dir} do
      gate = Path.join(dir, "gate")
      {_, 0} = System.cmd("mkfifo", [gate])

      # npm's answer about Codex waits at the gate.
      installer(dir, "npm", """
      case "$*" in
        *@openai/codex*) [ -p '#{gate}' ] && read _ < '#{gate}'; echo '"9.9.10"';;
        *) exit 1;;
      esac
      """)

      codex = install(dir, "opt/codex/run", "own/codex")
      File.chmod!(codex, 0o755)
      HalC2.Test.Env.put_app(:codex_command, [codex])
      HalC2.PersistentTerm.put({HalC2.Codex.Provider, :version}, %{codex => "0.1.0"})
      on_exit(fn -> :persistent_term.erase({HalC2.Codex.Provider, :version}) end)
      checks_on(dir)
      start_supervised!(HalC2.SkillScans)
      %{gate: gate}
    end

    defp check(count) do
      checks =
        for _ <- 1..count do
          Task.async(fn ->
            HalC2.Environment.refresh_providers(%{"latestVersionsOnly" => true})
          end)
        end

      HalC2.Test.StateWait.until(
        HalC2.SkillScans,
        &match?(%{latest_versions: %{waiters: waiters}} when length(waiters) == count, &1),
        HalC2.Test.Wait.ms()
      )

      checks
    end

    # Each asked npm on its own.
    test "shares one read with those asked for meanwhile, and all answer with what it found",
         %{tmp_dir: dir, gate: gate} do
      checks = check(3)
      held = HalC2.Test.HeldCommand.await_held(gate)
      # Reading the list of providers is not what the checks are waiting on.
      HalC2.Environment.providers()
      assert %{latest_versions: %{waiters: [_, _, _]}} = :sys.get_state(HalC2.SkillScans)
      HalC2.Test.HeldCommand.let_go(held)

      for answer <- Task.await_many(checks, HalC2.Test.Wait.ms()) do
        assert {:ok, %{"providers" => providers}} = answer
        codex = Enum.find(providers, &(&1["instanceId"] == "codex"))
        assert codex["versionAdvisory"]["latestVersion"] == "9.9.10"
      end

      assert [_once] = Enum.filter(asked(dir, "npm"), &(&1 =~ "@openai/codex"))
      # Other clients hear of it too.
      assert_receive {:hal_c2_providers_changed, _}, HalC2.Test.Wait.ms()
    end

    test "says so when it stopped, instead of answering as done", %{gate: gate} do
      [check] = check(1)
      held = HalC2.Test.HeldCommand.await_held(gate)
      {:monitors, [process: read]} = Process.info(Process.whereis(HalC2.SkillScans), :monitors)
      Process.exit(read, :kill)

      assert Task.await(check, HalC2.Test.Wait.ms()) ==
               {:error, "Could not check for provider updates."}

      HalC2.Test.HeldCommand.let_go(held)
    end
  end
end
