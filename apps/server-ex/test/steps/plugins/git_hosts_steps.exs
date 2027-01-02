defmodule HalC2.Steps.Plugins.GitHosts do
  @moduledoc """
  Steps for `features/plugins/git-hosts.feature`: the real `plugins/github`
  and `plugins/forgejo` packages shipped as bundled (copied from the
  checkout into the bundled directory `HalC2.Steps.Plugins.BundledPackages`
  uses), and the gate `HalC2.PullRequests.host_plugin_on?/1` follows. The threads
  linked to a pull request, and its news, are
  `HalC2.Steps.Orchestration.PullRequestWakes`'s.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.Mc.World

  @checkout Path.expand("../../../../../plugins", __DIR__)

  step "the MC ships the real bundled package {string}", %{args: [id]} = context do
    context |> ship([id]) |> Map.put(:plugin, id)
  end

  step "{string} is listed as bundled and running", %{args: [id]} = context do
    assert %{"source" => "bundled", "bundled" => true, "status" => "running"} =
             Fixtures.entry(id)

    context
  end

  step "pull requests on {string} are gated off", %{args: [kind]} = context do
    refute HalC2.PullRequests.host_plugin_on?(kind)
    context
  end

  step "pull requests on {string} are gated on", %{args: [kind]} = context do
    assert HalC2.PullRequests.host_plugin_on?(kind)
    context
  end

  step ~r/^the user turns the "(?<id>[^"]+)" plugin off$/, %{args: [id]} = context do
    {_, context} = World.call!(context, "plugins.disable", %{"id" => id})
    assert %{"status" => "disabled"} = Fixtures.entry(id)
    context
  end

  step ~r/^the user turns the "(?<id>[^"]+)" plugin on$/, %{args: [id]} = context do
    accepted = Enum.map(Fixtures.entry(id)["permissions"], & &1["id"])

    {_, context} =
      World.call!(context, "plugins.enable", %{"id" => id, "acceptPermissions" => accepted})

    assert %{"status" => "running"} = Fixtures.entry(id)
    context
  end

  # --- browsing the host --------------------------------------------------------------

  step "the project's pull requests cannot be browsed", context do
    {%{"entries" => [], "providers" => [provider]}, context} = browse(context)
    assert %{"kind" => "github", "configured" => false, "detail" => detail} = provider
    assert detail =~ "The github plugin is off."
    context
  end

  step "the project's pull requests can be browsed again", context do
    {%{"entries" => entries, "providers" => providers}, context} = browse(context)
    assert [%{"number" => 42}] = entries
    assert Enum.all?(providers, &(&1["configured"] != false)), inspect(providers)
    context
  end

  defp browse(context), do: World.call!(context, "pullRequests.list", %{"state" => "open"})

  # --- opening a pull request ---------------------------------------------------------

  step ~r/^the user runs "(?<action>Create PR|Commit, push & PR)" on a branch with a change$/,
       %{args: [action]} = context do
    cwd = context.cwd
    World.git!(cwd, ~w(checkout -q -b feature/tax))
    World.commit!(cwd, %{"tax.txt" => "1\n"}, "Add the tax")
    File.write!(Path.join(cwd, "rate.txt"), "2\n")
    asked = Shared.host_calls(context)
    published = World.git!(cwd, ~w(ls-remote origin))
    kind = if action == "Create PR", do: "create_pr", else: "commit_push_pr"
    {events, context} = World.git_action(context, cwd, kind, %{"commitMessage" => "Add the rate"})
    Map.merge(context, %{pr_events: events, asked: asked, published: published})
  end

  step "no pull request is created, and the user is told to turn the {string} plugin on",
       %{args: [id]} = context do
    assert [%{"kind" => "action_failed", "message" => message}] = context.pr_events

    assert message ==
             "The #{id} plugin is off, so a pull request cannot be created. Turn it on in Settings › Plugins."

    context
  end

  step "nothing was committed, pushed or asked of the host", context do
    assert World.git!(context.cwd, ~w(log -1 --format=%s)) == "Add the tax"
    assert World.git!(context.cwd, ~w(ls-remote origin)) == context.published
    assert Shared.host_calls(context) == context.asked
    context
  end

  # --- local git ----------------------------------------------------------------------

  # Each asked of the MC as a client asks it, in the project's own checkout.
  step "the project's git status, branches, worktrees, checkpoints and commits still work",
       context do
    for id <- ["github", "forgejo"], do: refute(HalC2.PullRequests.host_plugin_on?(id))
    cwd = context.cwd

    # The turn's file is what the status shows, the checkpoint holds and the commit takes.
    run = World.finish_turn(context, "t1", "write kept.txt")
    assert run["status"] == "completed", inspect(run)

    assert %{"status" => "ready", "files" => files} =
             World.state(context, "t1").entities["checkpoint"][run["checkpointId"]]

    assert "kept.txt" in Enum.map(files, & &1["path"])

    {status, context} = World.call!(context, "vcs.refreshStatus", %{"cwd" => cwd})
    assert %{"isRepo" => true, "refName" => "main", "hasWorkingTreeChanges" => true} = status

    {_, context} = World.call!(context, "vcs.createRef", %{"cwd" => cwd, "refName" => "side"})
    {%{"refs" => refs}, context} = World.call!(context, "vcs.listRefs", %{"cwd" => cwd})
    assert MapSet.subset?(MapSet.new(["main", "side"]), MapSet.new(refs, & &1["name"]))

    {%{"worktree" => %{"path" => path}}, context} =
      World.call!(context, "vcs.createWorktree", %{
        "cwd" => cwd,
        "refName" => "main",
        "newRefName" => "apart"
      })

    assert World.git!(path, ~w(branch --show-current)) == "apart"
    {_, context} = World.call!(context, "vcs.removeWorktree", %{"cwd" => cwd, "path" => path})
    refute File.dir?(path)

    {events, context} =
      World.git_action(context, cwd, "commit", %{"commitMessage" => "Keep it"})

    assert %{"kind" => "action_finished"} = List.last(events)
    assert World.git!(cwd, ~w(log -1 --format=%s)) == "Keep it"
    assert World.git!(cwd, ~w(show --name-only --format= HEAD)) =~ "kept.txt"
    context
  end

  # --- shipping the packages ---------------------------------------------------------

  @doc """
  The project "shop" on GitHub as `acme/shop` (`Shared.thread_in_git_project/2`), whose
  open pull request 42 the fake `gh` lists, on an MC that ships both real host packages
  and runs its turns on the fake Codex.
  """
  def github_project(context) do
    context = context |> World.providers() |> ship(["github", "forgejo"])
    for id <- ["github", "forgejo"], do: assert(HalC2.PullRequests.host_plugin_on?(id))

    context
    |> Shared.thread_in_git_project("shop")
    |> World.cli_rules(%{
      "args" => ["api graphql"],
      "stdin" => ["PullRequestList"],
      "pulls" => [Shared.gh_pr("acme/shop", 42)]
    })
  end

  @doc """
  Ships the checkout's packages `ids` as bundled and starts the plugin host, with the
  built-in Codex plugin once `World.providers/1` gave the scenario its fake.
  """
  def ship(context, ids) do
    root = Path.join(context.mc.home, "bundled")

    if context[:bundled_env] != true do
      saved =
        Map.new([:bundled_packages, :bundled_packages_dir, :bundled_plugins], fn key ->
          {key, Application.fetch_env(:hal_c2, key)}
        end)

      ExUnit.Callbacks.on_exit(fn ->
        for {key, value} <- saved do
          case value do
            {:ok, value} -> Application.put_env(:hal_c2, key, value)
            :error -> Application.delete_env(:hal_c2, key)
          end
        end
      end)

      codex = if Application.get_env(:hal_c2, :codex_command), do: [HalC2.Plugins.Bundled.Codex]
      Application.put_env(:hal_c2, :bundled_plugins, codex || [])
      Application.put_env(:hal_c2, :bundled_packages_dir, root)
    end

    packages = Enum.uniq((Application.get_env(:hal_c2, :bundled_packages) || []) ++ ids)
    Application.put_env(:hal_c2, :bundled_packages, packages)

    File.mkdir_p!(root)
    for id <- ids, do: File.cp_r!(Path.join(@checkout, id), Path.join(root, id))
    context |> Fixtures.ensure() |> Map.put(:bundled_env, true)
  end
end
