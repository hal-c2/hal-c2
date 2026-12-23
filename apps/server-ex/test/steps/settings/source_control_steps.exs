defmodule HalC2.Steps.Settings.SourceControl do
  @moduledoc """
  The Source Control settings panel's MC half: the tools `server.discoverSourceControl`
  reports, the credentials the MC talks to hosts with (the fake `gh` and a loopback
  `HalC2.Test.FakeHttp` Bitbucket, never the network), and what a client coming back
  to its window does to a checkout's status (`HalC2.BackgroundPolicy`).
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @bitbucket_env ~w(HAL_C2_BITBUCKET_ACCESS_TOKEN HAL_C2_BITBUCKET_EMAIL HAL_C2_BITBUCKET_API_TOKEN HAL_C2_BITBUCKET_API_BASE_URL)

  # The first bytes of an x86_64 Mach-O: no Linux or Apple Silicon kernel runs it.
  @intel_only <<0xCF, 0xFA, 0xED, 0xFE, 0x07, 0x00, 0x00, 0x01, 0x03, 0x00, 0x00, 0x00>>

  defp unset_env(name) do
    previous = System.get_env(name)
    System.delete_env(name)
    ExUnit.Callbacks.on_exit(fn -> if previous, do: System.put_env(name, previous) end)
  end

  # Only the tools a scenario put in place are found: the machine's own would answer.
  defp discover(context) do
    for exe <- ~w(jj gh glab az fj tea),
        Application.get_env(:hal_c2, :"#{exe}_command") in [nil, exe],
        do: World.put_app_env(:"#{exe}_command", "hal-c2-test-no-#{exe}")

    started = System.monotonic_time(:millisecond)
    {result, context} = World.call!(context, "server.discoverSourceControl", %{})
    took = System.monotonic_time(:millisecond) - started
    Map.merge(context, %{discovery: result, discovery_took: took})
  end

  defp discovered(context, label) do
    %{"versionControlSystems" => vcs, "sourceControlProviders" => providers} = context.discovery
    Enum.find(vcs ++ providers, &(&1["label"] == label)) || flunk("#{label} was not reported")
  end

  step("the panel loads", context, do: discover(context))

  step("the user rescans Git and hosting integrations", context, do: discover(context))

  # --- credentials -----------------------------------------------------------------------

  step "no GitHub token is saved in Settings", context do
    Mc.ensure(HalC2.Settings)
    refute inspect(HalC2.Settings.settings()) =~ ~r/token/i
    context
  end

  step "{string} is set for the MC", %{args: [name]} = context do
    value = "#{String.downcase(name)}-#{System.unique_integer([:positive])}"
    Shared.put_env(name, value)
    Map.put(context, :env_token, {name, value})
  end

  # The fake `gh` writes the token it was given next to its log.
  step "the MC talks to GitHub", context do
    context = World.fake_cli(context, ["gh"])
    seen = Path.join(Path.dirname(context.cli.log), "gh-token")
    {name, _} = context.env_token

    context =
      World.cli_rules(context, [
        %{
          "args" => ["repo view", "acme/shop"],
          "run" => ~s(printf %s "$#{name}" > '#{seen}'),
          "stdout" => %{
            "nameWithOwner" => "acme/shop",
            "url" => "https://github.com/acme/shop",
            "sshUrl" => "git@github.com:acme/shop.git"
          }
        }
      ])

    {reply, context} =
      World.call(context, "sourceControl.lookupRepository", %{
        "provider" => "github",
        "repository" => "acme/shop"
      })

    assert {:ok, %{"nameWithOwner" => "acme/shop"}} = reply
    Map.put(context, :token_seen, seen)
  end

  step "it uses {string}", %{args: [name]} = context do
    assert {^name, value} = context.env_token
    assert File.read!(context.token_seen) == value
    context
  end

  step "no Bitbucket credential is saved", context do
    for name <- @bitbucket_env, do: unset_env(name)
    {base, log} = HalC2.Test.FakeHttp.start(%{})
    Shared.put_env("HAL_C2_BITBUCKET_API_BASE_URL", base <> "/2.0")
    Map.put(context, :bitbucket_log, log)
  end

  step "no request is made to Bitbucket", context do
    assert HalC2.Test.FakeHttp.requests(context.bitbucket_log) == []
    context
  end

  # The account check's 3 seconds, shortened for the scenario; the step after the scan
  # checks the real default.
  step "Bitbucket has a saved token but its server never answers", context do
    for name <- @bitbucket_env, do: unset_env(name)

    never = fn conn ->
      receive do
        :never -> conn
      end
    end

    {base, log} = HalC2.Test.FakeHttp.start(%{"/2.0/user" => never})
    Shared.put_env("HAL_C2_BITBUCKET_API_BASE_URL", base <> "/2.0")
    Shared.put_env("HAL_C2_BITBUCKET_ACCESS_TOKEN", "bitbucket-test-token")
    World.put_app_env(:bitbucket_probe_timeout, 300)
    Map.put(context, :bitbucket_log, log)
  end

  step "the scan finishes within {int} seconds", %{args: [seconds]} = context do
    assert context.discovery_took < seconds * 1000
    context
  end

  step "Bitbucket's sign-in is shown as unknown after {int} seconds",
       %{args: [seconds]} = context do
    assert [%{"path" => "/2.0/user"}] = HalC2.Test.FakeHttp.requests(context.bitbucket_log)
    auth = discovered(context, "Bitbucket")["auth"]
    assert auth["status"] == "unknown"
    assert %{"value" => "Bitbucket access token is configured."} = auth["detail"]
    assert context.discovery_took >= 300
    Application.delete_env(:hal_c2, :bitbucket_probe_timeout)
    assert HalC2.SourceControl.bitbucket_probe_timeout() == seconds * 1000
    context
  end

  step "the other tools are listed as usual", context do
    for label <- ["Git", "Jujutsu", "GitHub", "GitLab", "Forgejo / Gitea", "Azure DevOps"],
        do: assert(discovered(context, label)["status"])

    context
  end

  step "Bitbucket is shown as not signed in", context do
    assert discovered(context, "Bitbucket")["auth"]["status"] == "unauthenticated"
    context
  end

  # --- a tool built for another processor --------------------------------------------------

  defp intel_only(context, exe) do
    path = Path.join([Mc.tmp_dir(context.mc, "intel-#{exe}"), "usr", "local", "bin", exe])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, @intel_only)
    File.chmod!(path, 0o755)
    World.put_app_env(:"#{exe}_command", path)
    path
  end

  step "the first {string} on the server's path is {string}, built only for Intel",
       %{args: [exe, _shown]} = context do
    Map.put(context, :intel_only, %{exe => intel_only(context, exe)})
  end

  step "the server is an Apple Silicon Mac that cannot run it", context do
    for {_exe, path} <- context.intel_only do
      {_, status} = System.cmd("/bin/sh", ["-c", ~s('#{path}' 2>/dev/null)])
      assert status != 0
    end

    context
  end

  step "GitHub is not available", context do
    refute discovered(context, "GitHub")["status"] == "available"
    context
  end

  defp assert_other_processor(item, path) do
    refute item["status"] == "available"
    assert item["installHint"] =~ path
    assert item["installHint"] =~ "built for another processor"
    assert item["installHint"] =~ "Remove it, or replace it"
  end

  step "its hint says {string} is built for another processor and should be removed or replaced",
       %{args: [_shown]} = context do
    assert_other_processor(discovered(context, "GitHub"), context.intel_only["gh"])
    context
  end

  step "the same holds for a {string} or {string} built for another processor",
       %{args: [git, jj]} = context do
    paths = %{git => intel_only(context, git), jj => intel_only(context, jj)}
    context = discover(context)
    assert_other_processor(discovered(context, "Git"), paths[git])
    assert_other_processor(discovered(context, "Jujutsu"), paths[jj])
    context
  end

  # --- coming back to the window -------------------------------------------------------------

  defp git(context, args), do: World.git!(context.cwd, args)

  # Someone else pushes to the remote.
  defp upstream_moves(context) do
    other = Mc.tmp_dir(context.mc, "other-#{System.unique_integer([:positive])}")
    World.git!(other, ["clone", "-q", context.bare, "."])

    World.git!(
      other,
      ~w(-c user.email=o@example.com -c user.name=O commit -q --allow-empty -m remote)
    )

    World.git!(other, ~w(push -q origin HEAD:main))
    context
  end

  defp lease(context, in_front?) do
    HalC2.BackgroundPolicy.report_client_activity("session", self(), %{
      "clientId" => "client-1",
      "clientKind" => "desktop",
      "visible" => true,
      "focused" => in_front?,
      "scopes" => [%{"type" => "vcs-status", "cwd" => context.cwd}]
    })

    # Leases are cast; a call behind it sees the lease in place, and the watcher has
    # handled whatever the lease sent it once a call to it returns.
    assert HalC2.BackgroundPolicy.snapshot()["activeForegroundLeaseCount"] ==
             if(in_front?, do: 1, else: 0)

    [{watcher, _}] = Registry.lookup(HalC2.Vcs.Registry, context.cwd)
    _ = :sys.get_state(watcher)
    context
  end

  # The default branch fell one behind at the last fetch, and the remote moved on since.
  # The client looked away while a stray file made the checkout dirty, and the file has
  # gone: the status the client last saw is stale.
  step "the default branch is clean and was behind its remote when last fetched", context do
    context = Shared.thread_in_git_project(context, "shop")

    id = World.project(context, "shop").id

    World.put_settings(context, %{
      "projectSettingsOverrides" => %{id => %{"defaultAutoPull" => true}}
    })

    context = upstream_moves(context)
    git(context, ~w(fetch -q origin))
    stray = Path.join(context.cwd, "stray.txt")
    File.write!(stray, "scratch\n")

    context = World.watch_vcs(context, context.cwd)
    assert context.vcs.local["hasWorkingTreeChanges"] == true
    context = lease(context, false)
    File.rm!(stray)
    context = upstream_moves(context)

    Map.merge(context, %{
      head_before: git(context, ~w(rev-parse HEAD)),
      tracking_before: git(context, ~w(rev-parse origin/main))
    })
  end

  step("the user comes back to the window", context, do: lease(context, true))

  step "Git does not fetch and the branch is not pulled", context do
    assert git(context, ~w(rev-parse origin/main)) == context.tracking_before
    assert git(context, ~w(rev-parse HEAD)) == context.head_before
    context
  end

  step "the branch's local status still refreshes", context do
    {event, context} =
      World.await_vcs(context, &(&1["_tag"] == "localUpdated"))

    assert event["local"]["hasWorkingTreeChanges"] == false
    context
  end

  # --- a tool that is there but cannot be used ----------------------------------------------

  # A fake tool standing in for `exe`: `body` is its shell script.
  defp fake_tool(context, exe, body) do
    path = Path.join(Mc.tmp_dir(context.mc, "tool-#{exe}"), exe)
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
    World.put_app_env(:"#{exe}_command", path)
    path
  end

  # Long enough for a real `git --version` on a busy machine, short enough for a scenario.
  defp hung_tool(context, exe) do
    World.put_app_env(:source_control_probe_timeout, 2_000)
    fake_tool(context, exe, "exec sleep 60\n")
  end

  # What a broken tool says can name a token from its config file.
  defp broken_tool(context, exe),
    do: fake_tool(context, exe, "echo 'bad config: token=glpat-s3cret' >&2\nexit 3\n")

  defp assert_probe_failure(item, path, what) do
    assert item["status"] == "missing"
    assert item["installHint"] =~ "`#{path} "
    assert item["installHint"] =~ what
    refute item["installHint"] =~ "Install"
    assert %{"value" => _} = item["detail"]
    refute inspect(item) =~ "s3cret"
  end

  step ~r/^(?<cli>gh|fj) is on the MC's PATH but its version probe (?<failure>.+)$/,
       %{args: [cli, failure]} = context do
    {path, what} =
      case failure do
        "exits with a non-zero status" -> {broken_tool(context, cli), "exited with status 3"}
        "times out" <> _ -> {hung_tool(context, cli), "timed out after 2000 ms"}
      end

    Map.put(context, :probe_failure, {path, what})
  end

  step ~r/^(?<host>GitHub|Forgejo \/ Gitea) reports the probe failure and the resolved executable path instead of showing install instructions$/,
       %{args: [host]} = context do
    {path, what} = context.probe_failure
    item = discovered(context, host)
    assert_probe_failure(item, path, what)
    assert item["auth"]["status"] == "unknown"
    context
  end

  step "Git or Jujutsu is on PATH but its version probe exits non-zero or times out", context do
    Map.put(context, :vcs_failures, %{
      "Git" => {broken_tool(context, "git"), "exited with status 3"},
      "Jujutsu" => {hung_tool(context, "jj"), "timed out after 2000 ms"}
    })
  end

  step("the MC discovers available source-control tools", context, do: discover(context))

  step "the status reports the probe failure without advising the user to install Git or Jujutsu",
       context do
    for {label, {path, what}} <- context.vcs_failures,
        do: assert_probe_failure(discovered(context, label), path, what)

    context
  end

  # --- a tool installed since the MC started -------------------------------------------------

  # The tool goes by a name only the scenario's folder has, so the machine's own is not found.
  step "{string} was not on PATH when the MC started", %{args: [exe]} = context do
    name = "hal-c2-test-#{exe}-#{System.unique_integer([:positive])}"
    World.put_app_env(:"#{exe}_command", name)
    Mc.ensure(HalC2.LoginShell.Refresh)
    context = discover(context)
    assert discovered(context, "GitHub")["status"] == "missing"
    Map.put(context, :installed_tool, name)
  end

  step "the user installs {string} into a directory on their login shell PATH",
       %{args: [_exe]} = context do
    dir = Mc.tmp_dir(context.mc, "login-bin")
    tool = Path.join(dir, context.installed_tool)
    File.write!(tool, "#!/bin/sh\necho 'gh version 2.80.0'\n")
    File.chmod!(tool, 0o755)

    # A login shell whose profile adds the folder: it runs what the MC asks it to.
    shell = Path.join(Mc.tmp_dir(context.mc, "login-shell"), "sh")
    File.write!(shell, "#!/bin/sh\nPATH=#{sh(dir)}:$PATH\nexport PATH\nexec /bin/sh -c \"$2\"\n")
    File.chmod!(shell, 0o755)

    Shared.put_env("SHELL", shell)
    Shared.put_env("PATH", System.get_env("PATH"))
    World.put_app_env(:login_shell, true)
    Map.put(context, :login_dir, dir)
  end

  step("the user triggers Rescan in Source Control settings", context, do: discover(context))

  step "the MC refreshes the login shell PATH and detects {string}",
       %{args: [_exe]} = context do
    assert context.login_dir in String.split(System.get_env("PATH"), ":")
    assert discovered(context, "GitHub")["status"] == "available"
    context
  end

  # --- signed in somewhere else -------------------------------------------------------------

  # Since 1.79 `glab auth status` checks its default host alone; `--all` exits non-zero
  # when any host fails.
  step "glab's default host is signed out", context do
    fake_tool(context, "glab", """
    case "$*" in
      --version) echo 'glab 1.80.0' ;;
      "auth status") echo 'x gitlab.com: not logged in' >&2; exit 1 ;;
      "auth status --all")
        echo 'x gitlab.com: not logged in' >&2
        echo '  Logged in to gitlab.example.com as tanya (/home/tanya/config.yml)' >&2
        echo '  Git operations use https protocol.' >&2
        echo '  API calls are made over https protocol.' >&2
        exit 1 ;;
    esac
    """)

    context
  end

  step("another host glab knows is signed in", context, do: context)

  step "GitLab is authenticated", context do
    auth = discovered(context, "GitLab")["auth"]
    assert auth["status"] == "authenticated"
    assert auth["account"] == %{"_tag" => "Some", "value" => "tanya"}
    assert auth["host"] == %{"_tag" => "Some", "value" => "gitlab.example.com"}
    context
  end

  # What the clients offer both on: the tool there and signed in.
  step "GitLab publish and add project are available", context do
    item = discovered(context, "GitLab")
    assert {item["status"], item["auth"]["status"]} == {"available", "authenticated"}
    context
  end

  # --- an HTTP-only Forgejo host -------------------------------------------------------------

  step "{string} is logged in to an HTTP-only Forgejo host and probing it fails with a TLS or transport error",
       %{args: [exe]} = context do
    keys = Path.join(Mc.tmp_dir(context.mc, "fj-keys"), "keys.json")

    File.write!(
      keys,
      JSON.encode!(%{
        "hosts" => %{"forge.local:3000" => %{"type" => "Application", "token" => "t"}},
        "aliases" => %{}
      })
    )

    World.put_app_env(:fj_keys_paths, [keys])

    fake_tool(context, exe, """
    case "$*" in
      version) echo 'fj v0.6.0' ;;
      *) echo 'Error: error sending request for url (https://forge.local:3000/api/v1/user)' >&2; exit 1 ;;
    esac
    """)

    context
  end

  step("the MC scans Forgejo status", context, do: discover(context))

  step "the Forgejo tool status is reported as unknown rather than unauthenticated", context do
    item = discovered(context, "Forgejo / Gitea")
    assert item["executable"] == "fj"
    assert item["auth"]["status"] == "unknown"
    assert %{"value" => "Could not reach " <> _} = item["auth"]["detail"]
    context
  end
end
