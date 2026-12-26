defmodule HalC2.Steps.SourceControl.Maintenance do
  @moduledoc """
  Steps for `features/source-control/maintenance.feature`, run against the real
  package in the repository's `plugins/maintenance`, copied into the MC's plugins
  directory as a user would install it.

  The repository is the fake GitHub's (`World.github_remote/3`): pushes land in a
  bare repository, and `gh` answers from rules. Every run's prompt carries "answer
  from gate", so the fake Codex holds its turn open until the scenario writes the
  gate file (`end_turns/1`); what the agent would do in its worktree, the scenario
  commits itself. The plugin's `maintenance` topic is watched from the start;
  `await_run/2` waits on it for what changes outside a call. Agents call the
  plugin's tool through the MC's MCP endpoint as a thread's agent would.
  """
  use Cucumber.StepDefinition

  # The plugin installs when a scenario enables it, so its modules are not compiled yet.
  @compile {:no_warn_undefined, HalC2Plugins.Maintenance}
  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Flows
  alias HalC2.Steps.Plugins.Fixtures
  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @id "maintenance"
  @flow_id "plugin:maintenance:maintenance"
  @package Path.expand("../../../../../plugins/maintenance", __DIR__)
  @gate " answer from gate"
  @manifest @package |> Path.join("plugin.json") |> File.read!() |> JSON.decode!()
  @defaults Map.new(@manifest["settings"], &{&1["key"], &1["default"]})
  @pr_url "https://github.com/acme/api/pull/43"
  @flow_ended ~w(completed failed cancelled)

  # --- background ------------------------------------------------------------------------

  step "an MC running the maintenance plugin", context do
    dir = Path.join([context.mc.home, "plugins", @id])
    File.mkdir_p!(Path.dirname(dir))
    File.cp_r!(@package, dir)

    context =
      context
      |> World.agents()
      |> Fixtures.ensure()
      |> Fixtures.rescan()

    World.worktree_services()
    Mc.ensure(HalC2.Mcp)
    accepted = Enum.map(Fixtures.entry(@id)["permissions"], & &1["id"])

    {_, context} =
      World.call!(context, "plugins.enable", %{"id" => @id, "acceptPermissions" => accepted})

    assert %{"status" => "running"} = Fixtures.entry(@id)

    context
    |> Map.put(:watched, nil)
    |> save(settings())
    |> watch()
  end

  step "{string} maintains {string}", %{args: [@id, repository]} = context do
    context
    |> World.cli_rules([%{"args" => ["pr create"], "stdout" => @pr_url <> "\n"}])
    |> save(%{"repositories" => [repository]})
    |> Map.put(:repository, repository)
  end

  step "{string} maintains {string} and {string} with concurrency {int}",
       %{args: [@id, first, second, concurrency]} = context do
    context
    |> World.cli_rules([%{"args" => ["pr create"], "stdout" => @pr_url <> "\n"}])
    |> save(%{"repositories" => [first, second], "concurrency" => concurrency})
    |> Map.put(:repository, first)
  end

  step "{string} runs in {string} mode", %{args: [@id, mode]} = context do
    save(context, %{"mode" => mode})
  end

  step "{string} fixes only security advisories", %{args: [@id]} = context do
    save(context, %{"securityOnly" => true})
  end

  step "{string} publishes {string}", %{args: [@id, publishing]} = context do
    save(context, %{"publishing" => publishing})
  end

  step "{string} has the instructions {string} for {string}",
       %{args: [@id, text, repository]} = context do
    save(context, %{"instructions" => %{repository => text}})
  end

  step "{string} runs every day at {string}", %{args: [@id, time]} = context do
    save(context, %{"schedule" => "daily", "time" => time})
  end

  step "{string} runs every {string} at {string}", %{args: [@id, weekday, time]} = context do
    save(context, %{"schedule" => "weekly", "weekday" => weekday, "time" => time})
  end

  step "{string} runs only when asked", %{args: [@id]} = context do
    save(context, %{"schedule" => "manual"})
  end

  step "{string} has its own maintain skill in {string}", %{args: [project, dir]} = context do
    root = World.project(context, project).root
    File.mkdir_p!(Path.join(root, dir))
    File.write!(Path.join([root, dir, "SKILL.md"]), "---\nname: maintain\n---\n")
    context
  end

  step "{string} has an open pull request from {string}",
       %{args: [repository, branch]} = context do
    # The MC lists pull requests through GitHub's GraphQL (`HalC2.PullRequests.list/1`),
    # ahead of the empty listing the project's fake GitHub answers with.
    World.cli_rules(context, [
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestList"],
        "repository" => repository,
        "pulls" => [Shared.gh_pr(repository, 12, %{"headRefName" => branch})]
      }
    ])
  end

  # --- starting --------------------------------------------------------------------------

  step "the user runs maintenance on {string} now", %{args: [repository]} = context do
    {reply, context} = plugin(context, "run", %{"repository" => repository})
    context = Map.put(context, :reply, reply)

    case reply do
      {:ok, %{"status" => "running", "threadId" => thread} = run} ->
        World.await_row(thread, & &1, 10_000)

        context
        |> then(&if(&1[:run], do: Map.put_new(&1, :first_run, &1.run), else: &1))
        |> Map.merge(%{run: run, thread: thread})

      _ ->
        context
    end
  end

  step "the user can run maintenance on {string} again", %{args: [repository]} = context do
    {reply, context} = plugin(context, "run", %{"repository" => repository})
    assert {:ok, %{"status" => "running"}} = reply
    context
  end

  step "a maintenance run on {string}", %{args: [repository]} = context do
    start!(context, repository)
  end

  step "a maintenance run on {string} waiting with a commit", %{args: [repository]} = context do
    context = context |> start!(repository) |> commit!("chore(deps): bump lodash to 4.17.21")
    context |> report!(full_report(context)) |> await_status("waiting")
  end

  step "a maintenance run on {string} kept with a commit", %{args: [repository]} = context do
    context = context |> start!(repository) |> commit!("chore(deps): bump lodash to 4.17.21")
    context |> report!(full_report(context)) |> await_status("kept")
  end

  step "a maintenance run on {string} that is done", %{args: [repository]} = context do
    context = start!(context, repository)

    context
    |> report!(empty_report(context))
    |> await_status("done")
    |> Map.put(:first_run, context.run)
  end

  step "a maintenance run is running in a thread of the configured agent", context do
    run = run!(context)
    assert run["status"] == "running"

    assert %{"instanceId" => "codex", "model" => "fake/one"} =
             thread(context.thread)["modelSelection"]

    context
  end

  step "its thread works in a new worktree of {string} on a branch {string} from {string}",
       %{args: [project, branch, base]} = context do
    branch = String.replace(branch, "<today>", today())
    path = await_worktree(context.thread)
    assert path != World.project(context, project).root
    assert World.git!(path, ~w(branch --show-current)) == branch
    assert %{"branch" => ^branch, "base" => ^base} = run!(context)
    context
  end

  step "its thread works in the checkout of {string}", %{args: [project]} = context do
    _ = prompt(context.thread)
    assert thread(context.thread)["worktreePath"] in [nil, World.project(context, project).root]
    assert run!(context)["branch"] == nil
    context
  end

  step "its prompt names the maintain skill shipped with the plugin", context do
    [path] = Regex.run(~r{/\S+/skill/SKILL\.md}, prompt(context.thread))
    assert File.read!(path) =~ "name: maintain"
    context
  end

  step "its prompt names the maintain skill in {string}", %{args: [dir]} = context do
    assert prompt(context.thread) =~ "#{dir}/SKILL.md (this repository's own)"
    context
  end

  step "its prompt keeps it off {string}, one commit per category behind the gates, with major bumps deferred",
       %{args: [base]} = context do
    text = prompt(context.thread)
    assert text =~ "Never commit to, merge into or push #{base}"
    assert text =~ "Do not push at all"
    assert text =~ "one commit per category"
    assert text =~ "the repository's own gates pass"
    assert text =~ "Always defer major version bumps"
    assert text =~ "even when nothing changed"
    context
  end

  step "its prompt tells it to change nothing", context do
    assert prompt(context.thread) =~ "This is a report run: change nothing."
    refute prompt(context.thread) =~ "one commit per category"
    context
  end

  step "the run covers only {string}", %{args: [category]} = context do
    assert run!(context)["categories"] == [category]
    assert run!(context)["securityOnly"] == true
    context
  end

  step "its prompt asks for the smallest upgrade that resolves each advisory", context do
    assert prompt(context.thread) =~ "the smallest upgrade that resolves it"
    context
  end

  step "its prompt includes {string}", %{args: [text]} = context do
    assert prompt(context.thread) =~ text
    context
  end

  step "the run is skipped, naming that pull request", context do
    assert {:ok, %{"status" => "skipped"} = run} = context.reply
    assert run["prUrl"] =~ "/pull/12"
    assert run["error"] =~ "still open"
    context
  end

  step "a scheduled maintenance run on {string} is skipped, naming that pull request",
       %{args: [repository]} = context do
    {run, context} =
      await_topic(context, fn value ->
        Enum.find(
          value["runs"],
          &(&1["repository"] == repository and &1["trigger"] == "scheduled" and
              &1["status"] == "skipped")
        )
      end)

    assert run["prUrl"] =~ "/pull/12"
    assert run["error"] =~ "still open"
    context
  end

  step "no maintenance thread starts", context do
    runs = snapshot!(context)["runs"]
    refute Enum.any?(runs, &(&1["status"] == "running")), inspect(runs)
    context
  end

  step "the run is refused, told {string}", %{args: [message]} = context do
    assert {:error, _, _} = context.reply
    assert inspect(context.reply) =~ message
    context
  end

  # --- reporting -------------------------------------------------------------------------

  step "its agent committed {string} on its branch", %{args: [message]} = context do
    commit!(context, message)
  end

  step "its agent reports the commit, a deferred major bump and a passing gate", context do
    report!(context, full_report(context))
  end

  step "its agent reports nothing applied in every category", context do
    report!(context, empty_report(context))
  end

  step "its agent reports a commit", context do
    report = full_report(Map.put(context, :sha, "abc1234"))
    Map.put(context, :tool_result, tool(context, report))
  end

  step "its agent reports only {string}", %{args: [category]} = context do
    report = %{
      "summary" => "Only deps.",
      "categories" => [%{"category" => category}],
      "gate" => %{"command" => "npm test", "result" => "passed"}
    }

    Map.put(context, :tool_result, tool(context, report))
  end

  step "its agent reports a finding quoting the token {string}", %{args: [token]} = context do
    report =
      put_in(
        empty_report(context),
        ["categories", Access.at(0), "findings"],
        ["The CI log printed GITHUB_TOKEN #{token} in a failing step."]
      )

    report!(context, report)
  end

  step "its agent's turn ends without reporting", context do
    end_turns(context)
  end

  # As the host hands the plugin a turn that failed at a usage limit
  # (`HalC2.Plugins.turn_finished/3`), in this process so its handling is over on return.
  step "its agent's turn stops at a usage limit", context do
    HalC2Plugins.Maintenance.handle_event(
      %{
        "type" => "turn.finished",
        "threadId" => context.thread,
        "status" => "error",
        "errorClass" => "usage_limit",
        "error" => "You've hit your usage limit.",
        "resetAt" => System.system_time(:millisecond) + 3_600_000
      },
      %{id: @id}
    )

    context
  end

  step "its thread is left unsettled for the MC to resume", context do
    refute thread(context.thread)["settledOverride"] == "settled"
    context
  end

  step "the first run's agent reports nothing applied in every category", context do
    first = context.first_run

    context
    |> Map.merge(%{run: first, thread: first["threadId"]})
    |> then(&Map.put(&1, :tool_result, tool(&1, empty_report(&1))))
  end

  step "the run waits for the user to open its pull request", context do
    await_status(context, "waiting")
  end

  step "the run is done", context do
    await_status(context, "done")
  end

  step "the run is kept in HAL-C2", context do
    await_status(context, "kept")
  end

  step "the maintenance run is cancelled", context do
    await_status(context, "cancelled")
  end

  step "the maintenance run is still running", context do
    assert run!(context)["status"] == "running"
    context
  end

  step "nothing was pushed", context do
    assert World.cli_calls(context, "pr create") == []
    assert remote_branches(context) == []
    context
  end

  step "its report keeps the deferred bump with its command", context do
    deps = Enum.find(run!(context)["report"]["categories"], &(&1["category"] == "deps"))
    assert [%{"command" => "npm install react@19"}] = deps["deferred"]
    assert [%{"title" => "chore(deps): bump lodash to 4.17.21"}] = deps["applied"]
    context
  end

  step "the maintenance agent is told {string}", %{args: [message]} = context do
    assert context.tool_result["isError"] == true
    assert inspect(context.tool_result) =~ message
    context
  end

  step "the maintenance agent is told the pull request is open", context do
    assert context.tool_result["status"] == "published"
    assert context.tool_result["next"] =~ "The pull request is open: #{@pr_url}"
    context
  end

  step "the report says {string} where the token was", %{args: [marker]} = context do
    {run, context} = await_run(context, &(&1["report"] != nil))
    text = inspect(run["report"])
    assert text =~ marker
    refute text =~ "ghp_"
    context
  end

  step "the maintenance run failed, saying it finished without reporting", context do
    {run, context} = await_run(context, &(&1["status"] == "failed"))
    assert run["error"] =~ "finished without reporting"
    # Its turn is over, so the gate closes again for the turns that follow.
    File.rm!(Path.join([context.mc.home, "gate", "answer"]))
    context
  end

  # --- publishing ------------------------------------------------------------------------

  step "GitHub refuses to open the maintenance pull request", context do
    World.cli_rules(context, [
      %{
        "args" => ["pr create"],
        "exit" => 1,
        "stderr" => "pull request create failed: GraphQL: Resource not accessible\n"
      }
    ])
  end

  step "the user opens its pull request", context do
    {reply, context} = plugin(context, "publish", %{"runId" => context.run["id"]})
    Map.merge(context, %{reply: reply, publish_reply: reply})
  end

  step "its branch is pushed to {string}", %{args: [_repository]} = context do
    assert remote_branches(context) == [run!(context)["branch"]]

    # As `git push -u` leaves it, for a later push from the worktree.
    assert World.git!(await_worktree(context.thread), ~w(rev-parse --abbrev-ref @{upstream})) ==
             "origin/#{run!(context)["branch"]}"

    context
  end

  step "a pull request is opened from its branch into {string} with the report as its body",
       %{args: [base]} = context do
    [call] = World.cli_calls(context, "pr create")
    branch = run!(context)["branch"]
    joined = Enum.join(call["args"], " ")
    assert joined =~ "--base #{base}"
    assert joined =~ "--head #{branch}"
    assert joined =~ "--repo #{context.repository}"
    assert call["stdin"] =~ "## Dependencies"
    assert call["stdin"] =~ "chore(deps): bump lodash to 4.17.21"
    assert call["stdin"] =~ "`npm install react@19`"
    assert call["stdin"] =~ "`npm test`: passed"
    context
  end

  step "the run is published with the pull request's address", context do
    # The user's publish answers once it is over, so one that failed says here why,
    # rather than as a frame that never comes.
    if reply = context[:publish_reply] do
      assert match?({:ok, %{"status" => "published"}}, reply),
             "opening the pull request answered #{inspect(reply)}; the run is #{inspect(run!(context))}"
    end

    {run, context} = await_run(context, &(&1["status"] == "published"))
    assert run["prUrl"] == @pr_url
    context
  end

  step "the run waits again, saying why it was refused", context do
    assert {:error, _, _} = context.reply
    {run, context} = await_run(context, &(&1["status"] == "waiting" and &1["publishError"]))
    assert run["publishError"] =~ "gh pr create failed"
    context
  end

  # --- uncommitted work ------------------------------------------------------------------

  step "its worktree has an uncommitted change to {string}", %{args: [file]} = context do
    path = await_worktree(context.thread)
    File.write!(Path.join(path, file), "{}\n", [:append])
    context
  end

  step "its worktree has {int} untracked files", %{args: [count]} = context do
    path = await_worktree(context.thread)
    for n <- 1..count, do: File.write!(Path.join(path, "note-#{n}.txt"), "note\n")
    context
  end

  step "its worktree has a changed submodule {string} that git is set to ignore",
       %{args: [name]} = context do
    path = await_worktree(context.thread)
    submodule = Path.join(path, name)
    File.mkdir_p!(submodule)
    World.git!(submodule, ~w(init -q))
    World.commit!(submodule, %{"a.txt" => "one\n"}, "one")
    World.git!(path, ["-c", "advice.addEmbeddedRepo=false", "add", name])
    World.git!(path, ["commit", "-q", "-m", "chore(deps): add #{name}"])
    World.commit!(submodule, %{"a.txt" => "two\n"}, "two")
    assert World.git!(path, ~w(status --porcelain)) =~ name
    World.git!(path, ~w(config diff.ignoreSubmodules all))
    assert World.git!(path, ~w(status --porcelain)) == ""
    context
  end

  step "its worktree has a folder {string} that git may not read", %{args: [name]} = context do
    folder = Path.join(await_worktree(context.thread), name)
    File.mkdir_p!(folder)
    File.write!(Path.join(folder, "output.txt"), "left here\n")
    File.chmod!(folder, 0o000)
    ExUnit.Callbacks.on_exit(fn -> File.chmod(folder, 0o700) end)
    assert {:error, :eacces} = File.ls(folder)
    context
  end

  step "its worktree has a file git ignores", context do
    path = await_worktree(context.thread)
    exclude = World.git!(path, ~w(rev-parse --path-format=absolute --git-path info/exclude))
    File.mkdir_p!(Path.dirname(exclude))
    File.write!(exclude, "gate.log\n", [:append])
    File.write!(Path.join(path, "gate.log"), "ok\n")
    context
  end

  step "the MC keeps its own files in its worktree", context do
    path = await_worktree(context.thread)
    home = Path.join(path, "mc-home")
    File.mkdir_p!(home)
    File.write!(Path.join(home, "access-token"), "secret\n")
    World.put_app_env(:home, home)
    assert World.git!(path, ~w(status --porcelain)) =~ "mc-home/"
    context
  end

  step "the MC keeps its own files in the submodule {string} of its worktree",
       %{args: [name]} = context do
    path = await_worktree(context.thread)
    submodule = Path.join(path, name)
    File.mkdir_p!(submodule)
    World.git!(submodule, ~w(init -q))
    World.commit!(submodule, %{"a.txt" => "one\n"}, "one")
    World.git!(path, ["-c", "advice.addEmbeddedRepo=false", "add", name])
    World.git!(path, ["commit", "-q", "-m", "chore(deps): add #{name}"])
    home = Path.join(submodule, "mc-home")
    File.mkdir_p!(home)
    File.write!(Path.join(home, "access-token"), "secret\n")
    World.put_app_env(:home, home)
    assert World.git!(path, ~w(status --porcelain)) =~ name
    context
  end

  # A merge whose tree is HEAD's, so only the merge itself says there is something
  # to commit.
  step "a merge with no changes against HEAD waits in its worktree", context do
    path = await_worktree(context.thread)
    branch = World.git!(path, ~w(branch --show-current))
    World.git!(path, ~w(checkout -q -b theirs))
    World.commit!(path, %{"theirs.txt" => "theirs\n"}, "theirs")
    World.git!(path, ["checkout", "-q", branch])
    World.git!(path, ~w(merge -q --no-commit --no-ff -s ours theirs))
    assert World.git!(path, ~w(status --porcelain)) == ""
    assert World.git!(path, ~w(rev-parse -q --verify MERGE_HEAD)) != ""
    context
  end

  step "git cannot read its worktree's index", context do
    path = await_worktree(context.thread)

    File.write!(
      World.git!(path, ~w(rev-parse --path-format=absolute --git-path index)),
      "not an index"
    )

    context
  end

  step "its agent commits what is uncommitted", context do
    path = await_worktree(context.thread)
    World.git!(path, ~w(add -A))
    World.git!(path, ["commit", "-q", "-m", "chore(deps): keep what was left"])
    assert World.git!(path, ~w(status --porcelain)) == ""
    context
  end

  # --- commits after the report ----------------------------------------------------------

  step "the commit its agent reported is amended", context do
    path = await_worktree(context.thread)
    World.git!(path, ["commit", "-q", "--amend", "-m", "chore(deps): reworded"])
    refute World.git!(path, ~w(rev-parse HEAD)) == context.sha
    context
  end

  # The git the plugin reads with commits on the branch as soon as it has listed the
  # commits after the reported one, so before the push.
  step "another commit lands on its branch once its description is made", context do
    path = await_worktree(context.thread)
    script = Path.join(context.mc.home, "git-committing")

    File.write!(script, """
    #!/bin/sh
    git "$@"
    code=$?
    case " $* " in
      *" log "*#{sh(context.sha)}..*)
        git -C #{sh(path)} commit -q --allow-empty -m "docs: landed late" >/dev/null 2>&1
        ;;
    esac
    exit $code
    """)

    File.chmod!(script, 0o755)
    prior = Application.get_env(:hal_c2, :git_command)
    Application.put_env(:hal_c2, :git_command, script)

    ExUnit.Callbacks.on_exit(fn ->
      if prior,
        do: Application.put_env(:hal_c2, :git_command, prior),
        else: Application.delete_env(:hal_c2, :git_command)
    end)

    Map.put(context, :lands_late, "docs: landed late")
  end

  step "its description says only {string} came after the report and its checks",
       %{args: [subject]} = context do
    path = await_worktree(context.thread)
    pushed = pushed_commit(context)

    # The commit that landed during the opening is on the branch, and was not pushed.
    if late = context[:lands_late],
      do: assert(World.git!(path, ~w(log -1 --format=%s)) == late)

    assert World.git!(path, ["log", "--format=%s", "#{context.sha}..#{pushed}"]) == subject
    short = World.git!(path, ["rev-parse", "--short", pushed])
    [note, report] = String.split(opened_body(context), "\n\nMaintenance of ", parts: 2)

    assert note ==
             "This commit came after the report below, and the report's checks did not cover it:" <>
               "\n\n- #{short} `#{subject}`"

    assert report =~ "`npm test`: passed"
    context
  end

  step "its description says its branch was rewritten after the report, naming no commit",
       context do
    [note, _report] = String.split(opened_body(context), "\n\nMaintenance of ", parts: 2)
    assert note =~ "was rewritten after the report below"
    refute note =~ "\n"
    refute note =~ "reworded"
    context
  end

  step "its description is the report and nothing else", context do
    body = opened_body(context)
    assert String.starts_with?(body, "Maintenance of #{context.repository}, ")
    assert String.ends_with?(body, "## Gate\n\n`npm test`: passed")
    refute body =~ "keep what was left"
    context
  end

  step "the run waits again, told {string}", %{args: [message]} = context do
    assert {:error, _, _} = context.reply
    assert inspect(context.reply) =~ message
    {run, context} = await_run(context, &(&1["status"] == "waiting" and &1["publishError"]))
    assert run["publishError"] =~ message
    context
  end

  step "the maintenance agent is told to commit and report again", context do
    assert context.tool_result["status"] == "waiting"

    assert context.tool_result["next"] =~
             "The worktree has uncommitted changes (package.json)."

    assert context.tool_result["next"] =~ "then call maintenance_report again"
    refute context.tool_result["next"] =~ "retry from the Maintenance page"
    context
  end

  # --- cancelling, dismissing, rerunning -------------------------------------------------

  step "the user cancels the run", context do
    {reply, context} = plugin(context, "cancel", %{"runId" => context.run["id"]})
    assert {:ok, %{"status" => "cancelled"}} = reply
    context
  end

  step "a report from its agent is refused", context do
    result = tool(context, empty_report(context))
    assert result["isError"] == true
    assert inspect(result) =~ "cancelled"
    context
  end

  step "the user dismisses the run", context do
    {reply, context} = plugin(context, "dismiss", %{"runId" => context.run["id"]})
    assert {:ok, %{"dismissed" => true}} = reply
    context
  end

  step "the run is no longer listed", context do
    refute Enum.any?(snapshot!(context)["runs"], &(&1["id"] == context.run["id"]))
    context
  end

  step "both runs are listed", context do
    ids = Enum.map(snapshot!(context)["runs"], & &1["id"])
    assert context.first_run["id"] in ids
    assert context.run["id"] in ids
    assert context.first_run["id"] != context.run["id"]
    context
  end

  # --- scheduling ------------------------------------------------------------------------

  # What a plugin that last handled a slot long ago left behind. A settings save queues
  # a plan that writes the file under the new schedule (slots under another one are
  # dropped); a call to the plugin returns after it. The plugin is then stopped, so no
  # later plan puts back the slot it handled.
  step "the MC last ran maintenance on {string} for a slot long ago",
       %{args: [repository]} = context do
    write_saved_slot(context, repository, "2020-01-06T06:00:00")
  end

  step "the MC last saved a UTC slot for {string}", %{args: [repository]} = context do
    write_saved_slot(context, repository, "2020-01-06T06:00:00Z")
  end

  step "the maintenance plugin is turned off", context do
    {_, context} = World.call!(context, "plugins.disable", %{"id" => @id})
    Map.put(context, :stopped, true)
  end

  step "the plugin starts again", context do
    {_, context} =
      if context[:stopped] do
        accepted = Enum.map(Fixtures.entry(@id)["permissions"], & &1["id"])
        World.call!(context, "plugins.enable", %{"id" => @id, "acceptPermissions" => accepted})
      else
        World.call!(context, "plugins.restart", %{"id" => @id})
      end

    Map.delete(context, :stopped)
  end

  step "a scheduled maintenance run starts on {string}", %{args: [repository]} = context do
    {run, context} =
      await_topic(context, fn value ->
        Enum.find(
          value["runs"],
          &(&1["trigger"] == "scheduled" and &1["repository"] == repository)
        )
      end)

    assert run["status"] == "running", inspect(run)
    World.await_row(run["threadId"], & &1, 10_000)
    Map.merge(context, %{run: run, thread: run["threadId"]})
  end

  step "no scheduled maintenance run has started on {string}",
       %{args: [repository]} = context do
    runs =
      Enum.filter(
        snapshot!(context)["runs"],
        &(&1["trigger"] == "scheduled" and &1["repository"] == repository)
      )

    assert runs == [], inspect(runs)
    context
  end

  step "{string} shows when its next run is", %{args: [repository]} = context do
    entry = Enum.find(snapshot!(context)["repositories"], &(&1["repository"] == repository))
    assert is_integer(entry["nextRunAt"])
    assert entry["nextRunAt"] > System.system_time(:millisecond)
    assert entry["project"] == "api"
    context
  end

  # --- shipped flow ----------------------------------------------------------------------

  step "the maintenance flow is loaded", context do
    ensure_flow!()
    context
  end

  step "the maintenance flow is on", context do
    ensure_flow!()

    {_, context} =
      World.call!(context, "flow.setEnabled", %{"flowId" => @flow_id, "enabled" => true})

    context
  end

  step "the maintenance flow is off with its schedule wired to run due maintenance", context do
    flow = Flows.get(@flow_id)
    assert flow["enabled"] == false

    assert %{"type" => "plugin", "pluginId" => @id, "flowId" => "maintenance"} =
             flow["owner"]

    state = HalC2.Streams.state(Flows.stream_id(@flow_id))
    nodes = StreamState.get(state, "flowNode")
    edges = StreamState.list(state, "flowEdge")
    assert nodes["schedule"]["type"] == "trigger.schedule"
    assert nodes["run"]["type"] == "maintenance.runDue"

    assert Enum.any?(edges, fn edge ->
             edge["from"]["nodeId"] == "schedule" and edge["from"]["port"] == "event" and
               edge["to"]["nodeId"] == "run" and edge["to"]["port"] == "event"
           end)

    context
  end

  step "the maintenance flow's schedule node is set to every day at {string}",
       %{args: [time]} = context do
    node =
      await_schedule_node(&(&1["config"]["timeOfDay"] == time and &1["config"]["weekdays"] == []))

    assert node["config"]["timeOfDay"] == time
    assert node["config"]["weekdays"] == []
    context
  end

  step "the maintenance flow's schedule node is set to {string} at {string}",
       %{args: [weekday, time]} = context do
    day = weekday_number(weekday)

    node =
      await_schedule_node(
        &(&1["config"]["timeOfDay"] == time and &1["config"]["weekdays"] == [day])
      )

    assert node["config"]["timeOfDay"] == time
    assert node["config"]["weekdays"] == [day]
    context
  end

  step "{string} is waiting for the next maintenance slot", %{args: [repository]} = context do
    # Wait for the initial settings-save plan to seed `slots` and sync the flow schedule.
    snapshot!(context)

    :sys.replace_state(HalC2Plugins.Maintenance, fn state ->
      %{state | slots: Map.put(state.slots, repository, "2020-01-06T06:00:00")}
    end)

    context
  end

  step "the maintenance flow's schedule comes due", context do
    task = await_scheduled_task()
    {:ok, next, _} = DateTime.from_iso8601(task["nextRunAt"])
    at = DateTime.add(next, 1)
    Application.put_env(:hal_c2, :scheduled_tasks_clock, fn -> at end)
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :scheduled_tasks_clock) end)
    send(HalC2.ScheduledTasks, :tick)
    context
  end

  step "the maintenance flow completes one scheduled run", context do
    [run] = await_flow_runs(1)
    assert %{"summary" => "On schedule", "key" => "schedule:" <> _} = run["trigger"]
    assert run["status"] == "completed"
    context
  end

  step "the user runs the maintenance flow now", context do
    {%{"runId" => run_id}, context} =
      World.call!(context, "flow.runNow", %{"flowId" => @flow_id})

    run = await_flow_run(run_id)
    assert run["status"] == "completed"
    context
  end

  step "no second scheduled maintenance run starts on {string}",
       %{args: [repository]} = context do
    runs =
      Enum.filter(
        snapshot!(context)["runs"],
        &(&1["trigger"] == "scheduled" and &1["repository"] == repository)
      )

    assert length(runs) == 1, inspect(runs)
    context
  end

  step "the user edits the maintenance flow's schedule node to {string} at {string}",
       %{args: [weekday, time]} = context do
    {_, context} =
      World.call!(context, "flow.node.update", %{
        "flowId" => @flow_id,
        "nodeId" => "schedule",
        "config" => %{"timeOfDay" => time, "weekdays" => [weekday_number(weekday)]}
      })

    context
  end

  step "the user edits the maintenance flow's schedule node to string weekday {string} at {string}",
       %{args: [weekday, time]} = context do
    {_, context} =
      World.call!(context, "flow.node.update", %{
        "flowId" => @flow_id,
        "nodeId" => "schedule",
        "config" => %{"timeOfDay" => time, "weekdays" => [weekday]}
      })

    context
  end

  step "the user edits the maintenance flow's schedule node to run every {int} minutes",
       %{args: [minutes]} = context do
    {_, context} =
      World.call!(context, "flow.node.update", %{
        "flowId" => @flow_id,
        "nodeId" => "schedule",
        "config" => %{"timeOfDay" => "", "weekdays" => [], "everyMinutes" => minutes}
      })

    {_, context} =
      await_topic(context, fn value ->
        match?(
          %{"schedule" => "custom", "node" => %{"everyMinutes" => ^minutes}},
          value["schedule"]
        )
      end)

    context
  end

  step "the user moves and relabels the maintenance flow's schedule node", context do
    {_, context} =
      World.call!(context, "flow.node.move", %{
        "flowId" => @flow_id,
        "moves" => [%{"nodeId" => "schedule", "position" => %{"x" => 140, "y" => 90}}]
      })

    {_, context} =
      World.call!(context, "flow.node.update", %{
        "flowId" => @flow_id,
        "nodeId" => "schedule",
        "label" => "Maintenance timer"
      })

    context
  end

  step "the user removes the maintenance flow's schedule node", context do
    {_, context} =
      World.call!(context, "flow.node.remove", %{
        "flowId" => @flow_id,
        "nodeIds" => ["schedule"]
      })

    context
  end

  step "maintenance's schedule reflects {string} at {string}",
       %{args: [weekday, time]} = context do
    {_, context} =
      await_topic(context, fn value ->
        value["schedule"] == %{"schedule" => "weekly", "weekday" => weekday, "time" => time}
      end)

    context
  end

  step "maintenance's schedule reflects every day at {string}", %{args: [time]} = context do
    {_, context} =
      await_topic(context, fn value ->
        match?(%{"schedule" => "daily", "time" => ^time}, value["schedule"])
      end)

    context
  end

  step "maintenance's schedule is manual", context do
    assert snapshot!(context)["schedule"]["schedule"] == "manual"
    context
  end

  step "maintenance's schedule is custom", context do
    assert %{"schedule" => "custom", "node" => %{"everyMinutes" => 60}} =
             snapshot!(context)["schedule"]

    context
  end

  # --- settings --------------------------------------------------------------------------

  step "the user opens the maintenance settings", context do
    {reply, context} = plugin(context, "settings", %{})
    assert {:ok, offered} = reply
    Map.put(context, :offered, offered)
  end

  step "the MC's agents are offered with their models to maintain", context do
    assert %{"name" => _, "models" => [%{"slug" => _} | _]} =
             Enum.find(context.offered["providers"], &(&1["instanceId"] == "codex"))

    assert context.offered["settings"]["provider"] == "codex"
    context
  end

  step "{string} is offered to maintain", %{args: [repository]} = context do
    assert repository in context.offered["repositories"]
    context
  end

  step "{string} is not offered to maintain", %{args: [repository]} = context do
    refute repository in context.offered["repositories"]
    context
  end

  step "{string} maintains {string}, which no project has as its remote",
       %{args: [@id, repository]} = context do
    save(context, %{"repositories" => [context.repository, repository]})
  end

  step "the page says {string} has no project with it as its remote",
       %{args: [repository]} = context do
    {repositories, context} =
      await_topic(context, fn value ->
        listed = value["repositories"]
        Enum.any?(listed, &(&1["repository"] == repository)) && listed
      end)

    assert %{"project" => nil} = Enum.find(repositories, &(&1["repository"] == repository))
    assert %{"project" => "api"} = Enum.find(repositories, &(&1["repository"] == "acme/api"))
    context
  end

  step "the user saves the maintenance settings with the repository {string}",
       %{args: [bad]} = context do
    save_refused(context, %{"repositories" => [bad]})
  end

  step "the user saves the maintenance settings with the time {string}",
       %{args: [time]} = context do
    save_refused(context, %{"schedule" => "daily", "time" => time})
  end

  step "the user saves the maintenance settings with the category {string}",
       %{args: [category]} = context do
    save_refused(context, %{"categories" => [category]})
  end

  step "the user saves the maintenance settings with the mode {string}",
       %{args: [mode]} = context do
    save_refused(context, %{"mode" => mode})
  end

  step "the user saves the maintenance settings with the publishing {string}",
       %{args: [publishing]} = context do
    save_refused(context, %{"publishing" => publishing})
  end

  step "the user saves the maintenance settings with an empty prompt", context do
    save_refused(context, %{"prompt" => "  "})
  end

  # --- helpers ---------------------------------------------------------------------------

  defp write_saved_slot(context, repository, stamp) do
    snapshot!(context)
    {_, context} = World.call!(context, "plugins.disable", %{"id" => @id})
    path = Path.join(HalC2.Plugins.Host.data_dir(@id), "state.json")
    saved = path |> File.read!() |> JSON.decode!()
    File.write!(path, JSON.encode!(put_in(saved, ["slots", repository], stamp)))
    Map.put(context, :stopped, true)
  end

  defp ensure_flow! do
    Mc.ensure(HalC2.ScheduledTasks)
    Mc.ensure(HalC2.Flows.Supervisor)

    World.await_stream(Flows.index(), fn state ->
      flow = StreamState.get(state, "flow")[@flow_id]
      flow && get_in(flow, ["owner", "revision"]) != nil
    end)
  end

  defp await_schedule_node(predicate) do
    World.await_stream(Flows.stream_id(@flow_id), fn state ->
      node = StreamState.get(state, "flowNode")["schedule"]
      if node && predicate.(node), do: node
    end)
  end

  defp await_scheduled_task do
    deadline = System.monotonic_time(:millisecond) + 10_000
    poll_scheduled_task(deadline)
  end

  defp poll_scheduled_task(deadline) do
    case Enum.find(
           HalC2.ScheduledTasks.flow_tasks(),
           &(&1["flow"]["flowId"] == @flow_id and is_binary(&1["nextRunAt"]))
         ) do
      nil ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("scheduled task for #{@flow_id} was not registered in time")
        else
          Process.sleep(20)
          poll_scheduled_task(deadline)
        end

      task ->
        task
    end
  end

  defp await_flow_runs(count) do
    World.await_stream(
      Flows.stream_id(@flow_id),
      fn state ->
        runs = StreamState.list(state, "flowRun")
        length(runs) >= count and Enum.all?(runs, &(&1["status"] in @flow_ended)) and runs
      end,
      15_000
    )
  end

  defp await_flow_run(run_id) do
    World.await_stream(
      Flows.stream_id(@flow_id),
      fn state ->
        run = StreamState.get(state, "flowRun")[run_id]
        if run && run["status"] in @flow_ended, do: run
      end,
      15_000
    )
  end

  defp weekday_number("sunday"), do: 0
  defp weekday_number("monday"), do: 1
  defp weekday_number("tuesday"), do: 2
  defp weekday_number("wednesday"), do: 3
  defp weekday_number("thursday"), do: 4
  defp weekday_number("friday"), do: 5
  defp weekday_number("saturday"), do: 6

  defp settings do
    %{
      "repositories" => [],
      "schedule" => "manual",
      "prompt" => @defaults["prompt"] <> @gate,
      "provider" => "codex",
      "model" => "fake/one",
      "modelOptions" => %{},
      "runtimeMode" => "auto-accept-edits"
    }
  end

  defp today,
    do:
      :calendar.local_time()
      |> NaiveDateTime.from_erl!()
      |> NaiveDateTime.to_date()
      |> Date.to_iso8601()

  defp start!(context, repository) do
    {reply, context} = plugin(context, "run", %{"repository" => repository})
    assert {:ok, %{"status" => "running", "threadId" => thread} = run} = reply
    World.await_row(thread, & &1, 10_000)
    _ = prompt(thread)
    Map.merge(context, %{run: run, thread: thread})
  end

  defp commit!(context, message) do
    path = await_worktree(context.thread)

    sha =
      World.commit!(
        path,
        %{"package.json" => ~s({"dependencies":{"lodash":"4.17.21"}}\n)},
        message
      )

    Map.merge(context, %{sha: sha, commit_message: message})
  end

  # Every category of the run, deps with the commit made and a deferred major bump.
  defp full_report(context) do
    run = context.run

    %{
      "summary" => "Bumped lodash; react 19 needs a human.",
      "categories" =>
        for category <- run["categories"] do
          if category == "deps" do
            %{
              "category" => "deps",
              "applied" => [
                %{
                  "title" => context[:commit_message] || "chore(deps): bump lodash to 4.17.21",
                  "commit" => context[:sha]
                }
              ],
              "deferred" => [
                %{
                  "item" => "react 18 → 19",
                  "reason" => "major bump",
                  "command" => "npm install react@19"
                }
              ]
            }
          else
            %{"category" => category}
          end
        end,
      "gate" => %{"command" => "npm test", "result" => "passed"}
    }
  end

  defp empty_report(context) do
    %{
      "summary" => "Nothing needed doing.",
      "categories" => Enum.map(context.run["categories"], &%{"category" => &1, "findings" => []}),
      "gate" => %{"command" => "npm test", "result" => "passed"}
    }
  end

  defp report!(context, report) do
    result = tool(context, report)
    assert result["isError"] != true, inspect(result)
    Map.put(context, :tool_result, result["structuredContent"])
  end

  defp save(context, patch) do
    {_, context} =
      World.call!(context, "plugins.saveSettings", %{"id" => @id, "settings" => patch})

    context
  end

  defp save_refused(context, patch) do
    {reply, context} =
      World.call(context, "plugins.saveSettings", %{"id" => @id, "settings" => patch})

    Map.put(context, :reply, reply)
  end

  defp plugin(context, method, input),
    do: World.call(context, "plugins.call", %{"id" => @id, "method" => method, "input" => input})

  defp snapshot!(context) do
    {reply, _} = plugin(context, "maintenance", %{})
    assert {:ok, snapshot} = reply
    snapshot
  end

  defp run!(context),
    do:
      Enum.find(snapshot!(context)["runs"], &(&1["id"] == context.run["id"])) ||
        flunk("the run is gone")

  defp await_status(context, status) do
    {_, context} = await_run(context, &(&1["status"] == status))
    context
  end

  # The description the run's one pull request was opened with.
  defp opened_body(context) do
    [call] = World.cli_calls(context, "pr create")
    call["stdin"]
  end

  # The commit the fake GitHub has the run's branch at.
  defp pushed_commit(context) do
    bare = Path.join(System.fetch_env!("HAL_C2_FAKE_REMOTES"), "#{context.repository}.git")
    World.git!(bare, ["rev-parse", "refs/heads/#{run!(context)["branch"]}"])
  end

  # The maintenance branches the fake GitHub has.
  defp remote_branches(context) do
    bare = Path.join(System.fetch_env!("HAL_C2_FAKE_REMOTES"), "#{context.repository}.git")

    World.git!(bare, ~w(branch --list maintenance/* --format=%(refname:short\)))
    |> String.split("\n", trim: true)
  end

  defp await_worktree(thread_id) do
    World.await_stream(
      thread_id,
      fn state ->
        thread = HalC2.StreamState.get(state, "thread")[thread_id]
        thread && thread["worktreePath"]
      end,
      15_000
    )
  end

  # Watches the plugin's `maintenance` topic; `await_topic/2` waits on it.
  defp watch(context) do
    sub = System.unique_integer([:positive])

    shape = %{
      "type" => "plugin",
      "environment" => context.mc.environment,
      "id" => @id,
      "topic" => "maintenance"
    }

    client = context |> World.client("maintenance") |> Mc.sub(sub, shape)

    context
    |> World.put_client("maintenance", client)
    |> Map.put(:watched, {sub, nil})
  end

  defp await_topic(context, fun) do
    {sub, last} = context.watched

    if found = last && fun.(last) do
      {found, context}
    else
      {frame, client} =
        Mc.await(
          World.client(context, "maintenance"),
          &(&1["t"] == "plugin" and &1["id"] == sub and !!fun.(&1["value"])),
          15_000
        )

      context =
        context
        |> World.put_client("maintenance", client)
        |> Map.put(:watched, {sub, frame["value"]})

      {fun.(frame["value"]), context}
    end
  end

  defp await_run(context, fun) do
    id = context.run["id"]
    await_topic(context, fn value -> Enum.find(value["runs"], &(&1["id"] == id and fun.(&1))) end)
  end

  # Lets the fake Codex finish every turn held at the gate.
  defp end_turns(context) do
    gate = Path.join(context.mc.home, "gate")
    File.mkdir_p!(gate)
    File.write!(Path.join(gate, "answer"), "I looked at it.")
    context
  end

  defp tool(context, arguments) do
    %{authorization: auth} = HalC2.Mcp.server(context.thread, "codex")

    body =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "maintenance_report", "arguments" => arguments}
      })

    {200, %{"result" => result}} = HalC2.Mcp.handle(auth, body)
    result
  end

  defp prompt(thread_id) do
    World.await_stream(thread_id, fn state ->
      state
      |> HalC2.StreamState.list("message")
      |> Enum.find_value(&(&1["role"] == "user" and &1["text"]))
    end)
  end

  defp thread(thread_id) do
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id))
    HalC2.StreamState.get(state, "thread")[thread_id]
  end
end
