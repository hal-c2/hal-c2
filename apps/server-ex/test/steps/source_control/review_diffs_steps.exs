defmodule HalC2.Steps.SourceControl.ReviewDiffs do
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc.World

  defp write(context, path, content) do
    file = Path.join(context.cwd, path)
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, content)
  end

  defp git(context, args), do: World.git!(context.cwd, args)

  defp review(context, extra \\ %{}) do
    {reply, context} =
      World.call(context, "review.getDiffPreview", Map.put(extra, "cwd", context.cwd))

    Map.put(context, :reply, reply)
  end

  defp source(context, kind) do
    assert {:ok, %{"sources" => sources}} = context.reply
    Enum.find(sources, &(&1["kind"] == kind)) || flunk("no #{kind} source in #{inspect(sources)}")
  end

  defp stats(context, kind), do: Map.new(source(context, kind)["files"], &{&1["path"], &1})

  defp contents(context) do
    assert {:ok, %{"oldContents" => old, "newContents" => new}} = context.reply
    {old, new}
  end

  step "the user changed {string} and created the untracked {string}",
       %{args: [changed, created]} = context do
    World.commit!(context.cwd, %{changed => "one\ntwo\n"}, "Add #{changed}")
    write(context, changed, "one\n2\nthree\n")
    write(context, created, "a\nb\nc\n")

    Map.put(context, :expected, %{
      changed => {2, 1},
      created => {3, 0}
    })
  end

  step "the thread works in a new worktree under the HAL-C2 home", context do
    path = elem(HalC2.Vcs.worktree_path(context.cwd, "tax-rates"), 1)
    assert String.starts_with?(path, HalC2.Paths.data_dir())
    refute String.starts_with?(path, context.cwd <> "/")
    git(context, ["worktree", "add", "-q", "-b", "tax-rates", path])

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "threadId" => World.thread_id(context, context.thread_title),
        "worktreePath" => path,
        "branch" => "tax-rates"
      })

    context = %{context | cwd: path}
    write(context, "src/tax.ts", "a\nb\n")
    context
  end

  step "the worktree's changes are in the diff", context do
    assert %{"src/tax.ts" => %{"additions" => 2}} = stats(context, "working-tree")
    context
  end

  step "the user reviews the working tree", context do
    review(context)
  end

  step "both files are in the diff with their line counts", context do
    files = stats(context, "working-tree")

    for {path, {additions, deletions}} <- context.expected do
      assert %{"additions" => ^additions, "deletions" => ^deletions} = files[path],
             "#{path}: #{inspect(files)}"
    end

    context
  end

  step "the user staged {string} and left {string} untracked",
       %{args: [staged, untracked]} = context do
    World.commit!(context.cwd, %{staged => "one\n"}, "Add #{staged}")
    write(context, staged, "two\n")
    git(context, ["add", staged])
    write(context, untracked, "new\n")
    context
  end

  step "{string} is still the only staged file afterwards", %{args: [staged]} = context do
    # The review saw the untracked file, through its own scratch index...
    assert Map.has_key?(stats(context, "working-tree"), "src/tax.ts")
    # ...and the user's index is as it was.
    assert git(context, ~w(diff --cached --name-only)) == staged
    assert git(context, ~w(status --porcelain -- src/tax.ts)) == "?? src/tax.ts"
    context
  end

  step "{string} has {int} commits on top of {string}", %{args: [branch, n, base]} = context do
    assert git(context, ~w(branch --show-current)) == branch

    files =
      for i <- 1..n do
        path = "src/step#{i}.ts"
        World.commit!(context.cwd, %{path => "export const step = #{i}\n"}, "Step #{i}")
        path
      end

    assert git(context, ["rev-list", "--count", "#{base}..HEAD"]) == "#{n}"
    Map.put(context, :branch_files, files)
  end

  step "the user reviews the branch against {string}", %{args: [base]} = context do
    context |> review(%{"baseRef" => base}) |> Map.put(:base, base)
  end

  step "the diff shows every change the {int} commits made", %{args: [n]} = context do
    source = source(context, "branch-range")
    assert source["baseRef"] == context.base
    assert length(context.branch_files) == n
    assert Enum.sort(Map.keys(stats(context, "branch-range"))) == Enum.sort(context.branch_files)

    for path <- context.branch_files do
      assert source["diff"] =~ "+++ b/#{path}"
      assert %{"additions" => 1, "deletions" => 0} = stats(context, "branch-range")[path]
    end

    context
  end

  step "the only change in {string} is re-indentation", %{args: [path]} = context do
    World.commit!(context.cwd, %{path => "if (a) {\n  pay()\n}\n"}, "Add #{path}")
    write(context, path, "if (a) {\n      pay()\n}\n")
    assert git(context, ["diff", "--numstat", "--", path]) =~ ~r/^1\t1\t/
    context
  end

  step "the user reviews the working tree hiding whitespace changes", context do
    review(context, %{"ignoreWhitespace" => true})
  end

  step "{string} shows no changed lines", %{args: [path]} = context do
    source = source(context, "working-tree")

    case stats(context, "working-tree")[path] do
      nil -> :ok
      stat -> assert %{"additions" => 0, "deletions" => 0} = stat
    end

    refute source["diff"] =~ ~r/^[+-]\s+pay\(\)/m
    context
  end

  step "the working tree changes {int} files", %{args: [n]} = context do
    paths = for i <- 1..n, do: "gen/file#{i}.ts"
    for path <- paths, do: write(context, path, "export const value = 'before'\n")
    git(context, ["add", "gen"])
    git(context, ["commit", "-q", "-m", "Generated files"])
    for path <- paths, do: write(context, path, "export const value = 'after'\n")
    Map.put(context, :changed_paths, paths)
  end

  step "the diff says it was truncated", context do
    source = source(context, "working-tree")
    assert source["truncated"] == true
    assert String.ends_with?(source["diff"], "[truncated]")
    context
  end

  step "the line counts of every changed file are still reported", context do
    files = stats(context, "working-tree")
    assert map_size(files) == length(context.changed_paths)

    for path <- context.changed_paths,
        do: assert(%{"additions" => 1, "deletions" => 1} = files[path])

    context
  end

  # A path with an extension; mcp-server's `"<thread>" was deleted` takes the rest.
  step ~r/^"(?<file>[^"]*\.[^"]*)" was (?<change>changed|added|deleted|renamed without changes|renamed and changed)$/,
       %{args: [path, change]} = context do
    old_path = String.replace_suffix(path, ".ts", "_old.ts")

    {old, new} =
      case change do
        "changed" ->
          World.commit!(context.cwd, %{path => "old\n"}, "Add #{path}")
          write(context, path, "new\n")
          {"old\n", "new\n"}

        "added" ->
          write(context, path, "new\n")
          {"", "new\n"}

        "deleted" ->
          World.commit!(context.cwd, %{path => "old\n"}, "Add #{path}")
          File.rm!(Path.join(context.cwd, path))
          {"old\n", ""}

        "renamed without changes" ->
          World.commit!(context.cwd, %{old_path => "same\n"}, "Add #{old_path}")
          git(context, ["mv", old_path, path])
          {"same\n", "same\n"}

        "renamed and changed" ->
          body = Enum.map_join(1..10, &"line #{&1}\n")
          World.commit!(context.cwd, %{old_path => body}, "Add #{old_path}")
          git(context, ["mv", old_path, path])
          write(context, path, body <> "line 11\n")
          {body, body <> "line 11\n"}
      end

    Map.put(context, :sides, {old, new})
  end

  step "the old and new contents are shown", context do
    assert contents(context) == context.sides
    {old, new} = context.sides
    assert old != "" and new != "" and old != new
    context
  end

  step "only the new contents are shown", context do
    assert context.change_type == "new"
    assert {"", new} = contents(context)
    assert new == elem(context.sides, 1)
    context
  end

  step "only the old contents are shown", context do
    assert context.change_type == "deleted"
    assert {old, ""} = contents(context)
    assert old == elem(context.sides, 0)
    context
  end

  step "the contents are shown once under both names", context do
    assert context.change_type == "rename-pure"
    {old, new} = contents(context)
    assert old == new and old == elem(context.sides, 0)
    context
  end

  step "{string} changed", %{args: [path]} = context do
    World.commit!(context.cwd, %{path => <<0x89, "PNG", 0, 1, 2>>}, "Add #{path}")
    write(context, path, <<0x89, "PNG", 0, 3, 4>>)
    context
  end

  step "the user is told the file cannot be shown", context do
    assert {:error, _, %{"detail" => detail}} = context.reply
    assert detail =~ "Cannot expand binary file"
    context
  end

  step "the user expands a file of the branch review without naming the base", context do
    {reply, context} =
      World.call(context, "review.getDiffFileContents", %{
        "cwd" => context.cwd,
        "sourceKind" => "branch-range",
        "changeType" => "change",
        "baseRef" => nil,
        "headRef" => "feature/tax",
        "oldPath" => "README.md",
        "newPath" => "README.md"
      })

    Map.put(context, :reply, reply)
  end

  step "a client asks to review {string}", %{args: [cwd]} = context do
    review(Map.put(context, :cwd, cwd)) |> Map.put(:cwd, context.cwd)
  end

  # --- an edit Git could take for unchanged ------------------------------------------

  # A whole second in the past, so the copy the review makes is newer than it.
  @racy 1_700_000_000

  step "{string} was committed within the second the index was last written",
       %{args: [path]} = context do
    # The clock's resolution must not decide it: ctime is not consulted, as with
    # `core.trustctime` off, and every timestamp is set by hand.
    git(context, ~w(config core.trustctime false))
    write(context, path, "before\n")
    File.touch!(Path.join(context.cwd, path), @racy)
    git(context, ["add", path])
    git(context, ["commit", "-q", "-m", "Add #{path}"])
    index = Path.join(context.cwd, ".git/index")
    File.touch!(index, @racy)
    Map.put(context, :index, {File.read!(index), File.stat!(index, time: :posix).mtime})
  end

  step "the user created the untracked {string}", %{args: [path]} = context do
    write(context, path, "new\n")
    context
  end

  step "the user rewrites {string} within that same second, to the same size with different content",
       %{args: [path]} = context do
    write(context, path, "after!\n")
    File.touch!(Path.join(context.cwd, path), @racy)
    context
  end

  step "the review shows the newest content of {string}", %{args: [path]} = context do
    source = source(context, "working-tree")
    assert %{"additions" => 1, "deletions" => 1} = stats(context, "working-tree")[path]
    assert source["diff"] =~ "-before"
    assert source["diff"] =~ "+after!"
    context
  end

  step "the user's index is as it was", context do
    index = Path.join(context.cwd, ".git/index")
    assert {File.read!(index), File.stat!(index, time: :posix).mtime} == context.index
    context
  end

  # --- repositories set up unusually -------------------------------------------------

  step "the user set git to show diffs without path prefixes in {string}",
       %{args: [_title]} = context do
    git(context, ~w(config diff.noprefix true))
    git(context, ~w(config diff.mnemonicPrefix true))
    context
  end

  step "{string} has an uncommitted change", %{args: [path]} = context do
    World.commit!(context.cwd, %{path => "one\n"}, "Add #{path}")
    write(context, path, "one\ntwo\n")
    context
  end

  step "{string} is shown as one file with its change", %{args: [path]} = context do
    assert %{^path => %{"additions" => 1, "deletions" => 0}} = stats(context, "working-tree")
    diff = source(context, "working-tree")["diff"]
    assert diff =~ "diff --git a/#{path} b/#{path}\n"
    assert diff =~ "+++ b/#{path}\n"
    context
  end

  step "{string} holds a staged {string} and an untracked {string}",
       %{args: [title, staged, untracked]} = context do
    root = World.project(context, title).root
    File.write!(Path.join(root, staged), "staged\n")
    World.git!(root, ["add", staged])
    File.write!(Path.join(root, untracked), "untracked\n")
    context
  end

  step "the user reviews the working tree of {string}", %{args: [title]} = context do
    # A thread title reviews its worktree; a project title its checkout.
    root =
      if (context[:threads] || %{})[title] && context[:worktree],
        do: context.worktree,
        else: World.project(context, title).root

    review(%{context | cwd: root}) |> Map.put(:cwd, context.cwd)
  end

  step "the changes in that worktree are shown", context do
    assert %{"src/worktree-change.ts" => %{"additions" => 1}} = stats(context, "working-tree")
    context
  end

  step "{string} and {string} are both shown as new files", %{args: paths} = context do
    source = source(context, "working-tree")
    assert Enum.sort(Map.keys(stats(context, "working-tree"))) == Enum.sort(paths)

    for path <- paths do
      assert %{"additions" => 1, "deletions" => 0} = stats(context, "working-tree")[path]
      assert source["diff"] =~ ~r{diff --git a/#{path} b/#{path}\nnew file mode}
    end

    context
  end

  step "the branch comparison has no files", context do
    assert source(context, "branch-range")["files"] == []
    context
  end

  # --- folders the MC cannot review --------------------------------------------------

  step "the thread's folder is not under version control", context do
    File.rm_rf!(Path.join(context.cwd, ".git"))
    context
  end

  step "the review lists no sources to compare", context do
    assert {:ok, %{"sources" => []}} = context.reply
    context
  end

  step "no error is shown", context do
    assert {:ok, _} = context.reply
    context
  end

  # Jujutsu without a Git checkout beside it.
  step "the thread's folder is managed by a version control other than git that cannot preview changes",
       context do
    File.rm_rf!(Path.join(context.cwd, ".git"))
    File.mkdir_p!(Path.join(context.cwd, ".jj/repo"))
    context
  end

  step "the user is told {string} with the version control's own name",
       %{args: [message]} = context do
    assert {:error, _, %{"detail" => detail, "kind" => "jj"}} = context.reply
    assert detail == String.replace(message, "<kind>", "jj")
    context
  end

  step "the user expands the unchanged lines of {string}", %{args: [path]} = context do
    {reply, context} =
      if context[:root_commit] do
        # A pull request's root commit (`pull-request-review.feature`): the file
        # is new in that commit, so it has no old side to ask for.
        World.call(
          context,
          "pullRequests.diffFileContents",
          Map.merge(context.pr_ref, %{
            "commit" => context.root_commit,
            "changeType" => "new",
            "oldPath" => path,
            "newPath" => path
          })
        )
      else
        World.call(context, "review.getDiffFileContents", %{
          "cwd" => context.cwd,
          "sourceKind" => "working-tree",
          "changeType" => "change",
          "oldPath" => path,
          "newPath" => path
        })
      end

    Map.put(context, :reply, reply)
  end

  # --- which folders may be reviewed -------------------------------------------------

  step ~r/^a client asks for (?<request>a review|the contents of a file) for a folder (?<place>.+)$/,
       %{args: [request, place]} = context do
    cwd = folder(context, place)

    {reply, context} =
      case request do
        "a review" ->
          World.call(context, "review.getDiffPreview", %{"cwd" => cwd})

        "the contents of a file" ->
          World.call(context, "review.getDiffFileContents", %{
            "cwd" => cwd,
            "sourceKind" => "working-tree",
            "changeType" => "change",
            "oldPath" => "README.md",
            "newPath" => "README.md"
          })
      end

    # The shared "it is refused with" step also reads the CLI's log; nothing ran.
    log = Path.join(context.mc.home, "empty-cli.log")
    File.write!(log, "")
    context |> Map.put(:reply, reply) |> Map.put(:cli, %{log: log})
  end

  step "the review is returned", context do
    assert {:ok, %{"sources" => [_ | _]}} = context.reply
    context
  end

  step "the contents are returned", context do
    assert {:ok, %{"oldContents" => old, "newContents" => new}} = context.reply
    assert old =~ "# " and new =~ "# "
    context
  end

  # --- untracked files that are slow, too many or outside a sparse checkout -------

  # Not 90,000 files: the listing's cap is lowered to fit a handful.
  step ~r/^"(?<project>[^"]+)" has changes to tracked files and about [\d,]+ untracked files not ignored$/,
       context do
    World.put_app_env(:review_untracked_listing_max, 64)
    World.commit!(context.cwd, %{"src/cart.ts" => "one\ntwo\n"}, "Add the cart")
    write(context, "src/cart.ts", "one\n2\n")
    for i <- 1..20, do: write(context, "node_modules/pkg-#{i}/index.js", "x\n")
    context
  end

  step "the user opens the diff of the working tree", context do
    review(context)
  end

  step "the tracked changes are shown and the diff says it is incomplete", context do
    source = source(context, "working-tree")
    assert source["diff"] =~ "+2"
    refute source["diff"] =~ "node_modules"
    assert source["truncated"] == true
    # Statistics without the untracked files would not cover every change.
    refute Map.has_key?(source, "files")
    context
  end

  step "the change totals say there are too many untracked files to count", context do
    source = source(context, "working-tree")
    refute Map.has_key?(source, "files")
    assert source["tooManyUntracked"] == true
    # Only the working tree has untracked files.
    refute Map.has_key?(source(context, "branch-range"), "tooManyUntracked")

    # Listed whole, they are counted and the totals are back.
    World.put_app_env(:review_untracked_listing_max, 1024 * 1024)
    counted = source(review(context), "working-tree")
    refute Map.has_key?(counted, "tooManyUntracked")
    assert Enum.count(counted["files"], &(&1["path"] =~ "node_modules/")) == 20
    context
  end

  step "{string} is a sparse checkout that leaves out the folder {string}",
       %{args: [_project, folder]} = context do
    World.commit!(
      context.cwd,
      %{"src/cart.ts" => "one\ntwo\n", "#{folder}/guide.md" => "guide\n"},
      "Add the cart and its guide"
    )

    git(context, ~w(sparse-checkout set --cone src))
    refute File.exists?(Path.join(context.cwd, "#{folder}/guide.md"))
    # The user's own staged change, which the review must leave staged.
    write(context, "src/staged.ts", "staged\n")
    git(context, ~w(add src/staged.ts))
    context
  end

  step "the agent changed {string} and created the untracked {string}",
       %{args: [changed, created]} = context do
    write(context, changed, "one\n2\nthree\n")
    write(context, created, "a\nb\n")
    context
  end

  step "the change to {string} and the new {string} are shown",
       %{args: [changed, created]} = context do
    files = stats(context, "working-tree")
    assert %{"additions" => 2, "deletions" => 1} = files[changed]
    assert %{"additions" => 2, "deletions" => 0} = files[created]
    assert source(context, "working-tree")["diff"] =~ "+++ b/#{created}"
    context
  end

  step "the sparse checkout and the user's own staged changes are left as they were",
       context do
    assert git(context, ~w(sparse-checkout list)) == "src"
    assert git(context, ~w(diff --cached --name-only)) == "src/staged.ts"
    assert git(context, ~w(status --porcelain --untracked-files=all)) =~ "?? docs/new.md"
    refute File.exists?(Path.join(context.cwd, "docs/guide.md"))
    context
  end

  # The untracked folder's .gitignore is a pipe: listing untracked files waits on it
  # until a step writes to it, while tracked diffs never read it.
  step "finding the untracked files of {string} takes a long time", context do
    World.commit!(context.cwd, %{"src/cart.ts" => "one\ntwo\n"}, "Add the cart")
    write(context, "src/cart.ts", "one\n2\n")
    write(context, "docs/new.md", "a\nb\n")
    pipe = Path.join(context.cwd, "docs/.gitignore")
    {_, 0} = System.cmd("mkfifo", [pipe])
    gate = Path.join(git(context, ~w(rev-parse --absolute-git-dir)), "slow-listing")
    File.ln!(pipe, gate)
    Map.put(context, :listing_gate, gate)
  end

  step "the user opens Changes", context do
    {reply, context} =
      World.call(context, "review.getDiffPreview", %{"cwd" => context.cwd, "trackedOnly" => true})

    # The complete read follows at once; its answer waits for the untracked files.
    id = System.unique_integer([:positive])
    payload = %{"cwd" => context.cwd}

    client =
      HalC2.Test.Mc.rpc(
        World.client(context),
        context.mc.environment,
        id,
        "review.getDiffPreview",
        payload
      )

    context |> World.put_client(client) |> Map.merge(%{reply: reply, complete_id: id})
  end

  step "the tracked changed files are listed with their totals", context do
    source = source(context, "working-tree")
    assert source["truncated"] == false

    assert [%{"path" => "src/cart.ts", "additions" => 1, "deletions" => 1}] =
             source["files"]

    context
  end

  step "the untracked files join the same list once they are found", context do
    # Later reads find a plain .gitignore; the waiting one is let through the pipe.
    ignore = Path.join(context.cwd, "docs/.gitignore")
    File.write!(ignore <> ".new", ".gitignore\n")
    File.rename!(ignore <> ".new", ignore)
    # Opened for reading too, so it never waits for a reader that is not there.
    {:ok, gate} = File.open(context.listing_gate, [:read, :write])
    IO.binwrite(gate, ".gitignore\n")
    File.close(gate)

    {frame, client} =
      HalC2.Test.Mc.await(World.client(context), HalC2.Test.Mc.reply?(context.complete_id))

    context = World.put_client(context, client) |> Map.put(:reply, {:ok, frame["result"]})
    files = stats(context, "working-tree")
    assert Map.keys(files) == ["docs/new.md", "src/cart.ts"]
    assert %{"additions" => 2} = files["docs/new.md"]
    context
  end

  # --- git settings, nested repositories and odd files --------------------------------

  step "the user set git to suppress blank context lines in {string}",
       %{args: [_title]} = context do
    git(context, ~w(config diff.suppressBlankEmpty true))
    context
  end

  step "{string} changed a line that follows a blank line", %{args: [path]} = context do
    body = "if (total) {\n\n  pay(total)\n}\n"
    World.commit!(context.cwd, %{path => body}, "Add #{path}")
    write(context, path, String.replace(body, "pay(total)", "pay(total + tax)"))
    # Git, asked as the user would, writes the blank line empty.
    assert git(context, ["diff", "--", path]) =~ " if (total) {\n\n-"
    context
  end

  step "the user set git to show submodule changes as a log of their commits in {string}",
       %{args: [_title]} = context do
    git(context, ~w(config diff.submodule log))
    context
  end

  step "the submodule {string} now points at another commit", %{args: [path]} = context do
    module = nested(context, path)
    old = commit(module, "One")

    write(context, ".gitmodules", """
    [submodule "#{path}"]
    \tpath = #{path}
    \turl = https://example.invalid/ui.git
    """)

    git(context, ["add", ".gitmodules", path])
    git(context, ["commit", "-q", "-m", "Add the submodule"])
    new = commit(module, "Two")
    assert git(context, ["diff", "--", path]) =~ ~r/^Submodule #{Regex.escape(path)} /
    Map.put(context, :moved, {old, new})
  end

  step "the user unstaged {string} with it still on disk and staged a near copy {string}",
       %{args: [old, new]} = context do
    body = Enum.map_join(1..20, &"line #{&1}\n")
    World.commit!(context.cwd, %{old => body}, "Add #{old}")
    git(context, ["rm", "-q", "--cached", old])
    write(context, new, body <> "line 21\n")
    git(context, ["add", new])
    assert File.exists?(Path.join(context.cwd, old))
    context
  end

  step "the user reviews the uncommitted changes", context do
    review(context)
  end

  step "{string} is shown renamed to {string}, not {string} as a new file",
       %{args: [old, new, new]} = context do
    assert [%{"path" => ^new, "previousPath" => ^old, "additions" => 1, "deletions" => 0}] =
             source(context, "working-tree")["files"]

    diff = source(context, "working-tree")["diff"]
    assert diff =~ "rename from #{old}\nrename to #{new}\n"
    refute diff =~ "new file mode"
    context
  end

  @bom "\uFEFF"

  step ~r/^"(?<path>[^"]+)" (?<change>gained|lost) its UTF-8 byte-order mark and nothing else$/,
       %{args: [path, change]} = context do
    {old, new} =
      case change do
        "gained" -> {"note\n", @bom <> "note\n"}
        "lost" -> {@bom <> "note\n", "note\n"}
      end

    World.commit!(context.cwd, %{path => old}, "Add #{path}")
    write(context, path, new)
    context
  end

  step "the user expands {string} in the working tree diff", %{args: [path]} = context do
    expand(context, path)
  end

  step ~r/^the (?<side>old|new) side (?<starts>starts with|does not start with) the byte-order mark$/,
       %{args: [side, starts]} = context do
    {old, new} = contents(context)
    text = if side == "old", do: old, else: new
    assert text == if(starts == "starts with", do: @bom <> "note\n", else: "note\n")
    context
  end

  step "the project contains ordinary tracked edits alongside an untracked nested repository with no commits yet",
       context do
    World.commit!(context.cwd, %{"src/cart.ts" => "one\ntwo\n"}, "Add the cart")
    write(context, "src/cart.ts", "one\n2\nthree\n")
    write(context, "src/new.ts", "new\n")
    module = nested(context, "scaffold")
    File.write!(Path.join(module, "main.ts"), "main\n")
    context
  end

  step "the user opens the review diff or checks the Changes totals", context do
    {status, context} = World.call(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
    context |> review() |> Map.put(:status, status)
  end

  step "the review diff and totals load cleanly for the project's tracked changes", context do
    source = source(context, "working-tree")
    assert source["truncated"] == false

    # The other untracked files are not lost beside it.
    assert %{
             "src/cart.ts" => %{"additions" => 2, "deletions" => 1},
             "src/new.ts" => %{"additions" => 1, "deletions" => 0}
           } = files = stats(context, "working-tree")

    assert map_size(files) == 2
    assert source["diff"] =~ "+++ b/src/cart.ts\n"
    # The branch's own totals count from "origin/main", which has no cart.
    assert {:ok, %{"workingTree" => tree, "branchChanges" => branch}} = context.status
    assert %{"insertions" => 3, "deletions" => 1} = tree
    assert %{"baseRef" => "origin/main", "insertions" => 4, "deletions" => 0} = branch
    context
  end

  step "the changes are too large for the diff to carry every file's patch", context do
    line = String.duplicate("x", 99) <> "\n"
    for i <- 1..4, do: write(context, "src/big#{i}.ts", String.duplicate(line, 400))
    context
  end

  step "{string} is an untracked nested git repository with commits",
       %{args: [path]} = context do
    Map.put(context, :nested_head, context |> nested(path) |> commit("One"))
  end

  # As a client does when the diff it holds has a file's counts but not its patch.
  step "the user opens {string} in the diff", %{args: [path]} = context do
    context = review(context)
    source = source(context, "working-tree")
    assert source["truncated"] == true
    refute source["diff"] =~ path
    assert %{"previousPath" => previous} = stats(context, "working-tree")[path]

    review(context, %{
      "file" => %{"path" => path, "previousPath" => previous, "sourceKind" => "working-tree"}
    })
    |> Map.put(:opened, path)
  end

  step "its entry shows the repository's commit as a new subproject", context do
    source = source(context, "working-tree")
    assert source["truncated"] == false
    assert [%{"path" => path, "additions" => 1, "deletions" => 0}] = source["files"]
    assert path == context.opened
    assert source["diff"] =~ "new file mode 160000\n"
    assert source["diff"] =~ "+++ b/#{path}\n@@ -0,0 +1 @@\n"
    assert source["diff"] =~ "+Subproject commit #{context.nested_head}"
    context
  end

  step ~r/^a tracked file has the Git "ident" attribute and an expanded "\$Id: \.\.\. \$" keyword in the working tree$/,
       context do
    path = "src/version.ts"
    committed = "// $Id$\none\ntwo\nthree\nfour\nfive\nsix\n"

    World.commit!(
      context.cwd,
      %{".gitattributes" => "#{path} ident\n", path => committed},
      "Add #{path}"
    )

    # Git expands the keyword as it checks the file out.
    file = Path.join(context.cwd, path)
    File.rm!(file)
    git(context, ["checkout", "--", path])
    assert File.read!(file) =~ ~r/^\/\/ \$Id: [0-9a-f]+ \$\none\n/
    File.write!(file, String.replace(File.read!(file), "six", "6"))
    Map.put(context, :ident, {path, committed})
  end

  step "the user expands unchanged lines beside that keyword in the review diff", context do
    context = review(context)
    {path, _} = context.ident
    context |> Map.put(:diff, source(context, "working-tree")["diff"]) |> expand(path)
  end

  step "ident keywords are normalized at the working-tree boundary and the unchanged lines expand cleanly",
       context do
    {_path, committed} = context.ident
    assert contents(context) == {committed, String.replace(committed, "six", "6")}

    # The only change is the edited line; the keyword's is one of the unchanged lines above
    # the hunk, the same on both sides.
    changed = Regex.scan(~r/^[-+](?![-+]).*$/m, context.diff) |> List.flatten()
    assert changed == ["-six", "+6"]
    context
  end

  # A hole takes no room on disk; reading it would still give 300 MB.
  step "a checkout has tracked edits and both small and oversized untracked files", context do
    World.commit!(context.cwd, %{"src/cart.ts" => "one\ntwo\n"}, "Add the cart")
    write(context, "src/cart.ts", "one\n2\n")
    write(context, "small.txt", "small\n")
    {:ok, file} = :file.open(Path.join(context.cwd, "huge.bin"), [:write, :raw])
    {:ok, _} = :file.position(file, 300 * 1024 * 1024)
    :ok = :file.truncate(file)
    :ok = :file.close(file)
    context
  end

  step "the user reviews changes", context do
    review(context)
  end

  step "the ordinary changes appear with an omission notice for the oversized file", context do
    source = source(context, "working-tree")
    assert source["diff"] =~ "+++ b/src/cart.ts\n"
    assert source["diff"] =~ "+++ b/small.txt\n"
    refute source["diff"] =~ "huge.bin"
    # What the clients' notice of an incomplete diff is drawn from: no counts, as they
    # would not cover the file.
    assert source["truncated"] == true
    refute Map.has_key?(source, "files")
    context
  end

  step "changes include an untracked file and a deleted file", context do
    World.commit!(context.cwd, %{"src/zz-gone.ts" => "gone\n"}, "Add a file")
    File.rm!(Path.join(context.cwd, "src/zz-gone.ts"))
    write(context, "src/zz-new.ts", "new\n")
    # Enough before them that the diff ends before either's patch.
    line = String.duplicate("x", 99) <> "\n"
    for i <- 1..4, do: write(context, "src/big#{i}.ts", String.duplicate(line, 400))
    context
  end

  step "the user opens Changes before either patch loads", context do
    context = review(context)
    refute source(context, "working-tree")["diff"] =~ "src/zz-"
    context
  end

  step "the files already show as added and deleted respectively", context do
    files = stats(context, "working-tree")
    assert %{"changeType" => "new", "additions" => 1} = files["src/zz-new.ts"]
    assert %{"changeType" => "deleted", "deletions" => 1} = files["src/zz-gone.ts"]
    context
  end

  # The full contents of both sides of a working tree change.
  defp expand(context, path) do
    {reply, context} =
      World.call(context, "review.getDiffFileContents", %{
        "cwd" => context.cwd,
        "sourceKind" => "working-tree",
        "changeType" => "change",
        "oldPath" => path,
        "newPath" => path
      })

    Map.put(context, :reply, reply)
  end

  # A repository of its own inside the checkout, without a commit.
  defp nested(context, path) do
    dir = Path.join(context.cwd, path)
    File.mkdir_p!(dir)
    World.git!(dir, ~w(init -q -b main))
    dir
  end

  defp commit(dir, message) do
    World.git!(dir, ["commit", "-q", "--allow-empty", "-m", message])
    World.git!(dir, ~w(rev-parse HEAD))
  end

  # A repository with one commit, in `place`.
  defp folder(context, "inside the MC's worktrees folder") do
    root =
      Path.join([
        HalC2.Paths.data_dir(),
        "worktrees",
        "shop",
        "review-#{System.unique_integer([:positive])}"
      ])

    File.mkdir_p!(Path.dirname(root))
    git(context, ["worktree", "add", "-q", "-b", Path.basename(root), root])
    root
  end

  defp folder(context, "outside the MC's projects and worktrees"),
    do: World.git_repo(context, "elsewhere")

  defp folder(context, "reached through a link out of the MC's projects") do
    link = Path.join(context.cwd, "elsewhere")
    File.ln_s!(World.git_repo(context, "elsewhere"), link)
    link
  end

  # --- one commit ----------------------------------------------------------------------------

  # Picking from the list and drawing the diff are the client's (`@backlog-<surface>`): the MC
  # lists the commits and answers the picked one's diff.
  step "the user picks the second of those commits in the diff", context do
    {%{"commits" => commits, "truncated" => false}, context} =
      World.call!(context, "review.getBranchCommits", %{"cwd" => context.cwd})

    assert Enum.map(commits, & &1["subject"]) == ["Step 3", "Step 2", "Step 1"]
    picked = Enum.at(commits, 1)
    assert picked["authorName"] == git(context, ~w(log -1 --format=%an))
    context |> commit_diff(picked["sha"]) |> Map.put(:picked, picked)
  end

  step "the diff shows only the changes that commit made", context do
    assert {:ok, %{"source" => %{"kind" => "commit", "files" => files} = source}} = context.reply
    assert [%{"path" => "src/step2.ts", "additions" => 1, "deletions" => 0}] = files
    assert source["diff"] =~ "+export const step = 2"
    refute source["diff"] =~ ~r/step[13]/
    context
  end

  step "the commit's hash is shown in the diff's header", context do
    sha = git(context, ~w(rev-parse HEAD~1))
    assert {:ok, %{"commit" => commit, "source" => %{"headRef" => ^sha}}} = context.reply
    assert commit == context.picked
    assert %{"sha" => ^sha, "subject" => "Step 2"} = commit
    context
  end

  defp commit_diff(context, sha) do
    {reply, context} =
      World.call(context, "review.getCommitDiff", %{"cwd" => context.cwd, "sha" => sha})

    Map.put(context, :reply, reply)
  end

  step "the checkout is a shallow clone and {string} is its oldest commit",
       %{args: [name]} = context do
    World.commit!(context.cwd, %{"src/cart.ts" => "one\n"}, "First")
    oldest = World.commit!(context.cwd, %{"src/cart.ts" => "two\n"}, "Oldest")
    World.commit!(context.cwd, %{"src/cart.ts" => "three\n"}, "Newest")
    git(context, ["clone", "-q", "--depth", "2", "file://#{context.cwd}", "shallow"])
    context = %{context | cwd: Path.join(context.cwd, "shallow")}
    assert git(context, ~w(rev-parse --is-shallow-repository)) == "true"
    assert context |> git(~w(rev-list HEAD)) |> String.split("\n") |> List.last() == oldest
    Map.put(context, :commits, %{name => oldest})
  end

  step "a client asks for the diff of {string}", %{args: [name]} = context do
    commit_diff(context, context.commits[name])
  end

  step "the MC refuses it because the commit's parent is missing", context do
    assert {:error, message, %{"_tag" => "ReviewCommitUnavailableError"} = detail} = context.reply
    assert detail["reason"] == "parent-missing"
    assert message =~ "shallow clone"

    # It is that commit alone: the one after it is shown.
    newest = git(context, ~w(rev-parse HEAD))
    assert {:ok, %{"source" => %{"diff" => diff}}} = commit_diff(context, newest).reply
    assert diff =~ "-two\n+three"
    context
  end

  @commit_hosts %{
    "GitHub" => {"git@github.com:acme/shop.git", "https://github.com/acme/shop/commit/"},
    "GitLab" => {"git@gitlab.com:acme/shop.git", "https://gitlab.com/acme/shop/-/commit/"},
    "Forgejo or Gitea" =>
      {"https://git.forge.test:3000/acme/shop.git",
       "https://git.forge.test:3000/acme/shop/commit/"},
    "GitCafe" => {"https://git.cafe/acme/shop.git", "https://git.cafe/acme/shop/commit/"},
    "Bitbucket Cloud" =>
      {"git@bitbucket.org:acme/shop.git", "https://bitbucket.org/acme/shop/commits/"},
    "Azure DevOps" =>
      {"git@ssh.dev.azure.com:v3/acme/web/shop",
       "https://dev.azure.com/acme/web/_git/shop/commit/"}
  }

  step ~r/^the thread's checkout has the commit "(?<name>[^"]+)" and its remote is on (?<host>.+)$/,
       %{args: [name, host]} = context do
    sha = World.commit!(context.cwd, %{"src/linked.ts" => "linked\n"}, "Linked")
    World.commit!(context.cwd, %{"src/later.ts" => "later\n"}, "Later")
    {remote, _url} = Map.fetch!(@commit_hosts, host)
    git(context, ["remote", "set-url", "origin", remote])
    Map.put(context, :commits, %{name => sha})
  end

  # Opening the diff is the client's (`@backlog-<surface>`): it asks the MC what the address
  # is, then for that commit.
  step ~r/^the user clicks a (?<host>.+) link to commit "(?<name>[^"]+)" of that repository$/,
       %{args: [host, name]} = context do
    {_remote, url} = Map.fetch!(@commit_hosts, host)
    sha = context.commits[name]
    context = click(context, url <> sha)
    assert %{"sha" => ^sha, "remote" => "origin"} = context.link
    refute Map.has_key?(context.link, "pullRequestNumber")
    commit_diff(context, context.link["sha"])
  end

  defp click(context, url) do
    {%{"link" => link}, context} =
      World.call!(context, "review.getCommitLink", %{"cwd" => context.cwd, "url" => url})

    Map.merge(context, %{link: link, url: url})
  end

  step "the diff shows commit {string}", %{args: [name]} = context do
    sha = context.commits[name]
    assert {:ok, %{"commit" => %{"sha" => ^sha, "subject" => "Linked"}} = shown} = context.reply
    assert [%{"path" => "src/linked.ts"}] = shown["source"]["files"]
    context
  end

  # A click with a modifier is the client's alone, which opens the address and asks the MC
  # nothing. The MC's part is that saying what a link is opens it nowhere.
  step "the user clicks the link with a modifier held", context do
    click(context, context.url)
  end

  step "the link opens in the browser instead", context do
    HalC2.Test.Mc.ensure(HalC2.Preview)
    thread = World.thread_id(context, context.thread_title)
    {%{"sessions" => []}, context} = World.call!(context, "preview.list", %{"threadId" => thread})
    context
  end

  step "the thread's checkout does not have the commit a link points at", context do
    {remote, url} = @commit_hosts["GitHub"]
    git(context, ["remote", "set-url", "origin", remote])
    sha = String.duplicate("a1b2c3d4", 5)
    Map.merge(context, %{missing: sha, url: url <> sha})
  end

  step "the user clicks the link", context do
    context = click(context, context.url)
    commit_diff(context, context.link["sha"])
  end

  # The setting is the client's; the MC says the commit is not here, apart from any other
  # failure, so the client knows to go by it.
  step "it opens the way links are set to open", context do
    assert context.link["sha"] == context.missing
    refute Map.has_key?(context.link, "pullRequestNumber")

    assert {:error, _message, %{"_tag" => tag, "reason" => "commit-not-found"}} = context.reply
    assert tag == "ReviewCommitUnavailableError"
    context
  end

  step "a pull request's commit opens in that pull request's review instead", context do
    url = "https://github.com/acme/shop/pull/12/commits/#{context.missing}"

    assert click(context, url).link == %{
             "sha" => context.missing,
             "remote" => "origin",
             "repository" => "github.com/acme/shop",
             "pullRequestNumber" => 12
           }

    context
  end

  # --- the automatic base --------------------------------------------------------------------

  step "{string} tracks {string} and {string} is behind it",
       %{args: [default, tracked, behind]} = context do
    [remote, branch] = String.split(tracked, "/", parts: 2)
    reviewed = git(context, ~w(branch --show-current))
    other = Path.join(Path.dirname(context.bare), "#{remote}.git")
    File.mkdir_p!(other)
    World.git!(other, ["init", "-q", "--bare", "-b", branch])
    git(context, ["remote", "add", remote, other])

    git(context, ["checkout", "-q", default])
    World.commit!(context.cwd, %{"src/theirs.ts" => "theirs\n"}, "Theirs")
    git(context, ["push", "-q", "-u", remote, "#{default}:#{branch}"])
    assert git(context, ["rev-list", "--count", "#{behind}..#{tracked}"]) == "1"

    # The branch is cut from there, and remembers the base by its bare name as the MC writes it.
    git(context, ["checkout", "-q", "-B", reviewed, "--no-track", default])
    git(context, ["config", "branch.#{reviewed}.gh-merge-base", default])
    World.commit!(context.cwd, %{"src/mine.ts" => "mine\n"}, "Mine")
    context
  end

  step "the user reviews the branch changes", context do
    review(context)
  end

  step "the diff compares against {string}", %{args: [base]} = context do
    assert %{"baseRef" => ^base, "title" => title} = source(context, "branch-range")
    assert title == "Against #{base}"
    context
  end

  step "commits already on {string} are not counted as changes", %{args: [base]} = context do
    assert Map.keys(stats(context, "branch-range")) == ["src/mine.ts"]

    {%{"commits" => commits}, context} =
      World.call!(context, "review.getBranchCommits", %{"cwd" => context.cwd})

    assert Enum.map(commits, & &1["subject"]) == ["Mine"]

    # The Changes totals beside the diff say the same.
    {status, context} = World.call!(context, "vcs.refreshStatus", %{"cwd" => context.cwd})

    assert status["branchChanges"] == %{"baseRef" => base, "insertions" => 1, "deletions" => 0}
    context
  end
end
