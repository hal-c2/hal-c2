defmodule HalC2.Steps.SourceControl.RefsAndBranches do
  use Cucumber.StepDefinition
  import HalC2.Test.Shell, only: [sh: 1]
  import ExUnit.Assertions

  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.Mc.World

  defp git(context, args), do: git!(context.cwd, args)

  # Without this machine's global git settings, which CI does not have.
  @plain_git [{"GIT_CONFIG_GLOBAL", "/dev/null"}]

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, env: @plain_git, stderr_to_stdout: true)
    String.trim(out)
  end

  defp refs(context) do
    assert {:ok, %{"refs" => refs}} = context.reply
    refs
  end

  defp names(context), do: Enum.map(refs(context), & &1["name"])

  defp list_refs(context, input) do
    {reply, context} = World.call(context, "vcs.listRefs", Map.put(input, "cwd", context.cwd))
    Map.put(context, :reply, reply)
  end

  # As the branch picker does: switch the checkout, then record the branch on the thread.
  defp switch(context, ref) do
    {reply, context} =
      World.call(context, "vcs.switchRef", %{"cwd" => context.cwd, "refName" => ref})

    context = Map.put(context, :reply, reply)

    case reply do
      {:ok, %{"refName" => branch}} ->
        id = World.thread_id(context, context.thread_title)

        {{:ok, _}, context} =
          World.dispatch(context, %{
            "type" => "thread.metadata.update",
            "threadId" => id,
            "branch" => branch,
            "worktreePath" => nil
          })

        context

      _ ->
        context
    end
  end

  defp commit_time(context, ref), do: git(context, ["log", "-1", "--format=%ct", ref])

  step "{string} has the branches {string}, {string} and {string}",
       %{args: [_title | branches]} = context do
    existing = git(context, ["branch", "--format=%(refname:short)"])

    for branch <- branches, not String.contains?(existing, branch) do
      # Older work than anything on the current branch.
      System.cmd("git", ["branch", branch, "main"], cd: context.cwd)
    end

    World.commit!(context.cwd, %{"src/tax.ts" => "export const tax = 1\n"}, "Add tax")
    assert Enum.all?(branches, &(git(context, ["branch", "--list", &1]) != ""))
    context
  end

  step "the thread's git status is read from the checkout", context do
    assert {:ok, %{"isRepo" => true, "refs" => [_ | _]}} = context.reply
    context
  end

  step "nothing is fetched and no pull request is looked up", context do
    # A fetch would have written FETCH_HEAD, and a pull request lookup would
    # have asked the fake host CLI.
    refute File.exists?(Path.join(context.cwd, ".git/FETCH_HEAD"))
    assert World.cli_calls(context, "pr list") == []
    context
  end

  step "{string} is marked current and listed first", %{args: [name]} = context do
    assert [%{"name" => ^name, "current" => true} | _] = refs(context)
    context
  end

  step "{string} is marked default and listed next", %{args: [name]} = context do
    assert [_, %{"name" => ^name, "isDefault" => true} | _] = refs(context)
    context
  end

  step "the other branches follow, most recently committed first", context do
    [_, _ | rest] = refs(context)
    assert rest != []
    times = Enum.map(rest, &commit_time(context, &1["name"]))
    assert times == Enum.sort(times, :desc)
    assert Enum.all?(rest, &(&1["current"] == false and &1["isDefault"] == false))
    context
  end

  step "the user searches the branch list for {string}", %{args: [query]} = context do
    list_refs(context, %{"query" => query})
  end

  step "only {string} is listed", %{args: [name]} = context do
    assert names(context) == [name]
    context
  end

  step "{string} and {string} point at the same place", %{args: [local, remote]} = context do
    git(context, ["push", "-q", "origin", local])
    git(context, ~w(fetch -q origin))
    assert git(context, ["rev-parse", local]) == git(context, ["rev-parse", remote])
    context
  end

  step "the user lists all refs", context do
    list_refs(context, %{})
  end

  step "{string} is not listed on its own", %{args: [name]} = context do
    assert "main" in names(context)
    refute name in names(context)
    context
  end

  step "it is listed when the user asks for matching remote refs too", context do
    context = list_refs(context, %{"includeMatchingRemoteRefs" => true})

    assert %{"isRemote" => true, "remoteName" => "origin"} =
             Enum.find(refs(context), &(&1["name"] == "origin/main"))

    context
  end

  step "the user lists branches", context do
    list_refs(context, %{"refKind" => "local"})
  end

  step "{string} is marked with that worktree's path", %{args: [name]} = context do
    ref = Enum.find(refs(context), &(&1["name"] == name))
    assert ref["worktreePath"] == context.other_worktree
    assert ref["current"] == false
    context
  end

  step "the user switches the thread to {string}", %{args: [ref]} = context do
    switch(context, ref)
  end

  step "the user switches to {string}", %{args: [ref]} = context do
    switch(context, ref)
  end

  step "the checkout is on {string}", %{args: [branch]} = context do
    assert git(context, ~w(branch --show-current)) == branch
    context
  end

  step "the thread's branch reads {string}", %{args: [branch]} = context do
    assert World.thread(context, context.thread_title)["branch"] == branch
    context
  end

  step "{string} exists and there is no local {string}",
       %{args: ["origin/" <> branch, branch]} = context do
    git(context, ["push", "-q", "origin", "HEAD:refs/heads/#{branch}"])
    git(context, ~w(fetch -q origin))
    assert git(context, ["branch", "--list", branch]) == ""
    context
  end

  step "a local {string} tracking {string} is checked out",
       %{args: [branch, upstream]} = context do
    assert {:ok, %{"refName" => ^branch}} = context.reply
    assert git(context, ~w(branch --show-current)) == branch
    assert git(context, ~w(rev-parse --abbrev-ref --symbolic-full-name @{upstream})) == upstream
    context
  end

  step "a file is named {string} and the branch {string} no longer exists",
       %{args: [file, branch]} = context do
    World.commit!(context.cwd, %{file => "committed\n"}, "Add #{file}")
    File.write!(Path.join(context.cwd, file), "edited\n")
    assert git(context, ["branch", "--list", branch]) == ""
    Map.merge(context, %{kept_file: file, kept_content: "edited\n"})
  end

  step "the switch fails and the file is left as it was", context do
    assert {:error, _, _} = context.reply
    assert File.read!(Path.join(context.cwd, context.kept_file)) == context.kept_content
    context
  end

  step "the user searched the branch list for {string}", %{args: [query]} = context do
    context |> list_refs(%{"query" => query}) |> Map.put(:query, query)
  end

  step "no ref matches", context do
    assert {:ok, %{"refs" => [], "totalCount" => 0}} = context.reply
    context
  end

  step "the user creates it", context do
    {reply, context} =
      World.call(context, "vcs.createRef", %{
        "cwd" => context.cwd,
        "refName" => context.query,
        "switchRef" => true
      })

    Map.put(context, :reply, reply)
  end

  step "{string} is created and the checkout switches to it", %{args: [branch]} = context do
    assert {:ok, %{"refName" => ^branch}} = context.reply
    assert git(context, ~w(branch --show-current)) == branch
    context
  end

  step "the user creates the branch {string} without switching", %{args: [branch]} = context do
    {reply, context} =
      World.call(context, "vcs.createRef", %{
        "cwd" => context.cwd,
        "refName" => branch,
        "switchRef" => false
      })

    Map.put(context, :reply, reply)
  end

  step "{string} exists and the checkout stays on {string}",
       %{args: [branch, current]} = context do
    assert {:ok, _} = context.reply
    assert git(context, ["branch", "--list", branch]) != ""
    assert git(context, ~w(branch --show-current)) == current
    context
  end

  step "uncommitted changes in {string} conflict with {string}",
       %{args: [file, other]} = context do
    current = git(context, ~w(branch --show-current))
    git(context, ["checkout", "-q", other])
    World.commit!(context.cwd, %{file => "on #{other}\n"}, "Change #{file} on #{other}")
    git(context, ["checkout", "-q", current])
    World.commit!(context.cwd, %{file => "on #{current}\n"}, "Change #{file} on #{current}")
    File.write!(Path.join(context.cwd, file), "work in progress\n")
    Map.merge(context, %{kept_file: file, kept_content: "work in progress\n"})
  end

  step "the switch fails with git's explanation", context do
    assert {:error, _, detail} = context.reply
    assert detail["detail"] =~ "would be overwritten by checkout"
    assert git(context, ~w(branch --show-current)) == "feature/tax"
    context
  end

  step "the changes in {string} are kept", %{args: [file]} = context do
    assert File.read!(Path.join(context.cwd, file)) == context.kept_content
    context
  end

  # Each way a user names a branch: the branch picker's switch, and a thread started
  # in a new worktree from that branch (fetched from origin first, as by default).
  step "the user switches to the branch {string}", %{args: [ref]} = context do
    context |> before_option(ref) |> switch(ref)
  end

  step "the user creates a worktree for the branch {string}", %{args: [ref]} = context do
    context = before_option(context, ref)
    context = World.launch_in_worktree(context, nil, "list the files", %{"baseRef" => ref})
    {snapshot, context} = World.await_setup(context, &(&1["phase"] != "running"))
    Map.put(context, :reply, {:error, snapshot["phase"], %{"detail" => snapshot["error"]}})
  end

  step "the MC refuses it as a branch name", context do
    assert {:error, _, detail} = context.reply
    message = detail["detail"] || detail["message"] || inspect(detail)
    assert message =~ context.option_ref
    assert message =~ ~r/not a valid (branch|ref) name/
    context
  end

  step "nothing is checked out or created", context do
    root = World.project(context).root
    assert git(context, ~w(branch --show-current)) == "feature/tax"
    assert git(context, ["for-each-ref", "--format=%(refname)"]) == context.refs_before
    assert World.worktrees(root) == context.worktrees_before
    refute File.exists?(Path.join(root, "pwned"))
    refute File.exists?(Path.join(context.bare, "pwned"))
    context
  end

  defp before_option(context, ref) do
    Map.merge(context, %{
      option_ref: ref,
      refs_before: git(context, ["for-each-ref", "--format=%(refname)"]),
      worktrees_before: World.worktrees(World.project(context).root)
    })
  end

  # A git that says it is 2.25 and, like git before 2.36, has no `worktree list -z`.
  step "the machine's git is 2.25", context do
    script = Path.join(HalC2.Test.Mc.tmp_dir(context.mc, "old-git"), "git")

    File.write!(script, """
    #!/bin/sh
    case " $* " in
      *" --version "*) echo "git version 2.25.1"; exit 0 ;;
      *" worktree list "*" -z "*) echo "error: unknown switch \\`z'" >&2; exit 129 ;;
    esac
    exec #{sh(System.find_executable("git"))} "$@"
    """)

    File.chmod!(script, 0o755)
    World.put_app_env(:git_command, script)
    context
  end

  # As an agent does: the path from the branch list (`hal_c2_worktree_list`), launched
  # into as an existing worktree.
  step "an agent can still launch a thread in that worktree", context do
    %{"worktreePath" => path, "name" => branch} =
      Enum.find(refs(context), &(&1["worktreePath"] == context.other_worktree))

    id = "th-old-git-#{System.unique_integer([:positive])}"

    {reply, context} =
      World.call(context, "orchestration.launchThread", %{
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => id,
        "projectId" => World.project(context).id,
        "title" => "Old git",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "workspaceStrategy" => %{
          "type" => "existing_worktree",
          "worktreePath" => path,
          "branch" => branch
        }
      })

    assert {:ok, %{"threadId" => ^id}} = reply
    assert %{"worktreePath" => ^path, "branch" => ^branch} = World.await_row(id, & &1)
    context
  end

  # The thread shows the checkout's status (`subscribeVcsStatus`) with work of its own on
  # the branch; then a terminal of the thread runs `command` behind the MC's back.
  step "the user ran {string} in a terminal of the thread", %{args: [command]} = context do
    World.commit!(context.cwd, %{"src/tax.ts" => "export const tax = 1\n"}, "Add tax")

    assert %{"_tag" => "snapshot", "local" => %{"refName" => "feature/tax"}} =
             snapshot = HalC2.Vcs.Watch.subscribe(context.cwd, self())

    assert snapshot["remote"]["aheadOfDefaultCount"] == 1

    {_, 0} =
      System.cmd("sh", ["-c", command], cd: context.cwd, env: @plain_git, stderr_to_stdout: true)

    context
  end

  step "{string} is marked current", %{args: [name]} = context do
    assert %{"current" => true} = Enum.find(refs(context), &(&1["name"] == name))
    assert Enum.count(refs(context), & &1["current"]) == 1
    context
  end

  step "the thread shows {string} with no ahead or behind counts or pull request left from {string}",
       %{args: [branch, _old]} = context do
    cwd = context.cwd
    assert_receive {:hal_c2_vcs, ^cwd, %{"_tag" => "localUpdated", "local" => local}}, 5_000
    assert local["refName"] == branch
    assert_receive {:hal_c2_vcs, ^cwd, %{"_tag" => "remoteUpdated", "remote" => remote}}, 5_000

    assert %{"aheadCount" => 0, "behindCount" => 0, "aheadOfDefaultCount" => 0, "pr" => nil} =
             remote

    context
  end

  # --- a branch checked out in a shared worktree ----------------------------------------

  # Both threads are bound to one worktree; the thread's details watch its status
  # (`subscribeVcsStatus`), as a client showing either thread does.
  step "the threads {string} and {string} share a worktree on {string}",
       %{args: [first, second, branch]} = context do
    World.git!(World.project(context, "shop").root, ~w(branch union main))
    context = World.worktree_thread(context, first, "shop", %{"branch" => branch})
    path = context.worktree.path

    context =
      World.create_thread(context, second, "shop", %{"branch" => branch, "worktreePath" => path})

    assert %{"local" => %{"refName" => ^branch}} = HalC2.Vcs.Watch.subscribe(path, self())
    Map.merge(context, %{sharing: [first, second], old_branch: branch})
  end

  # The fake agent runs the command in its turn's checkout. The status read on the old
  # branch just before is kept, as a slow report begun then would carry it.
  step "the agent in {string} runs {string} in that worktree",
       %{args: [title, command]} = context do
    path = context.worktree.path
    read_at = HalC2.Vcs.Watch.stamp()
    stale = HalC2.Vcs.local_status(path)
    run = JSON.encode!(%{"command" => command, "output" => "", "run" => true})
    context = World.run_turn(context, title, "run command #{run}")
    Map.put(context, :stale_read, {read_at, stale})
  end

  step "the thread list and the details of both threads show {string}",
       %{args: [branch]} = context do
    path = context.worktree.path

    for title <- context.sharing,
        do: World.await_row(World.thread_id(context, title), &(&1["branch"] == branch))

    assert_receive {:hal_c2_vcs, ^path,
                    %{"_tag" => "localUpdated", "local" => %{"refName" => ^branch}}},
                   5_000

    Map.put(context, :new_branch, branch)
  end

  step "a slower status report of {string} does not bring the old branch back",
       %{args: [old]} = context do
    path = context.worktree.path
    {read_at, stale} = context.stale_read
    assert stale["refName"] == old
    HalC2.Vcs.Watch.publish(path, stale, nil, read_at)

    # The watcher has handled the report once it answers, and moved no thread meanwhile.
    [{watch, _}] = Registry.lookup(HalC2.Vcs.Registry, path)
    assert :sys.get_state(watch).local["refName"] == context.new_branch

    for title <- context.sharing,
        do: assert(World.thread(context, title)["branch"] == context.new_branch)

    context
  end

  # The second thread is bound to the worktree through a symlink to it; the agent in the
  # first switches again under the worktree's own path.
  step "a worktree reached through a symlinked path follows the switch too", context do
    [first, second] = context.sharing
    link = Path.join(HalC2.Test.Mc.tmp_dir(context.mc, "link"), "worktree")
    File.ln_s!(context.worktree.path, link)

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.metadata.update",
        "threadId" => World.thread_id(context, second),
        "worktreePath" => link
      })

    World.await_row(World.thread_id(context, second), &(&1["worktreePath"] == link))
    run = JSON.encode!(%{"command" => "git switch -q -c union-2", "output" => "", "run" => true})
    context = World.run_turn(context, first, "run command #{run}")

    for title <- context.sharing,
        do: World.await_row(World.thread_id(context, title), &(&1["branch"] == "union-2"))

    assert World.thread(context, second)["worktreePath"] == link
    context
  end

  # --- a slow checkout ------------------------------------------------------------------

  # Git in place of the MC's (`:git_command`) that takes 11 s to start checking out
  # `branch`; "release" differs from the thread's branch in a file, so a checkout cut off
  # part way would leave a mixed tree.
  step "checking out {string} in {string} takes longer than ten seconds",
       %{args: [branch, _project]} = context do
    git(context, ["checkout", "-q", "-b", branch])
    World.commit!(context.cwd, %{"src/release.ts" => "export const release = 1\n"}, "Release")
    git(context, ["checkout", "-q", "-"])
    script = Path.join(HalC2.Test.Mc.tmp_dir(context.mc, "slow-checkout"), "git")

    File.write!(script, """
    #!/bin/sh
    case " $* " in *" checkout "*#{sh(branch)}*) sleep 11 ;; esac
    exec #{sh(System.find_executable("git"))} "$@"
    """)

    File.chmod!(script, 0o755)
    World.put_app_env(:git_command, script)
    context
  end

  step "the checkout finishes and the thread is on {string}", %{args: [branch]} = context do
    assert {:ok, %{"refName" => ^branch}} = context.reply
    assert git(context, ~w(branch --show-current)) == branch
    assert File.read!(Path.join(context.cwd, "src/release.ts")) == "export const release = 1\n"
    assert git(context, ~w(status --porcelain)) == ""
    assert World.thread(context, context.thread_title)["branch"] == branch
    context
  end

  # --- a remote branch whose name a local branch already has ------------------------------

  # As upstream's test: "upstream/feature" on a second remote, and a local "feature" of
  # its own with work on it, tracking nothing; then back on the thread's branch with an
  # edit not yet committed. A thread branch under the name ("feature/tax") is renamed out
  # of its way first, since git cannot hold both.
  step "the local branch {string} does not track {string}",
       %{args: [branch, "upstream/" <> branch]} = context do
    context = clear_branch_name(context, branch)
    current = git(context, ~w(branch --show-current))
    git(context, ["remote", "add", "upstream", context.bare])
    git(context, ["push", "-q", "upstream", "HEAD:refs/heads/#{branch}"])
    git(context, ~w(fetch -q upstream))
    git(context, ["checkout", "-q", "--no-track", "-b", branch])
    World.commit!(context.cwd, %{"src/local.ts" => "export const local = 1\n"}, "Local work")
    git(context, ["checkout", "-q", current])
    File.write!(Path.join(context.cwd, "README.md"), "Uncommitted work\n")

    Map.put(context, :before_switch, %{
      branch: current,
      head: git(context, ~w(rev-parse HEAD)),
      local: git(context, ["rev-parse", branch]),
      local_branch: branch,
      upstream: git(context, ["for-each-ref", "--format=%(upstream)", "refs/heads/#{branch}"])
    })
  end

  defp clear_branch_name(context, name) do
    current = git(context, ~w(branch --show-current))

    if String.starts_with?(current, name <> "/") do
      renamed = String.replace(current, "/", "-")
      git(context, ["branch", "-m", renamed])

      {{:ok, _}, context} =
        World.dispatch(context, %{
          "type" => "thread.metadata.update",
          "threadId" => World.thread_id(context, context.thread_title),
          "branch" => renamed
        })

      context
    else
      context
    end
  end

  step "the switch is refused with HEAD still attached to the original branch", context do
    before = context.before_switch
    assert {:error, _, detail} = context.reply
    assert detail["detail"] =~ "already exists"
    assert git(context, ~w(symbolic-ref HEAD)) == "refs/heads/#{before.branch}"
    assert git(context, ~w(rev-parse HEAD)) == before.head
    context
  end

  step "local changes and the existing branch are untouched", context do
    before = context.before_switch
    assert File.read!(Path.join(context.cwd, "README.md")) == "Uncommitted work\n"
    assert git(context, ["rev-parse", before.local_branch]) == before.local

    assert git(context, ["for-each-ref", "--format=%(upstream)", "refs/heads/feature"]) ==
             before.upstream

    assert World.thread(context, context.thread_title)["branch"] != before.local_branch
    context
  end

  # --- a remote branch beside a tag of its name, and a config lock --------------------------

  step "local branch {string} tracks {string} and a tag named {string} also exists",
       %{args: [branch, "origin/" <> branch, branch]} = context do
    git(context, ["push", "-q", "origin", "HEAD:refs/heads/#{branch}"])
    git(context, ~w(fetch -q origin))
    git(context, ["branch", "-q", "--track", branch, "origin/#{branch}"])
    git(context, ["tag", branch])
    context
  end

  step "the user selects {string}", %{args: [ref]} = context do
    switch(context, ref)
  end

  step "the repository checks out local branch {string} rather than detaching HEAD",
       %{args: [branch]} = context do
    assert {:ok, %{"refName" => ^branch}} = context.reply
    assert git(context, ~w(symbolic-ref HEAD)) == "refs/heads/#{branch}"
    context
  end

  # "origin/feature" to switch to, with no local "feature"; the thread's branch under the
  # name ("feature/tax") is renamed out of its way first, since git cannot hold both.
  step "{string} blocks writing upstream configuration", %{args: [lock]} = context do
    context = clear_branch_name(context, "feature")
    git(context, ["push", "-q", "origin", "HEAD:refs/heads/feature"])
    git(context, ~w(fetch -q origin))
    lock = Path.join(context.cwd, lock)
    File.write!(lock, "")
    ExUnit.Callbacks.on_exit(fn -> File.rm(lock) end)

    Map.merge(context, %{
      config_lock: lock,
      before_switch: %{branch: git(context, ~w(branch --show-current))}
    })
  end

  step "the switch fails and no untracked local {string} branch is left behind",
       %{args: [branch]} = context do
    assert {:error, _, _} = context.reply
    assert git(context, ["branch", "--list", branch]) == ""
    assert git(context, ~w(branch --show-current)) == context.before_switch.branch
    context
  end

  step "the lock clears and the user selects {string} again", %{args: [ref]} = context do
    File.rm!(context.config_lock)
    switch(context, ref)
  end

  step "local branch {string} is checked out tracking {string}",
       %{args: [branch, upstream]} = context do
    assert {:ok, %{"refName" => ^branch}} = context.reply
    assert git(context, ~w(branch --show-current)) == branch
    assert git(context, ~w(rev-parse --abbrev-ref --symbolic-full-name @{upstream})) == upstream
    context
  end

  # --- a git folder kept outside the checkout --------------------------------------------

  # `git init --separate-git-dir` on a repository moves its git folder there.
  step "{string} keeps its git folder outside the project folder", context do
    git_dir = Path.join(HalC2.Test.Mc.tmp_dir(context.mc, "git-dirs"), "shop.git")
    git(context, ["init", "-q", "--separate-git-dir=#{git_dir}"])
    assert File.regular?(Path.join(context.cwd, ".git"))
    Map.put(context, :git_dir, git(context, ~w(rev-parse --path-format=absolute --git-dir)))
  end

  step "the current branch is shown as checked out in the project folder", context do
    branch = git(context, ~w(branch --show-current))
    top = git(context, ~w(rev-parse --show-toplevel))

    assert [%{"name" => ^branch, "worktreePath" => ^top}] =
             Enum.filter(refs(context), & &1["current"])

    context
  end

  step "the git folder is not listed as a worktree", context do
    top = git(context, ~w(rev-parse --show-toplevel))
    refute Enum.any?(refs(context), &(&1["worktreePath"] == context.git_dir))
    assert Enum.all?(refs(context), &(&1["worktreePath"] in [nil, top]))
    context
  end

  # --- a folder that is no repository ---------------------------------------------------

  step "{string} is a folder that is not a repository", %{args: [title]} = context do
    root = HalC2.Test.Mc.tmp_dir(context.mc, World.slug(title))
    World.create_project(context, title, %{"workspaceRoot" => root})
  end

  step "the folder {string} was removed from disk", %{args: [title]} = context do
    root = HalC2.Test.Mc.tmp_dir(context.mc, World.slug(title))
    context = World.create_project(context, title, %{"workspaceRoot" => root})
    File.rm_rf!(root)
    context
  end

  step "a client lists the branches of {string}", %{args: [title]} = context do
    {reply, context} =
      World.call(context, "vcs.listRefs", %{"cwd" => World.project(context, title).root})

    Map.put(context, :reply, reply)
  end

  step "no branches are returned", context do
    assert {:ok, %{"refs" => [], "totalCount" => 0, "nextCursor" => nil}} = context.reply
    context
  end

  step "the result says it is not a repository", context do
    assert {:ok, %{"isRepo" => false, "hasPrimaryRemote" => false}} = context.reply
    context
  end

  # --- the branch published before the full status ----------------------------------------

  # The thread's status is watched; git in place of the MC's (`:git_command`) holds the
  # first working-tree diff until the scenario lets it go, and says when it got there.
  step "a detailed Git status diff is taking a long time to finish in a large checkout",
       context do
    cwd = context.cwd
    %{"local" => %{"refName" => old}} = HalC2.Vcs.Watch.subscribe(cwd, self())
    dir = HalC2.Test.Mc.tmp_dir(context.mc, "slow-diff")
    {started, gate} = {Path.join(dir, "started"), Path.join(dir, "gate")}
    {_, 0} = System.cmd("mkfifo", [started, gate])
    script = Path.join(dir, "git")

    File.write!(script, """
    #!/bin/sh
    case " $* " in
      *" diff HEAD --numstat "*)
        if mkdir #{sh(Path.join(dir, "held"))} 2>/dev/null; then
          echo started > #{sh(started)}
          timeout 60 cat #{sh(gate)} > /dev/null
        fi ;;
    esac
    exec #{sh(System.find_executable("git"))} "$@"
    """)

    File.chmod!(script, 0o755)
    World.put_app_env(:git_command, script)
    # Let go of a diff still held if the scenario fails before it does.
    ExUnit.Callbacks.on_exit(fn ->
      unless File.exists?(Path.join(dir, "released")),
        do: System.cmd("timeout", ["5", "sh", "-c", "echo go > \"$1\"", "sh", gate])
    end)

    :ok = HalC2.Vcs.Watch.refresh(cwd)
    assert HalC2.Test.Fifo.read!(started) == "started\n"
    Map.merge(context, %{diff_gate: gate, old_branch: old})
  end

  step "the branch changes and a branch refresh runs", context do
    git(context, ~w(checkout -q -b feature/big))
    :ok = HalC2.Vcs.Watch.refresh(context.cwd)
    Map.put(context, :new_branch, "feature/big")
  end

  step "the MC reads HEAD directly and publishes the updated branch immediately without waiting for the detailed status diff",
       context do
    {cwd, branch} = {context.cwd, context.new_branch}

    assert_receive {:hal_c2_vcs, ^cwd,
                    %{"_tag" => "localUpdated", "local" => %{"refName" => ^branch}}},
                   5_000

    # The diff is still held: the branch did not wait for it.
    [{watch, _}] = Registry.lookup(HalC2.Vcs.Registry, cwd)
    assert %{reading: {_, _, reader}} = :sys.get_state(watch)
    assert Process.alive?(reader)

    File.touch!(Path.join(Path.dirname(context.diff_gate), "released"))
    File.write!(context.diff_gate, "go\n")
    assert %{local: %{"refName" => ^branch}} = HalC2.Test.VcsWatch.settle(watch)
    refute_shown(cwd, context.old_branch)
    context
  end

  # --- the label after a switch -----------------------------------------------------------

  # The thread's details watch the checkout's status (`subscribeVcsStatus`).
  step "the thread is on branch {string}", %{args: [branch]} = context do
    git(context, ["checkout", "-q", branch])

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.metadata.update",
        "threadId" => World.thread_id(context, context.thread_title),
        "branch" => branch
      })

    assert %{"local" => %{"refName" => ^branch}} = HalC2.Vcs.Watch.subscribe(context.cwd, self())
    Map.put(context, :old_branch, branch)
  end

  step "the user switches to branch {string} in the composer or thread details",
       %{args: [branch]} = context do
    git(context, ["branch", branch])
    context |> switch(branch) |> Map.put(:new_branch, branch)
  end

  step "the server publishes the new branch before replying and the branch label stays on {string} without flashing back to {string}",
       %{args: [branch, old]} = context do
    cwd = context.cwd
    assert {:ok, %{"refName" => ^branch}} = context.reply

    # Already here when the reply came: the first local status since the switch.
    assert_received {:hal_c2_vcs, ^cwd, %{"_tag" => "localUpdated", "local" => local}}
    assert local["refName"] == branch

    assert %{local: %{"refName" => ^branch}} = HalC2.Test.VcsWatch.settle_cwd(cwd)
    refute_shown(cwd, old)
    assert World.thread(context, context.thread_title)["branch"] == branch
    context
  end

  # No status published since names `branch`.
  defp refute_shown(cwd, branch) do
    refute_received {:hal_c2_vcs, ^cwd,
                     %{"_tag" => "localUpdated", "local" => %{"refName" => ^branch}}}
  end

  # --- a list read again after a change ---------------------------------------------------

  # `context.listed` is the reply the client had before the change.
  step "the user opened the branch list of {string} a moment ago", %{args: [_title]} = context do
    git(context, ~w(branch feature/old))
    context = list_refs(context, %{})
    assert "feature/old" in names(context)
    refute "round-1" in names(context)
    Map.put(context, :listed, context.reply)
  end

  step "the user ran {string} in a terminal", %{args: [command]} = context do
    {_, 0} =
      System.cmd("sh", ["-c", command], cd: context.cwd, env: @plain_git, stderr_to_stdout: true)

    context
  end

  step "the user opens the branch list again", context do
    context = list_refs(context, %{})
    Map.put(context, :listing, names(context))
  end

  # A name with a slash: `"node_modules" is not` and the like belong to other features.
  step ~r{^"(?<name>[^"/]+/[^"]+)" is not$}, %{args: [name]} = context do
    refute name in context.listing
    context
  end

  step "the branch list of {string} was read a moment ago", %{args: [_title]} = context do
    git(context, ~w(branch feature/old))
    context = list_refs(context, %{"refKind" => "local"})
    assert_as_git_has_it(context)
    Map.put(context, :listed, context.reply)
  end

  step "the user creates the branch {string}", %{args: [branch]} = context do
    {{:ok, %{"refName" => ^branch}}, context} =
      World.call(context, "vcs.createRef", %{
        "cwd" => context.cwd,
        "refName" => branch,
        "switchRef" => false
      })

    context
  end

  # HAL-C2 takes a worktree and its branch away together when its setup is cancelled; the
  # setup's script holds it open until then, and the list is read while both are there.
  step "the user removes a worktree and its branch", context do
    project = World.project(context, "shop")

    script = %{
      "id" => "setup",
      "name" => "Setup",
      "command" => "read _",
      "icon" => "configure",
      "runOnWorktreeCreate" => true,
      "async" => false
    }

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => project.id,
        "scripts" => [script]
      })

    World.await_row(project.id, &match?([%{"id" => "setup"}], &1["scripts"]))

    context =
      World.launch_in_worktree(context, "shop", "list the files", %{"branch" => "feature/side"})

    {_, context} =
      World.await_setup(context, &(World.setup_stage(&1, "setup-script") == "running"))

    context = list_refs(context, %{"refKind" => "local"})
    assert %{"worktreePath" => path} = Enum.find(refs(context), &(&1["name"] == "feature/side"))
    assert is_binary(path)
    context = Map.put(context, :listed, context.reply)

    {{:ok, %{"cancelled" => true}}, context} =
      World.call(context, "worktreeSetup.cancel", %{"threadId" => context.setup_thread})

    {_, context} = World.await_setup(context, &(&1["phase"] != "running"))
    refute File.exists?(path)
    assert git(context, ~w(branch --list feature/side)) == ""
    context
  end

  step "the user renames the temporary branch of a new worktree", context do
    {context, temporary, branch} = launch_and_rename(context, "Tax totals")
    assert branch != temporary
    context
  end

  step "the branch list is read again", context do
    list_refs(context, %{"refKind" => "local"})
  end

  step "the list shows the change", context do
    assert context.reply != context.listed
    assert_as_git_has_it(context)
    context
  end

  # The local branches listed are git's own, with the one checked out and the worktrees.
  defp assert_as_git_has_it(context) do
    current = git(context, ~w(branch --show-current))

    expected =
      for line <- lines(context, ["for-each-ref", "--format=%(refname:lstrip=2)", "refs/heads"]),
          do: {line, line == current, checked_out_in(context, line)}

    listed = for ref <- refs(context), do: {ref["name"], ref["current"], ref["worktreePath"]}
    assert Enum.sort(listed) == Enum.sort(expected)
  end

  defp lines(context, args), do: context |> git(args) |> String.split("\n", trim: true)

  defp checked_out_in(context, branch) do
    entries =
      context |> git(~w(worktree list --porcelain)) |> String.split("\n\n", trim: true)

    Enum.find_value(entries, fn entry ->
      ["worktree " <> path | fields] = String.split(entry, "\n", trim: true)
      if "branch refs/heads/#{branch}" in fields, do: path
    end)
  end

  # Launches a thread in a new worktree whose temporary branch the writer model names
  # `words`; returns once the thread's row shows the name the MC made of them.
  defp launch_and_rename(context, words) do
    Shared.put_env("FAKE_TEXT_ANSWER", JSON.encode!(%{"branch" => words}))
    context = World.launch_in_worktree(context, "shop", "Add tax to the cart")

    {%{"branch" => temporary, "worktreePath" => path}, context} =
      World.await_setup(context, & &1["worktreePath"])

    assert HalC2.WorktreeSetup.temporary?(temporary)
    row = World.await_row(context.setup_thread, &(&1["branch"] not in [nil, temporary]))
    {Map.put(context, :named_worktree, path), temporary, row["branch"]}
  end

  # An agent of the thread listed them (`hal_c2_worktree_list`) before the outside checkout.
  step "the list of branches was cached before a new branch was created and checked out outside HAL-C2",
       context do
    context = list_worktrees(context)
    assert %{"current" => true} = Enum.find(refs(context), &(&1["name"] == "feature/tax"))
    git(context, ~w(checkout -q -b topic/outside))
    context
  end

  step "an agent lists worktrees", context do
    list_worktrees(context)
  end

  step "the new branch appears as current", context do
    assert [%{"name" => "topic/outside", "worktreePath" => path}] =
             Enum.filter(refs(context), & &1["current"])

    assert path == git(context, ~w(rev-parse --show-toplevel))
    context
  end

  defp list_worktrees(context),
    do:
      Map.put(
        context,
        :reply,
        World.mcp_tool(context, context.thread_title, "hal_c2_worktree_list")
      )

  # The thread's picker showed "main"; a shell of the user's switched behind the MC's back.
  step "the thread last showed main but the shell switched to topic", context do
    context = context |> show_on("main") |> list_refs(%{})
    assert [%{"name" => "main"}] = Enum.filter(refs(context), & &1["current"])
    git(context, ~w(switch -q -c topic))
    context |> list_refs(%{}) |> assert_moved_to("topic")
  end

  step "the user chooses main in the thread", context do
    switch(context, "main")
  end

  step "the checkout returns to main", context do
    assert_back_on(context, "main")
  end

  step "a thread was on branch {string} and the agent ran {string} inside the workspace",
       %{args: [branch, "git switch " <> other = command]} = context do
    context = clear_branch_name(context, other)
    git(context, ["branch", other])
    context = context |> show_on(branch) |> list_refs(%{})
    assert [%{"name" => ^branch}] = Enum.filter(refs(context), & &1["current"])

    run = JSON.encode!(%{"command" => command, "output" => "", "run" => true})
    context = World.run_turn(context, context.thread_title, "run command #{run}")
    assert git(context, ~w(branch --show-current)) == other
    context |> list_refs(%{}) |> assert_moved_to(other)
  end

  step "the user picks {string} in the branch picker", %{args: [branch]} = context do
    switch(context, branch)
  end

  step "the workspace switches back to {string} instead of treating cached branch metadata as already checked out",
       %{args: [branch]} = context do
    assert_back_on(context, branch)
  end

  # The thread and its checkout on `branch`, as a client showing the thread has it.
  defp show_on(context, branch) do
    context = switch(context, branch)
    assert {:ok, %{"refName" => ^branch}} = context.reply
    assert %{"local" => %{"refName" => ^branch}} = HalC2.Vcs.Watch.subscribe(context.cwd, self())
    assert World.thread(context, context.thread_title)["branch"] == branch
    context
  end

  # What a client picks a branch by: the list marks `other` current and nothing else, and
  # the checkout's status names it. The thread, which is in the project folder, keeps its own.
  defp assert_moved_to(context, other) do
    cwd = context.cwd
    before = World.thread(context, context.thread_title)["branch"]
    assert [%{"name" => ^other}] = Enum.filter(refs(context), & &1["current"])

    assert_receive {:hal_c2_vcs, ^cwd,
                    %{"_tag" => "localUpdated", "local" => %{"refName" => ^other}}},
                   5_000

    HalC2.Test.VcsWatch.settle_cwd(cwd)
    assert World.thread(context, context.thread_title)["branch"] == before
    context
  end

  defp assert_back_on(context, branch) do
    cwd = context.cwd
    assert {:ok, %{"refName" => ^branch}} = context.reply
    assert git(context, ~w(symbolic-ref HEAD)) == "refs/heads/#{branch}"

    assert_receive {:hal_c2_vcs, ^cwd,
                    %{"_tag" => "localUpdated", "local" => %{"refName" => ^branch}}},
                   5_000

    context = list_refs(context, %{})
    assert [%{"name" => ^branch}] = Enum.filter(refs(context), & &1["current"])
    assert World.thread(context, context.thread_title)["branch"] == branch
    context
  end

  # --- a detached checkout in a worktree --------------------------------------------------

  step "the thread {string} is in a worktree on {string}", %{args: [title, branch]} = context do
    context = World.worktree_thread(context, title, "shop", %{"branch" => branch})
    path = context.worktree.path
    assert %{"local" => %{"refName" => ^branch}} = HalC2.Vcs.Watch.subscribe(path, self())
    context
  end

  # By the worktree's agent, so that the turn's end reads the checkout too.
  step "a commit is checked out detached in that worktree", context do
    path = context.worktree.path
    run = %{"command" => "git checkout -q --detach", "output" => "", "run" => true}
    context = World.run_turn(context, context.worktree.thread, "run command #{JSON.encode!(run)}")
    assert git!(path, ~w(branch --show-current)) == ""

    # The MC has seen it: the status names no branch.
    assert_receive {:hal_c2_vcs, ^path,
                    %{"_tag" => "localUpdated", "local" => %{"refName" => nil}}},
                   5_000

    context
  end

  step "{string} keeps {string} as its branch", %{args: [title, branch]} = context do
    HalC2.Test.VcsWatch.settle_cwd(context.worktree.path)
    assert World.thread(context, title)["branch"] == branch
    assert World.row(context, title)["branch"] == branch
    context
  end

  # --- a branch name made from words ------------------------------------------------------

  step "a branch name is made from {string}", %{args: [words]} = context do
    {context, _temporary, branch} = launch_and_rename(context, words)
    Map.put(context, :named_branch, branch)
  end

  step "the branch is named {string}", %{args: [branch]} = context do
    assert context.named_branch == branch
    assert git!(context.named_worktree, ~w(branch --show-current)) == branch
    context
  end
end
