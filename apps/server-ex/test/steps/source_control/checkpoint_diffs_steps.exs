defmodule HalC2.Steps.SourceControl.CheckpointDiffs do
  @moduledoc """
  The Background names the finished turns; they are played (through the fake Codex,
  `World.run_turn/3`) the first time a step needs them, so a `Given` can still say
  what one of them did. `context.turns` maps a turn number to its message text and
  to an optional edit made while it runs. `agent/3` has the agent run commands in its turn.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @branch_refs ["for-each-ref", "--format=%(refname)", "refs/heads", "refs/remotes"]
  @cart "if (total) {\n  pay(total)\n}\n"

  defp git(context, args), do: World.git!(context.cwd, args)

  # Plays the planned turns once, in order.
  defp played(%{played: true} = context), do: context

  defp played(context) do
    context.turns
    |> Enum.sort()
    |> Enum.reduce(context, fn {n, {text, edit}}, context ->
      if edit, do: edit.()
      context = World.run_turn(context, context.thread_title, text)

      if done = context[:agent_done][n],
        do: assert(File.exists?(done), "a command of turn #{n} failed")

      context
    end)
    |> Map.put(:played, true)
  end

  # In turn `n` the agent runs `commands` in the checkout, and does nothing else. The turn
  # only counts as played when all of them succeeded.
  defp agent(context, n, commands) do
    done = Path.join(Mc.tmp_dir(context.mc, "agent"), "turn-#{n}")
    script = Enum.join(["set -e" | commands] ++ [": > #{sh(done)}"], "\n")

    context
    |> put_in([:turns, n], {"run command " <> JSON.encode!(%{command: script, run: true}), nil})
    |> update_in([:agent_done], &Map.put(&1 || %{}, n, done))
  end

  # A remote the project pushes to and pulls from, and a colleague's clone of it.
  defp with_remote(context) do
    remote = Path.join(Mc.tmp_dir(context.mc, "remote"), "shop.git")
    theirs = Path.join(Mc.tmp_dir(context.mc, "colleague"), "shop")
    top = git(context, ~w(rev-parse --show-toplevel))
    World.git!(top, ["clone", "-q", "--bare", ".", remote])
    git(context, ["remote", "add", "origin", remote])
    git(context, ~w(fetch -q))
    git(context, ~w(branch -q --set-upstream-to=origin/main main))
    World.git!(top, ["clone", "-q", remote, theirs])
    World.git!(theirs, ~w(config user.email colleague@example.com))
    World.git!(theirs, ~w(config user.name Colleague))
    Map.merge(context, %{theirs: theirs})
  end

  # The project is on a branch "work" with a commit of its own, and `files` are on "main".
  defp behind_main(context, files) do
    git(context, ~w(branch -q work))
    World.commit!(context.cwd, files, "Work on main")
    git(context, ~w(checkout -q work))
    World.commit!(context.cwd, %{"docs/work.md" => "work\n"}, "Start work")
    Map.put(context, :main_files, files)
  end

  # The thread works in a worktree of its own on `branch`, where files can be restored.
  defp in_worktree(context, branch) do
    path = Path.join(Mc.tmp_dir(context.mc, "worktree"), branch)
    git(context, ~w(checkout -q main))
    git(context, ["worktree", "add", "-q", path, branch])

    context
    |> World.patch_thread(context.thread_title, %{"worktreePath" => path, "branch" => branch})
    |> Map.put(:cwd, path)
  end

  # The project "shop" is the folder at `path`.
  defp project_at(context, path) do
    context
    |> World.create_project("shop", %{"workspaceRoot" => path})
    |> Map.put(:cwd, path)
  end

  defp turn_checkpoint(context, n),
    do: Enum.find(checkpoints(context), &(&1["appRunOrdinal"] == n))

  # The files the shown diff has an entry for, once they are certain to be the ones its
  # turn's checkpoint lists.
  defp shown(context) do
    diff = patch(context)
    shown = for [_, path] <- Regex.scan(~r/^diff --git a\/.* b\/(.*)$/m, diff), do: path
    {:ok, %{"toTurnCount" => turn}} = context.reply
    listed = Enum.map(turn_checkpoint(context, turn)["files"], & &1["path"])
    assert listed == Enum.sort(shown)
    listed
  end

  defp thread_id(context), do: World.thread_id(context, context.thread_title)

  defp diff(context, from, to, extra \\ %{}) do
    context = played(context)

    {reply, context} =
      World.call(
        context,
        "orchestration.getTurnDiff",
        Map.merge(
          %{"threadId" => thread_id(context), "fromTurnCount" => from, "toTurnCount" => to},
          extra
        )
      )

    Map.put(context, :reply, reply)
  end

  # The review's steps share the assertions; its first source is the working tree.
  defp patch(%{reply: {:ok, %{"sources" => [%{"diff" => diff} | _]}}}), do: diff

  defp patch(context) do
    assert {:ok, %{"diff" => diff}} = context.reply
    diff
  end

  defp checkpoints(context) do
    HalC2.Streams.Server.state(HalC2.Streams.ensure(thread_id(context)))
    |> HalC2.StreamState.list("checkpoint")
    |> Enum.sort_by(& &1["appRunOrdinal"])
  end

  step "a connected environment with the thread {string} in the git project {string}",
       %{args: [thread, project]} = context do
    context = World.create_project(context, project)
    root = World.project(context, project).root

    context
    |> World.create_thread(thread, project)
    |> Map.merge(%{cwd: root, thread_title: thread})
    |> then(&World.put_client(&1, World.client(&1)))
  end

  step "the agent finished {int} turns in {string} that each edited files",
       %{args: [n, title]} = context do
    assert title == context.thread_title
    World.commit!(context.cwd, %{"src/cart.ts" => @cart}, "Add cart")
    turns = Map.new(1..n, &{&1, {"write turn#{&1}.ts", nil}})

    Map.merge(context, %{
      turns: turns,
      branches_before: git(context, @branch_refs),
      head_before: git(context, ~w(rev-parse HEAD))
    })
  end

  step "the user lists the checkpoints of {string}", %{args: [title]} = context do
    assert title == context.thread_title
    context = played(context)
    Map.put(context, :checkpoints, checkpoints(context))
  end

  step "there is one checkpoint for each of the {int} turns", %{args: [n]} = context do
    # The baselines before a run (the checkout before turn 1) belong to no turn.
    turns = Enum.filter(context.checkpoints, &is_integer(&1["appRunOrdinal"]))
    assert Enum.map(turns, & &1["appRunOrdinal"]) == Enum.to_list(1..n)

    for checkpoint <- turns do
      assert checkpoint["status"] == "ready"
      name = "turn#{checkpoint["appRunOrdinal"]}.ts"
      assert Enum.map(checkpoint["files"], & &1["path"]) == [name]
      assert git(context, ["show", "#{checkpoint["ref"]}:#{name}"]) =~ "write #{name}"
    end

    context
  end

  step "the user's branches and staging area are unchanged by them", context do
    assert git(context, @branch_refs) ==
             context.branches_before

    assert git(context, ~w(rev-parse HEAD)) == context.head_before
    assert git(context, ~w(diff --cached --name-only)) == ""
    # The turns' files are still the user's untracked work.
    assert git(context, ~w(status --porcelain)) =~ "?? turn1.ts"
    context
  end

  step "the user opens the diff of turn {int}", %{args: [n]} = context do
    diff(context, n - 1, n)
  end

  step "only the changes the agent made during turn {int} are shown", %{args: [n]} = context do
    diff = patch(context)
    assert diff =~ "+++ b/turn#{n}.ts"

    for {other, _} <- context.turns, other != n, do: refute(diff =~ "turn#{other}.ts")
    context
  end

  step "the user opens all changes of {string}", %{args: [title]} = context do
    assert title == context.thread_title
    context = played(context)

    {reply, context} =
      World.call(context, "orchestration.getFullThreadDiff", %{
        "threadId" => thread_id(context),
        "toTurnCount" => map_size(context.turns)
      })

    Map.put(context, :reply, reply)
  end

  step "the changes of turns {int} to {int} are shown together against the checkout before turn {int}",
       %{args: [first, last, _]} = context do
    diff = patch(context)

    for n <- first..last do
      assert diff =~ "new file mode"
      assert diff =~ "+++ b/turn#{n}.ts"
    end

    # The committed cart was there before turn 1, so it is not a change.
    refute diff =~ "src/cart.ts"
    context
  end

  # The edit lands while turn 3 is the latest: after turn 2's checkpoint, before turn 3's.
  step "turn {int} only re-indented {string}", %{args: [n, path]} = context do
    file = Path.join(context.cwd, path)
    edit = fn -> File.write!(file, String.replace(File.read!(file), "  pay", "    pay")) end
    put_in(context, [:turns, n], {"say hello", edit})
  end

  step "no changes are shown", context do
    assert patch(context) == ""
    context
  end

  step "asking to keep whitespace shows the re-indentation", context do
    assert {:ok, %{"fromTurnCount" => from, "toTurnCount" => to}} = context.reply
    context = diff(context, from, to, %{"ignoreWhitespace" => false})
    diff = patch(context)
    assert diff =~ "+++ b/src/cart.ts"
    assert diff =~ "-  pay(total)"
    assert diff =~ "+    pay(total)"
    context
  end

  step "turn {int} only answered a question", %{args: [n]} = context do
    put_in(context, [:turns, n], {"what is the tax rate", nil})
  end

  step "the user is told there are no changes", context do
    assert {:ok, %{"diff" => "", "toTurnCount" => turn}} = context.reply
    # The turn did finish, with a checkpoint of its own that lists no files.
    assert %{"status" => "ready", "files" => []} = turn_checkpoint(context, turn)
    context
  end

  step "during turn {int} the agent merged {string}, which changed {int} files, and edited {string}",
       %{args: [n, "main", count, edited]} = context do
    files =
      Map.new(1..(count - 1), &{"src/rates/#{&1}.ts", "rate #{&1}\n"})
      |> Map.put("src/cart.ts", @cart <> "log(total)\n")

    context
    |> behind_main(files)
    |> in_worktree("work")
    |> agent(n, ["git merge -q --no-edit main", "echo 'the agent was here' >> #{sh(edited)}"])
    |> Map.put(:edited, edited)
  end

  step "only {string} is shown", %{args: [path]} = context do
    assert shown(context) == [path]
    assert patch(context) =~ "+the agent was here"
    context
  end

  step "the turn's changed files list {string} alone, matching the diff",
       %{args: [path]} = context do
    assert [%{"path" => ^path, "additions" => added, "deletions" => 0}] =
             turn_checkpoint(context, 2)["files"]

    assert added == length(Regex.scan(~r/^\+(?!\+\+ )/m, patch(context)))
    context
  end

  step "restoring turn {int}'s checkpoint still restores all {int} files",
       %{args: [n, count]} = context do
    paths = [context.edited | Map.keys(context.main_files)]
    assert length(paths) == count
    as_left = Map.new(paths, &{&1, File.read!(Path.join(context.cwd, &1))})
    assert as_left[context.edited] =~ "the agent was here"

    context =
      context
      |> agent(4, ["rm -r src", "echo gone > #{sh(context.edited)}"])
      |> then(&World.run_turn(&1, &1.thread_title, elem(&1.turns[4], 0)))

    refute File.exists?(Path.join(context.cwd, "src/cart.ts"))

    context = World.rollback(context, context.thread_title, n)
    assert {:ok, _} = context.reply
    World.await_idle(context, context.thread_title)
    assert Map.new(paths, &{&1, File.read!(Path.join(context.cwd, &1))}) == as_left
    context
  end

  step "turn {int} only pulled new commits from the remote", %{args: [n]} = context do
    context = with_remote(context)
    World.commit!(context.theirs, %{"src/tax.ts" => "tax\n", "src/cart.ts" => "theirs\n"}, "Tax")
    World.git!(context.theirs, ~w(push -q))
    agent(context, n, ["git pull -q", "test -f src/tax.ts"])
  end

  step "during turn {int} the agent committed a change to {string} and then rebased it onto {string}",
       %{args: [n, path, "main"]} = context do
    context
    |> behind_main(%{"src/tax.ts" => "tax\n", "README.md" => "# Shop, on main\n"})
    |> agent(n, [
      "echo 'the agent was here' >> #{sh(path)}",
      "git commit -q -m 'Change the cart' -- #{sh(path)}",
      "git rebase -q main"
    ])
  end

  step "the change to {string} is shown", %{args: [path]} = context do
    assert path in shown(context)
    assert patch(context) =~ "+++ b/#{path}"
    assert patch(context) =~ "+the agent was here"
    context
  end

  step "the user's git config has diff.relative on and the project is a subfolder of its repository",
       context do
    git(context, ~w(config diff.relative true))
    # Named from the top of the repository, "src/cart.ts" is in this folder.
    project_at(context, Path.join(context.cwd, "src"))
  end

  step "the user's git config has log.showSignature on and the agent's commits are signed",
       context do
    # A key of the scenario's own, which git checks each signature against.
    dir = Mc.tmp_dir(context.mc, "signing")
    key = Path.join(dir, "key")
    {_, 0} = System.cmd("ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", "t@t", "-f", key])
    File.write!(Path.join(dir, "signers"), "* " <> File.read!(key <> ".pub"))
    git(context, ~w(config gpg.format ssh))
    git(context, ["config", "user.signingKey", key])
    git(context, ["config", "gpg.ssh.allowedSignersFile", Path.join(dir, "signers")])
    git(context, ~w(config commit.gpgSign true))
    git(context, ~w(config log.showSignature true))
    Map.put(context, :signed, true)
  end

  # The agent pulls too: without anything to leave out, whose the commit is does not matter.
  step "during turn {int} the agent committed a change to {string}",
       %{args: [n, path]} = context do
    context = with_remote(context)
    World.commit!(context.theirs, %{"src/tax.ts" => "tax\n"}, "Tax")
    World.git!(context.theirs, ~w(push -q))

    agent(context, n, [
      ~s[cd "$(git rev-parse --show-toplevel)"],
      "echo 'the agent was here' >> #{sh(path)}",
      "git commit -q -m 'Change the cart' -- #{sh(path)}",
      "git pull -q --rebase",
      "test -f src/tax.ts"
    ])
  end

  step "the turn's changed files list {string}", %{args: [path]} = context do
    if context[:signed],
      do: assert(git(context, ~w(log -1 --format=%H)) =~ ~s(Good "git" signature))

    assert [%{"path" => ^path, "additions" => 1}] = turn_checkpoint(context, 2)["files"]
    context
  end

  step "files only {string} changed are not", %{args: ["main"]} = context do
    # The checkout does have them.
    for {path, text} <- context.main_files do
      assert File.read!(Path.join(context.cwd, path)) == text
      refute path in shown(context)
    end

    context
  end

  step "during turn {int} the agent merged {string} and resolved a conflict in {string}",
       %{args: [n, "main", path]} = context do
    World.commit!(context.cwd, %{path => "rate = 10\n"}, "Add a rate")
    context = behind_main(context, %{path => "rate = 20\n", "src/rates.ts" => "rates\n"})
    World.commit!(context.cwd, %{path => "rate = 30\n"}, "Raise the rate")

    agent(context, n, [
      "if git merge -q main; then exit 1; fi",
      "echo 'rate = 25' > #{sh(path)}",
      "git add #{sh(path)}",
      "git commit -q --no-edit"
    ])
  end

  step "the resolution in {string} is shown", %{args: [path]} = context do
    assert shown(context) == [path]
    assert patch(context) =~ "-rate = 30\n+rate = 25"
    context
  end

  step "the previous turn added a file on branch A", context do
    git(context, ~w(checkout -q -b B))
    World.commit!(context.cwd, %{"src/cart.ts" => "cart on B\n", "b.ts" => "b\n"}, "Work on B")
    git(context, ~w(checkout -q -b A main))
    agent(context, 1, ["echo a > a.ts", "git add a.ts", "git commit -q -m 'Add a.ts'"])
  end

  step "the agent switches to branch B and edits a file there", context do
    context
    |> agent(2, ["git checkout -q B", "echo 'the agent was here' >> src/cart.ts"])
    |> diff(1, 2)
  end

  step "the diff compares the edit with B and omits the disappearance of A's file", context do
    refute File.exists?(Path.join(context.cwd, "a.ts"))
    assert shown(context) == ["src/cart.ts"]
    assert patch(context) =~ "@@ -1 +1,2 @@\n cart on B\n+the agent was here"
    context
  end

  step "a turn fetches and fast-forwards to an upstream commit", context do
    context = with_remote(context)
    upstream = %{"src/tax.ts" => "tax\n", "src/cart.ts" => "theirs\n"}
    World.commit!(context.theirs, upstream, "Tax")
    World.git!(context.theirs, ~w(push -q))

    # An edit of the agent's own tells a diff without the commit's files from an empty one.
    context
    |> agent(2, [
      "git fetch -q",
      "git merge -q --ff-only origin/main",
      "test -f src/tax.ts",
      "echo 'the agent was here' > notes.md"
    ])
    |> Map.put(:upstream, upstream)
  end

  step "the user opens the turn diff", context do
    diff(context, 1, 2)
  end

  step "the upstream commit's files do not appear as agent edits", context do
    assert shown(context) == ["notes.md"]
    for {path, _} <- context.upstream, do: refute(patch(context) =~ path)
    context
  end

  step "the agent commits a new file and pushes it", context do
    context = with_remote(context)

    Map.put(context, :commands, [
      "echo 'the agent was here' > new.ts",
      "git add new.ts",
      "git commit -q -m 'Add new.ts'",
      "git push -q origin HEAD:refs/heads/feature"
    ])
  end

  step "the agent fetches a remote branch containing that commit in the same turn", context do
    theirs = sh(context.theirs)

    # A colleague builds on the pushed commit, and the agent takes that up.
    context
    |> agent(
      2,
      context.commands ++
        [
          "git -C #{theirs} fetch -q",
          "git -C #{theirs} checkout -q feature",
          "echo theirs > #{theirs}/theirs.ts",
          "git -C #{theirs} add theirs.ts",
          "git -C #{theirs} commit -q -m 'Build on it'",
          "git -C #{theirs} push -q",
          "git fetch -q origin feature",
          "git merge -q --ff-only origin/feature"
        ]
    )
    |> diff(1, 2)
  end

  step "the turn diff still includes the new file", context do
    assert File.exists?(Path.join(context.cwd, "theirs.ts"))
    assert shown(context) == ["new.ts"]
    assert patch(context) =~ "+the agent was here"
    context
  end

  step "turn {int} is still running", %{args: [n]} = context do
    context = played(context)
    id = thread_id(context)
    :ok = HalC2.Streams.subscribe(id, self(), nil)

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "message.dispatch",
        "threadId" => id,
        "messageId" => "msg-#{System.unique_integer([:positive])}",
        "text" => "wait for me",
        "attachments" => [],
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await_running(id, n)
    context
  end

  step "the user is told turn {int} has no checkpoint", %{args: [n]} = context do
    assert {:error, error, _} = context.reply
    assert error =~ "turn #{n} has no checkpoint"
    context
  end

  step "{string} was imported with checkpoints made by the previous server",
       %{args: [title]} = context do
    assert title == context.thread_title
    id = "imported-#{System.unique_integer([:positive])}"
    scope = HalC2.Checkpoint.scope_id(id)
    project = World.project(context, "shop").id

    # Checkpoints from HAL-C2 before the MC: hidden refs, a commit of the whole checkout
    # per turn.
    refs =
      for ordinal <- 0..3 do
        if ordinal > 0,
          do: File.write!(Path.join(context.cwd, "old#{ordinal}.ts"), "old #{ordinal}\n")

        ref = HalC2.Checkpoint.ref(scope, ordinal)
        snapshot!(context.cwd, ref)
        {ordinal, ref}
      end

    source = Path.join(HalC2.Test.Mc.tmp_dir(context.mc, "previous-server"), "state.sqlite")
    write_node_log(source, node_events(id, project, scope, refs, context.cwd))
    {:ok, _} = HalC2.Import.V2.run(source, HalC2.Store, only: [id])

    context
    |> put_in([:threads, title], id)
    |> Map.merge(%{played: true, turns: Map.new(1..3, &{&1, {"imported", nil}}), imported: refs})
  end

  step "the user set git to show submodule changes as a log of their commits", context do
    git(context, ~w(config diff.submodule log))
    context
  end

  step "turn {int} moved the submodule {string} to another commit",
       %{args: [n, path]} = context do
    lib = Path.join(Mc.tmp_dir(context.mc, "submodule"), "ui")
    World.git!(context.cwd, ["init", "-q", lib])
    World.git!(lib, ~w(config user.email colleague@example.com))
    World.git!(lib, ~w(config user.name Colleague))
    from = World.commit!(lib, %{"ui.ts" => "one\n"}, "First")
    git(context, ["-c", "protocol.file.allow=always", "submodule", "add", "-q", lib, path])
    git(context, ~w(commit -q -m) ++ ["Add the submodule"])
    to = World.commit!(lib, %{"ui.ts" => "two\n"}, "Second")

    context
    |> agent(n, ["cd #{sh(path)}", "git fetch -q #{sh(lib)}", "git checkout -q #{to}"])
    |> Map.put(:moved, {from, to})
  end

  # A turn's diff, or the review of a working tree.
  step "{string} has an entry showing its old and new commit", %{args: [path]} = context do
    {from, to} = context.moved

    diff =
      case context.reply do
        {:ok, %{"sources" => sources}} ->
          tree = Enum.find(sources, &(&1["kind"] == "working-tree"))
          file = Enum.find(tree["files"], &(&1["path"] == path))
          assert %{"additions" => 1, "deletions" => 1} = file
          tree["diff"]

        _ ->
          assert shown(context) == [path]
          patch(context)
      end

    assert diff =~ "diff --git a/#{path} b/#{path}\n"
    assert diff =~ "--- a/#{path}\n+++ b/#{path}\n"
    assert diff =~ "-Subproject commit #{from}\n+Subproject commit #{to}\n"
    context
  end

  step "the user opens the change to {string} at the repository root from a turn",
       %{args: [path]} = context do
    context |> agent(2, ["echo 'the agent was here' > #{sh(path)}"]) |> diff(1, 2)
  end

  step "the diff reveals {string} including its leading space", %{args: [path]} = context do
    assert String.starts_with?(path, " ")
    assert shown(context) == [path]
    # git ends a name that has a space with a tab.
    assert patch(context) =~ "+++ b/#{path}\t\n@@ -0,0 +1 @@\n+the agent was here\n"
    context
  end

  step "the project folder is a symlink into the {string} folder of the repository {string}",
       %{args: [folder, "shop" = repository]} = context do
    repo = World.project(context, repository).root
    World.commit!(repo, %{Path.join(folder, "index.ts") => "index\n"}, "Add #{folder}")
    link = Path.join(Mc.tmp_dir(context.mc, "links"), "shop-link")
    File.ln_s!(Path.join(repo, folder), link)
    context |> project_at(link) |> Map.merge(%{repo: repo, folder: folder})
  end

  # Its `.git` is where the symlink's own path leads: one folder up from the link.
  step "another repository sits next to the symlink", context do
    other = Path.dirname(context.cwd)
    World.git!(other, ~w(init -q -b other))
    World.git!(other, ~w(config user.email other@example.com))
    World.git!(other, ~w(config user.name Other))
    World.commit!(other, %{"other.ts" => "other\n"}, "Another repository")
    Map.put(context, :other, other)
  end

  step "a turn finishes", context do
    played(context)
  end

  step "its checkpoint is taken in {string}", %{args: ["shop"]} = context do
    path = Path.join(context.folder, "turn1.ts")

    assert %{"status" => "ready", "ref" => ref, "files" => [%{"path" => ^path}]} =
             turn_checkpoint(context, 1)

    assert World.git!(context.repo, ["show", "#{ref}:#{path}"]) =~ "write turn1.ts"
    assert World.git!(context.other, ~w(for-each-ref refs/hal-c2)) == ""
    context
  end

  step "the branch list shows the branches of {string}", %{args: ["shop"]} = context do
    git(context, ~w(branch shop-only))
    {reply, context} = World.call(context, "vcs.listRefs", %{"cwd" => context.cwd})
    assert {:ok, %{"isRepo" => true, "refs" => refs}} = reply
    assert refs |> Enum.map(& &1["name"]) |> Enum.sort() == ["main", "shop-only"]
    context
  end

  step "the user set git to suppress blank context lines in the project", context do
    World.git!(context.cwd, ["config", "diff.suppressBlankEmpty", "true"])
    context
  end

  step "turn {int} changed a line of {string} that follows a blank line",
       %{args: [n, path]} = context do
    World.commit!(context.cwd, %{path => "if (total) {\n\n  pay(total)\n}\n"}, "Add a blank line")
    file = Path.join(context.cwd, path)

    edit = fn ->
      File.write!(file, String.replace(File.read!(file), "pay(total)", "pay(total + tax)"))
    end

    put_in(context, [:turns, n], {"say hello", edit})
  end

  step "the blank line is shown as context and the changed line keeps its line number",
       context do
    lines = String.split(patch(context), "\n")
    hunk = Enum.drop_while(lines, &(not String.starts_with?(&1, "@@")))
    assert [header | body] = hunk
    [_, new_start] = Regex.run(~r/\+(\d+)/, header)
    # The blank line is a context line (one leading space), never an empty line.
    body = Enum.reverse(Enum.drop_while(Enum.reverse(body), &(&1 == "")))
    assert " " in body
    refute "" in body

    {line_no, _} =
      Enum.reduce_while(body, {String.to_integer(new_start), false}, fn line, {no, _} ->
        cond do
          String.starts_with?(line, "+") and line =~ "pay(total + tax)" -> {:halt, {no, true}}
          String.starts_with?(line, "-") -> {:cont, {no, false}}
          true -> {:cont, {no + 1, false}}
        end
      end)

    assert line_no == 3
    context
  end

  step "turn {int}'s changes are shown", %{args: [n]} = context do
    diff = patch(context)
    assert diff =~ "+++ b/old#{n}.ts"
    refute diff =~ "old#{n - 1}.ts"
    context
  end

  defp await_running(id, ordinal) do
    running? =
      HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
      |> HalC2.StreamState.list("run")
      |> Enum.any?(&(&1["ordinal"] == ordinal and &1["status"] == "running"))

    unless running? do
      receive do
        {:hal_c2_stream, ^id, _} -> await_running(id, ordinal)
      after
        10_000 -> flunk("turn #{ordinal} never started")
      end
    end
  end

  # Commits the whole checkout to `ref` through a scratch index, as a checkpoint does.
  defp snapshot!(cwd, ref) do
    index =
      Path.join(System.tmp_dir!(), "hal-c2-import-index-#{System.unique_integer([:positive])}")

    env = [{"GIT_INDEX_FILE", index}]

    try do
      {_, 0} = System.cmd("git", ~w(add -A), cd: cwd, env: env)
      {tree, 0} = System.cmd("git", ~w(write-tree), cd: cwd, env: env)
      {commit, 0} = System.cmd("git", ["commit-tree", String.trim(tree), "-m", ref], cd: cwd)
      World.git!(cwd, ["update-ref", ref, String.trim(commit)])
    after
      File.rm(index)
    end
  end

  defp node_events(id, project, scope, refs, cwd) do
    thread = %{"id" => id, "title" => "Tax work", "projectId" => project}

    scope_entity = %{
      "id" => scope,
      "threadId" => id,
      "kind" => "root_run",
      "cwd" => cwd
    }

    turns =
      for {ordinal, ref} <- refs, ordinal > 0 do
        run = %{
          "id" => "run-#{ordinal}",
          "threadId" => id,
          "ordinal" => ordinal,
          "status" => "completed"
        }

        checkpoint = %{
          "id" => HalC2.Checkpoint.checkpoint_id(scope, ordinal),
          "threadId" => id,
          "scopeId" => scope,
          "runId" => run["id"],
          "appRunOrdinal" => ordinal,
          "ordinalWithinScope" => ordinal,
          "ref" => ref,
          "status" => "ready",
          "files" => []
        }

        [{"thread", id, "run.updated", run}, {"thread", id, "checkpoint.captured", checkpoint}]
      end

    [
      {"thread", id, "thread.created", thread},
      {"thread", id, "checkpoint-scope.created", scope_entity}
      | List.flatten(turns)
    ]
  end

  defp write_node_log(path, events) do
    alias Exqlite.Sqlite3
    {:ok, db} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(db, """
      CREATE TABLE orchestration_events (
        sequence INTEGER PRIMARY KEY AUTOINCREMENT, aggregate_kind TEXT, stream_id TEXT,
        event_type TEXT, payload_json TEXT, occurred_at TEXT, application_event_version INTEGER)
      """)

    {:ok, stmt} =
      Sqlite3.prepare(
        db,
        "INSERT INTO orchestration_events (aggregate_kind, stream_id, event_type, payload_json, occurred_at, application_event_version) VALUES (?1, ?2, ?3, ?4, ?5, 2)"
      )

    for {agg, stream, type, payload} <- events do
      :ok =
        Sqlite3.bind(stmt, [agg, stream, type, JSON.encode!(payload), "2026-09-01T12:00:00.000Z"])

      :done = Sqlite3.step(db, stmt)
    end

    Sqlite3.close(db)
  end
end
