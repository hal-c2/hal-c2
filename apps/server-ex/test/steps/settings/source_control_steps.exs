defmodule HalC2.Steps.Settings.SourceControl do
  @moduledoc """
  The Source Control settings panel's MC half: the tools `server.discoverSourceControl`
  reports, the credentials the MC talks to hosts with (the fake `gh` and a loopback
  `HalC2.Test.FakeHttp` Bitbucket, never the network), and what a client coming back
  to its window does to a checkout's status (`HalC2.BackgroundPolicy`).
  """
  use Cucumber.StepDefinition

  import ExUnit.Assertions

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
end
