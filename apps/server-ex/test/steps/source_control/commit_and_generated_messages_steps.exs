defmodule HalC2.Steps.SourceControl.CommitAndGeneratedMessages do
  @moduledoc "Steps for `features/source-control/commit-and-generated-messages.feature`."
  use Cucumber.StepDefinition
  import HalC2.Test.Shell, only: [sh: 1]
  import ExUnit.Assertions

  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.Mc.World

  @styles %{
    "Repository conventions" => %{"mode" => "repo_conventions"},
    "Conventional Commits" => %{"mode" => "conventional_commits"},
    "Custom instructions" => %{
      "mode" => "custom",
      "customInstructions" => "Write every subject in Icelandic."
    }
  }

  @instructions %{
    "follow the repository's recent commit subjects and AGENTS.md" => [
      "Follow the repository's established commit message style",
      "Recent commit subjects from this repository:",
      "Local AGENTS.md:"
    ],
    "use Conventional Commits with the narrowest accurate type" => [
      "Use Conventional Commits",
      "Prefer the narrowest accurate type"
    ],
    "follow the user's own instructions" => ["Write every subject in Icelandic."],
    "follow the repository's pull request style, recent subjects and AGENTS.md" => [
      "Follow the repository's established change request title and body style",
      "Recent commit subjects from this repository:",
      "Local AGENTS.md:"
    ],
    "keep the title concise without forcing Conventional Commit syntax" => [
      "Keep the change request title concise.",
      "Do not force Conventional Commit syntax"
    ]
  }

  defp commit(context, input) do
    {events, context} = World.git_action(context, context.cwd, input["action"] || "commit", input)
    Map.put(context, :git_events, events)
  end

  defp result(context) do
    last = List.last(context.git_events)
    assert last["kind"] == "action_finished", "the action failed: #{inspect(last)}"
    last["result"]
  end

  defp head_files(cwd),
    do: cwd |> World.git!(~w(show --name-only --format= HEAD)) |> String.split("\n", trim: true)

  defp subject(cwd, ref \\ "HEAD"), do: World.git!(cwd, ["log", "-1", "--format=%s", ref])

  step "the user has changed {string} and {string}", %{args: [first, second]} = context do
    for path <- [first, second] do
      File.mkdir_p!(Path.dirname(Path.join(context.cwd, path)))

      File.write!(
        Path.join(context.cwd, path),
        "export const #{Path.rootname(Path.basename(path))} = 1\n"
      )
    end

    Map.merge(context, %{
      changed: [first, second],
      head_before: World.git!(context.cwd, ~w(rev-parse HEAD))
    })
  end

  step "the user commits with the message {string}", %{args: [message]} = context do
    commit(context, %{"commitMessage" => message})
  end

  step "a commit {string} holds both files", %{args: [message]} = context do
    assert subject(context.cwd) == message
    assert Enum.sort(head_files(context.cwd)) == Enum.sort(context.changed)
    context
  end

  step "the user is told the commit was made with its short hash", context do
    sha = World.git!(context.cwd, ~w(rev-parse --short=7 HEAD))
    assert result(context)["toast"]["title"] == "Committed #{sha}"
    context
  end

  step "the user commits without writing a message", context do
    commit(context, %{})
  end

  step "the user commits", context do
    commit(context, %{"commitMessage" => "Add tax to the cart"})
  end

  step "the writer model writes the commit message from the staged diff", context do
    assert [prompt | _] = Shared.writer_prompts(context)
    for path <- context.changed, do: assert(prompt =~ path)
    assert prompt =~ "export const cart = 1"
    context
  end

  step "the commit is made with that message", context do
    # The fake writer answers each field it is asked for with "claude <field>".
    assert subject(context.cwd) == "claude subject"
    assert result(context)["commit"]["subject"] == "claude subject"
    context
  end

  # The files the commit dialog lists, as status gives them: from the repository's
  # top, with that top.
  defp listed(context) do
    {{:ok, status}, context} = World.call(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
    {status["workingTree"], context}
  end

  # A folder as git names it, with its symlinks resolved, as the status's rootPath is.
  defp real(dir) do
    top = World.git!(dir, ~w(rev-parse --show-toplevel))
    Path.join(top, World.git!(dir, ~w(rev-parse --show-prefix)))
  end

  step "the user leaves {string} out of the commit and commits", %{args: [left_out]} = context do
    {listed, context} = listed(context)
    left_out = Path.join(real(context.cwd), left_out)

    picked =
      for %{"path" => path} <- listed["files"],
          Path.join(listed["rootPath"], path) != left_out,
          do: path

    context
    |> Map.put(:listed, listed)
    |> commit(%{"commitMessage" => "Add the cart", "filePaths" => picked})
  end

  step "{string} is the folder {string} of a larger repository",
       %{args: [title, folder]} = context do
    larger = World.git_repo(context, "monorepo")
    World.commit!(larger, %{Path.join(folder, "README.md") => "# #{title}\n"}, "Add #{title}")
    World.github_remote(context, larger, "acme/monorepo")
    nested = Path.join(larger, folder)

    for path <- context.changed do
      File.mkdir_p!(Path.dirname(Path.join(nested, path)))
      File.write!(Path.join(nested, path), File.read!(Path.join(context.cwd, path)))
    end

    id = World.project(context, title).id

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => id,
        "workspaceRoot" => nested
      })

    context
    |> put_in([:projects, title], %{id: id, root: nested})
    |> Map.merge(%{cwd: nested, larger: larger})
  end

  step "opening {string} in the editor opens {string}", %{args: [path, opened]} = context do
    # A client opens a listed file at the status's top joined with its path.
    file = Enum.find(context.listed["files"], &String.ends_with?(&1["path"], path))
    assert file, "#{path} is not listed in #{inspect(context.listed)}"

    assert Path.join(context.listed["rootPath"], file["path"]) ==
             Path.join(real(context.larger), opened)

    context
  end

  step "the commit holds only {string}", %{args: [path]} = context do
    result(context)
    assert head_files(context.cwd) == [path]
    context
  end

  step "the user has renamed {string} to {string} since the last commit",
       %{args: [old, new]} = context do
    World.git!(context.cwd, ["add", "--", old])
    World.git!(context.cwd, ["commit", "-q", "-m", "Add the cart", "--", old])
    World.git!(context.cwd, ["mv", old, new])
    context
  end

  step "the last commit moves {string} to {string}", %{args: [old, new]} = context do
    result(context)

    assert World.git!(context.cwd, ~w(show --name-status -M --format= HEAD)) ==
             "R100\t#{old}\t#{new}"

    context
  end

  step "{string} is still changed in the working tree", %{args: [path]} = context do
    assert World.git!(context.cwd, ~w(status --porcelain)) =~ path
    context
  end

  step "the checkout is on the default branch {string}", %{args: [branch]} = context do
    assert World.git!(context.cwd, ~w(branch --show-current)) == branch
    context
  end

  step "the user commits on a new branch with the message {string}",
       %{args: [message]} = context do
    commit(context, %{"commitMessage" => message, "featureBranch" => true})
  end

  step "a branch named after the message under {string} is created and checked out",
       %{args: ["feature/"]} = context do
    branch = result(context)["branch"]
    assert branch["status"] == "created"
    assert branch["name"] == "feature/add-tax-to-the-cart"
    assert World.git!(context.cwd, ~w(branch --show-current)) == branch["name"]
    Map.put(context, :new_branch, branch["name"])
  end

  step "the commit is made on that branch", context do
    assert subject(context.cwd, context.new_branch) == "Add tax to the cart"
    refute subject(context.cwd, "main") == "Add tax to the cart"
    context
  end

  step "a branch {string} already exists", %{args: [branch]} = context do
    World.git!(context.cwd, ["branch", branch])
    context
  end

  step "the new branch is {string}", %{args: [branch]} = context do
    assert result(context)["branch"]["name"] == branch
    assert World.git!(context.cwd, ~w(branch --show-current)) == branch
    context
  end

  step "the working tree is clean", context do
    World.git!(context.cwd, ~w(clean -fdq))
    assert World.git!(context.cwd, ~w(status --porcelain)) == ""
    context
  end

  step "the user asks to commit on a new branch", context do
    commit(context, %{"featureBranch" => true})
  end

  step "the user asks to push on a new branch", context do
    commit(context, %{"action" => "push", "featureBranch" => true})
  end

  step ~r/^the project's source control writing style is (?<style>.+)$/,
       %{args: [style]} = context do
    # The repository has conventions to follow: recent subjects and an AGENTS.md.
    World.commit!(
      context.cwd,
      %{"AGENTS.md" => "Keep commit subjects short.\n"},
      "Add agent notes"
    )

    id = World.project(context, "shop").id

    World.put_settings(context, %{
      "projectSettingsOverrides" => %{id => %{"sourceControlWritingStyle" => @styles[style]}}
    })
  end

  step ~r/^the writer model is told to (?<instruction>.+?)( for the pull request title and description)?$/,
       %{args: [instruction | pr]} = context do
    wanted = @instructions[instruction] || flunk("no instruction #{inspect(instruction)}")
    prompts = Shared.writer_prompts(context)

    prompt =
      if pr in [[], [""], [nil]],
        do: Enum.find(prompts, &(&1 =~ "git commit messages")),
        else: Enum.find(prompts, &(&1 =~ "change request content"))

    assert prompt, "no matching prompt among #{inspect(prompts)}; #{inspect(context.git_events)}"
    for text <- wanted, do: assert(prompt =~ text)
    context
  end

  step "the writing style is Repository conventions and the writer model is a Claude model",
       context do
    World.commit!(
      context.cwd,
      %{"CLAUDE.md" => "Mention the ticket number.\n"},
      "Add Claude notes"
    )

    World.put_settings(context, %{"sourceControlWritingStyle" => %{"mode" => "repo_conventions"}})

    assert HalC2.TextGeneration.driver(HalC2.TextGeneration.model_selection(context.cwd, :writer)) ==
             "claudeAgent"

    context
  end

  step "the writer model also sees the repository's CLAUDE.md", context do
    assert [prompt | _] = Shared.writer_prompts(context)
    assert prompt =~ "Local CLAUDE.md:\nMention the ticket number."
    context
  end

  step "the user commits, pushes and opens a pull request without writing its text", context do
    commit(context, %{"action" => "commit_push_pr"})
  end

  step "nothing is committed", context do
    assert World.git!(context.cwd, ~w(rev-parse HEAD)) == context.head_before
    context
  end

  # A git's trace record, from a session that is not the commit's.
  @trace_shaped ~s({"event":"child_exit","sid":"hook-printed","child_id":0,"code":9})

  step "the repository has a pre-commit hook that prints {string}", %{args: [text]} = context do
    hook(context, "echo '#{text}'")
  end

  step "the repository has a pre-commit hook that prints {string} without a newline and exits with {int}",
       %{args: [text, code]} = context do
    hook(context, "printf '%s' '#{text}' >&2\nexit #{code}")
  end

  step "the repository has a pre-commit hook that prints a line shaped like a git trace record",
       context do
    hook(context, "echo '#{@trace_shaped}'")
  end

  step "the action reports the hook starting, that line as its output and the hook finishing",
       context do
    result(context)
    hook_events(context, @trace_shaped, 0)
    context
  end

  step "the repository has a pre-commit hook that prints {string} and what {string} prints",
       %{args: [text, command]} = context do
    hook(context, ~s[echo "#{text}$(#{command})"])
  end

  step "the action reports the hook starting, its output {string} and the hook finishing",
       %{args: [text]} = context do
    result(context)
    hook_events(context, text, 0)
    context
  end

  step "the hook's output {string} is reported before it finishes with exit code {int}",
       %{args: [text, code]} = context do
    hook_events(context, text, code)
    context
  end

  # --- text conversion, locks and writer answers ----------------------------------------

  step "a git text converter configured for {string} fails", %{args: [path]} = context do
    # In .git/info, so the attribute itself is not part of the commit.
    File.write!(Path.join(context.cwd, ".git/info/attributes"), "#{path} diff=failing\n")
    World.git!(context.cwd, ["config", "diff.failing.textconv", "false"])
    context
  end

  step "the index of {string} cannot be rewritten", %{args: [_project]} = context do
    # Stage the left-out file first, so only the reset would unstage it; then make
    # .git unwritable. No index.lock exists, so the lock check passes and the
    # reset itself is what fails (it cannot create its lock).
    World.git!(context.cwd, ["add", "--", "src/tax.ts"])
    dot_git = Path.join(context.cwd, ".git")
    File.chmod!(dot_git, 0o555)
    ExUnit.Callbacks.on_exit(fn -> File.chmod(dot_git, 0o755) end)
    context
  end

  step "the commit fails with the error of resetting the index", context do
    assert World.failure(context) =~ "git reset failed"
    context
  end

  step "{string} is still staged", %{args: [path]} = context do
    assert World.git!(context.cwd, ~w(diff --cached --name-only)) =~ path
    context
  end

  # --- a writer that fails --------------------------------------------------------------

  step "some changes are unstaged", context do
    # One file staged, the other untracked, and a tracked file changed but not staged.
    World.git!(context.cwd, ~w(add src/cart.ts))
    File.write!(Path.join(context.cwd, "README.md"), "# shop, edited\n")
    Map.put(context, :staging, staging(context.cwd))
  end

  step "generating the commit message fails", context do
    World.put_env("FAKE_TEXT_FAIL", "the writer is down")
    commit(context, %{})
  end

  step "nothing was staged and no commit exists", context do
    assert World.failure(context) =~ "Could not write a commit message"
    assert World.git!(context.cwd, ~w(rev-parse HEAD)) == context.head_before
    assert staging(context.cwd) == context.staging
    context
  end

  # The index, byte for byte, and what git reports of it and the working tree.
  defp staging(cwd) do
    %{
      index: File.read!(Path.join(cwd, ".git/index")),
      cached: World.git!(cwd, ~w(diff --cached --name-status)),
      status: World.git!(cwd, ~w(status --porcelain --untracked-files=all))
    }
  end

  # --- a cherry-pick or revert in progress ------------------------------------------------

  @operation_heads %{"cherry-pick" => "CHERRY_PICK_HEAD", "revert" => "REVERT_HEAD"}

  step ~r/^a repository has an in-progress (?<operation>cherry-pick|revert)$/,
       %{args: [operation]} = context do
    cwd = context.cwd
    World.commit!(cwd, %{"notes.txt" => "base\n"}, "Add notes")

    # Each stops on a conflict in notes.txt, which the user resolved and staged,
    # beside a second file the operation brings.
    case operation do
      "cherry-pick" ->
        branch = World.git!(cwd, ~w(branch --show-current))
        World.git!(cwd, ~w(checkout -q -b picks))
        World.commit!(cwd, %{"notes.txt" => "theirs\n", "picked.txt" => "p\n"}, "Pick me")
        World.git!(cwd, ["checkout", "-q", branch])
        World.commit!(cwd, %{"notes.txt" => "ours\n"}, "Ours")
        conflicted(cwd, ~w(cherry-pick picks))

      "revert" ->
        World.commit!(cwd, %{"notes.txt" => "one\n", "reverted.txt" => "r\n"}, "Revert me")
        reverted = World.git!(cwd, ~w(rev-parse HEAD))
        World.commit!(cwd, %{"notes.txt" => "two\n"}, "Two")
        conflicted(cwd, ["revert", "--no-edit", reverted])
    end

    File.write!(Path.join(cwd, "notes.txt"), "resolved\n")
    World.git!(cwd, ~w(add notes.txt))

    Map.merge(context, %{
      operation_head: @operation_heads[operation],
      operation_state: operation_state(cwd, @operation_heads[operation]),
      head_before: World.git!(cwd, ~w(rev-parse HEAD))
    })
  end

  step "the user tries to commit only selected files", context do
    commit(context, %{"commitMessage" => "Add the cart", "filePaths" => ["src/cart.ts"]})
  end

  step ~r/^the commit is refused naming the in-progress (?<operation>cherry-pick|revert)$/,
       %{args: [operation]} = context do
    assert World.failure(context) =~
             "A #{operation} must be committed whole: include every changed file to finish the #{operation}."

    context
  end

  step ~r/^the repository's (?:cherry-pick|revert) state stays intact$/, context do
    assert World.git!(context.cwd, ~w(rev-parse HEAD)) == context.head_before
    assert operation_state(context.cwd, context.operation_head) == context.operation_state
    context
  end

  defp conflicted(cwd, args) do
    {out, status} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)
    assert status != 0 and out =~ "CONFLICT", out
  end

  defp operation_state(cwd, head) do
    for args <- [
          ~w(branch --show-current),
          ["rev-parse", "HEAD", head],
          ~w(ls-files --stage),
          ~w(status --porcelain --untracked-files=all),
          ~w(diff)
        ],
        into: %{},
        do: {args, World.git!(cwd, args)}
  end

  # --- an unresolved UTF-16 file ------------------------------------------------------------

  step "Git decodes a UTF-16 working file containing unresolved merge markers", context do
    cwd = context.cwd
    base = World.git!(cwd, ~w(branch --show-current))

    World.commit!(
      cwd,
      %{
        ".gitattributes" => "notes.txt text working-tree-encoding=UTF-16\n",
        "notes.txt" => utf16("base\n")
      },
      "Add notes"
    )

    World.git!(cwd, ~w(checkout -q -b theirs))
    World.commit!(cwd, %{"notes.txt" => utf16("theirs\n")}, "Theirs")
    World.git!(cwd, ["checkout", "-q", base])
    World.commit!(cwd, %{"notes.txt" => utf16("ours\n")}, "Ours")
    conflicted(cwd, ~w(merge theirs))

    # The markers are there for git, not in the file's bytes.
    raw = File.read!(Path.join(cwd, "notes.txt"))
    refute raw =~ "<<<<<<<"
    assert raw =~ utf16("<<<<<<<", "")
    Map.put(context, :head_before, World.git!(cwd, ~w(rev-parse HEAD)))
  end

  step "the user tries to commit all changes", context do
    commit(context, %{"commitMessage" => "Merge theirs"})
  end

  step "the commit is refused before staging the file", context do
    message = World.failure(context)
    assert message =~ "notes.txt"
    assert message =~ "conflict markers"
    assert World.git!(context.cwd, ~w(rev-parse HEAD)) == context.head_before
    assert World.git!(context.cwd, ~w(diff --name-only --diff-filter=U)) == "notes.txt"
    context
  end

  defp utf16(text, bom \\ <<0xFF, 0xFE>>),
    do: bom <> :unicode.characters_to_binary(text, :utf8, {:utf16, :little})

  # --- a merge in progress ----------------------------------------------------------------

  step "the project is in the middle of a merge", context do
    cwd = context.cwd
    branch = World.git!(cwd, ~w(branch --show-current))
    World.git!(cwd, ~w(checkout -q -b discounts))
    World.commit!(cwd, %{"src/discount.ts" => "export const discount = 1\n"}, "Add discounts")
    World.git!(cwd, ["checkout", "-q", branch])
    World.commit!(cwd, %{"src/shipping.ts" => "export const shipping = 1\n"}, "Add shipping")
    World.git!(cwd, ~w(merge -q --no-commit --no-ff discounts))
    Map.put(context, :merge_state, merge_state(cwd))
  end

  step "the commit is refused because a merge must be committed whole", context do
    assert World.failure(context) =~ "A merge must be committed whole"
    context
  end

  step "the merge, the files and the branch are as they were", context do
    assert merge_state(context.cwd) == context.merge_state
    context
  end

  step "committing every file finishes the merge with both of its parents", context do
    every =
      context.cwd
      |> World.git!(~w(-c core.quotePath=false status --porcelain --untracked-files=all))
      |> String.split("\n", trim: true)
      |> Enum.map(&String.slice(&1, 3..-1//1))

    assert "src/discount.ts" in every and "src/tax.ts" in every

    context = commit(context, %{"commitMessage" => "Merge discounts", "filePaths" => every})
    result(context)
    [head, merge_head] = String.split(context.merge_state[~w(rev-parse HEAD MERGE_HEAD)], "\n")

    assert [_commit, ^head, ^merge_head] =
             context.cwd |> World.git!(~w(rev-list --parents -1 HEAD)) |> String.split(" ")

    assert World.git!(context.cwd, ~w(status --porcelain --untracked-files=all)) == ""
    context
  end

  # What a refused commit must leave alone: the branch, both sides of the merge, the
  # index and the working tree.
  defp merge_state(cwd) do
    for args <- [
          ~w(branch --show-current),
          ~w(rev-parse HEAD MERGE_HEAD),
          ~w(ls-files --stage),
          ~w(status --porcelain --untracked-files=all),
          ~w(diff)
        ],
        into: %{},
        do: {args, World.git!(cwd, args)}
  end

  step "an unmerged file still contains conflict markers with opening and closing boundaries",
       context do
    # A real merge of two branches that each edited the same line of both files.
    cwd = context.cwd
    base = World.git!(cwd, ~w(branch --show-current))
    World.commit!(cwd, %{"notes.txt" => "base\n", "README.md" => "Shop\nbase\n"}, "Add notes")
    World.git!(cwd, ~w(checkout -q -b theirs))
    World.commit!(cwd, %{"notes.txt" => "theirs\n", "README.md" => "Shop\ntheirs\n"}, "Theirs")
    World.git!(cwd, ["checkout", "-q", base])
    World.commit!(cwd, %{"notes.txt" => "ours\n", "README.md" => "Shop\nours\n"}, "Ours")
    {_, 1} = System.cmd("git", ~w(merge -q theirs), cd: cwd, stderr_to_stdout: true)

    assert File.read!(Path.join(cwd, "notes.txt")) =~ ~r/^<<<<<<< HEAD$.*^>>>>>>> theirs$/ms
    # Resolved, as a Markdown setext heading over its text.
    File.write!(Path.join(cwd, "README.md"), "Shop\n=======\n\nours and theirs\n")
    Map.put(context, :head_before, World.git!(cwd, ~w(rev-parse HEAD)))
  end

  step "the user tries to commit", context do
    commit(context, %{"commitMessage" => "Merge theirs"})
  end

  step "the commit is refused naming the unresolved conflict markers", context do
    message = World.failure(context)
    assert message =~ "notes.txt"
    assert message =~ "conflict markers"
    refute message =~ "README.md"
    assert World.git!(context.cwd, ~w(rev-parse HEAD)) == context.head_before
    # Nothing was staged over the conflict: the merge is as git left it.
    assert World.git!(context.cwd, ~w(diff --name-only --diff-filter=U)) =~ "notes.txt"
    context
  end

  step "a resolved file that contains a standalone {string} heading line is accepted for commit",
       %{args: [line]} = context do
    File.write!(Path.join(context.cwd, "notes.txt"), "ours and theirs\n")
    context = commit(context, %{"commitMessage" => "Merge theirs"})
    assert result(context)["commit"]["status"] == "created"

    assert World.git!(context.cwd, ~w(show HEAD:README.md)) =~ ~r/^#{line}$/m
    # Both parents: the merge was finished, not dropped.
    assert World.git!(context.cwd, ~w(rev-list --parents -n 1 HEAD)) |> String.split() |> length() ==
             3

    context
  end

  step "the repository's CLAUDE.md holds the same text as its AGENTS.md", context do
    World.commit!(
      context.cwd,
      %{"AGENTS.md" => "Mention the ticket number.\n"},
      "Add agent notes"
    )

    context
  end

  step "the writer model sees the conventions once", context do
    assert [prompt | _] = Shared.writer_prompts(context)
    assert length(String.split(prompt, "Mention the ticket number.")) - 1 == 1
    context
  end

  step "the writer model answers the pull request title with nothing", context do
    World.put_env("FAKE_TEXT_ANSWER", ~s({"title":""}))
    commit(context, %{"action" => "commit_push_pr"})
  end

  step "the pull request title is {string}", %{args: [title]} = context do
    assert result(context)["pr"]["title"] == title
    context
  end

  step "the repository shows {string} through a text conversion diff driver",
       %{args: [path]} = context do
    log = Path.join(HalC2.Test.Mc.tmp_dir(context.mc, "textconv"), "calls.log")
    script = Path.join(Path.dirname(log), "shout.sh")
    File.write!(script, "#!/bin/sh\necho ran >> #{sh(log)}\ntr 'a-z' 'A-Z' < \"$1\"\n")
    File.chmod!(script, 0o755)

    World.commit!(
      context.cwd,
      %{path => "source line\n", ".gitattributes" => "#{path} diff=shout\n"},
      "Add notes"
    )

    World.git!(context.cwd, ["config", "diff.shout.textconv", script])
    Map.put(context, :textconv_log, log)
  end

  step "the change being written up edits the line {string} in {string}",
       %{args: [line, path]} = context do
    File.write!(Path.join(context.cwd, path), "#{line} edited\n")
    context
  end

  step "commit message is generated", context do
    commit(context, %{})
  end

  step "the writer is given {string} as it is in the file", %{args: [line]} = context do
    prompts = Shared.writer_prompts(context)
    assert Enum.any?(prompts, &(&1 =~ line))
    refute Enum.any?(prompts, &(&1 =~ String.upcase(line)))
    context
  end

  step "the text conversion command does not run", context do
    refute File.exists?(context.textconv_log)
    context
  end

  step "the user's git config sets color.ui to always", context do
    World.git!(context.cwd, ["config", "color.ui", "always"])
    context
  end

  step "the user commits, pushes and opens a pull request without writing any text", context do
    commit(context, %{"action" => "commit_push_pr"})
  end

  step "the patch, commit log and diff stat the writer model sees hold no color codes",
       context do
    prompts = Shared.writer_prompts(context)
    assert [_ | _] = prompts
    for prompt <- prompts, do: refute(prompt =~ "\e[")
    context
  end

  # --- what else the writer model sees ------------------------------------------------------

  # A stand-in for gpg signs every commit and says so when git checks one.
  step "the user's git config shows commit signatures in git log", context do
    gpg = Path.join(HalC2.Test.Mc.tmp_dir(context.mc, "gpg"), "gpg")

    File.write!(gpg, """
    #!/bin/sh
    case "$*" in
      *--verify*)
        echo "gpg: Good signature from HAL-C2" >&2
        echo "[GNUPG:] GOODSIG 0123456789ABCDEF HAL-C2" ;;
      *)
        cat > /dev/null
        echo "[GNUPG:] SIG_CREATED D" >&2
        printf -- '-----BEGIN PGP SIGNATURE-----\\n\\nc2ln\\n-----END PGP SIGNATURE-----\\n' ;;
    esac
    """)

    File.chmod!(gpg, 0o755)

    for {key, value} <- [
          {"gpg.program", gpg},
          {"user.signingkey", "hal-c2"},
          {"commit.gpgsign", "true"},
          {"log.showSignature", "true"}
        ],
        do: World.git!(context.cwd, ["config", key, value])

    World.git!(context.cwd, ~w(checkout -q -b feature/tax))
    World.commit!(context.cwd, %{"notes.md" => "Notes\n"}, "Add signed notes")
    assert World.git!(context.cwd, ~w(log -1 --format=%s)) =~ "gpg: Good signature"
    context
  end

  step "the writing style is Repository conventions", context do
    World.put_settings(context, %{
      "sourceControlWritingStyle" => @styles["Repository conventions"]
    })
  end

  step "the recent commit subjects and the pull request's commits the writer model sees hold no signature lines",
       context do
    result(context)
    commit_prompt = prompt(context, "git commit messages")
    pr_prompt = prompt(context, "change request content")

    assert commit_prompt =~
             "Recent commit subjects from this repository:\nAdd signed notes\n"

    commits = World.git!(context.cwd, ["log", "-2", "--no-show-signature", "--format=%h %s"])
    assert commits =~ "Add signed notes"
    assert section(pr_prompt, "Commits:", "Diff stat:") == String.trim(commits)
    for prompt <- [commit_prompt, pr_prompt], do: refute(prompt =~ "signature")
    context
  end

  step "the user's git config sets diff.relative", context do
    World.git!(context.cwd, ["config", "diff.relative", "true"])
    context
  end

  step "the change also touches {string}", %{args: [path]} = context do
    World.git!(context.cwd, ~w(checkout -q -b feature/tax))
    file = Path.join(context.larger, path)
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "export const rate = 2\n")
    context
  end

  step "the patch, diff stat and pull request changes the writer model sees include {string}",
       %{args: [path]} = context do
    result(context)
    commit = prompt(context, "git commit messages")
    pr = prompt(context, "change request content")

    for text <- [
          section(commit, "Staged files:", "Staged patch:"),
          section(commit, "Staged patch:"),
          section(pr, "Diff stat:", "Diff patch:"),
          section(pr, "Diff patch:")
        ],
        do: assert(text =~ path)

    context
  end

  defp prompt(context, kind) do
    prompts = Shared.writer_prompts(context)
    Enum.find(prompts, &(&1 =~ kind)) || flunk("no #{kind} prompt among #{inspect(prompts)}")
  end

  # The text under the heading `from`, up to the heading `to`.
  defp section(prompt, from, to \\ nil) do
    [_, text] = String.split(prompt, from <> "\n", parts: 2)
    text = if to, do: text |> String.split("\n" <> to, parts: 2) |> hd(), else: text
    String.trim(text)
  end

  # Someone else's work reached the remote's branch, which the user fetched but did not pull.
  step "the local {string} is behind {string}", %{args: [local, upstream]} = context do
    other = HalC2.Test.Mc.tmp_dir(context.mc, "someone-else")
    World.git!(other, ["clone", "-q", "-b", local, context.bare, "."])
    World.git!(other, ~w(config user.email other@example.com))
    World.git!(other, ~w(config user.name Other))
    World.commit!(other, %{"invoices.ts" => "export const invoices = 1\n"}, "Add invoices")
    World.git!(other, ["push", "-q", "origin", local])
    World.git!(context.cwd, ~w(fetch -q origin))
    assert World.git!(context.cwd, ["rev-list", "--count", "#{local}..#{upstream}"]) == "1"
    context
  end

  step "the user runs \"Create PR\" for a branch based on {string}", %{args: [base]} = context do
    World.git!(context.cwd, [
      "checkout",
      "-q",
      "--no-track",
      "-b",
      "feature/tax",
      "origin/#{base}"
    ])

    World.git!(context.cwd, ["add", "-A"])
    World.git!(context.cwd, ["commit", "-q", "-m", "Add tax to the cart"])
    context |> record_base("feature/tax", base) |> commit(%{"action" => "create_pr"})
  end

  step "the writer is given the commits and changes since {string}",
       %{args: [upstream]} = context do
    result(context)
    prompt = prompt(context, "change request content")
    sha = World.git!(context.cwd, ~w(rev-parse --short HEAD))

    assert World.git!(context.cwd, ~w(rev-parse HEAD~1)) ==
             World.git!(context.cwd, ["rev-parse", upstream])

    assert section(prompt, "Commits:", "Diff stat:") == "#{sha} Add tax to the cart"
    for path <- context.changed, do: assert(section(prompt, "Diff patch:") =~ path)
    refute section(prompt, "Commits:") =~ "invoices"
    context
  end

  # --- what the writer's answer becomes ------------------------------------------------------

  @family "👩\u200D👩\u200D👧"
  @subjects %{
    "a subject longer than 72 characters" =>
      "Add the tax rate to every line of the cart and show it beside the total in the summary",
    "empty" => "",
    # The 71st and 72nd characters are made of several code points each.
    "a subject longer than 72 characters, with an emoji and accented letters at the cut" =>
      String.duplicate("a", 70) <> "e\u0301" <> @family <> "e\u0301 and more"
  }

  step ~r/^the writer model answers the commit message (?<raw>.+)$/, %{args: [raw]} = context do
    answer = Map.fetch!(@subjects, raw)
    World.put_env("FAKE_TEXT_ANSWER", JSON.encode!(%{"subject" => answer, "body" => ""}))
    context |> Map.put(:answered, answer) |> commit(%{})
  end

  step "the commit subject is {string}", %{args: [subject]} = context do
    assert result(context)["commit"]["subject"] == subject
    assert subject(context.cwd) == subject
    context
  end

  step "the commit subject is cut to at most 72 characters", context do
    result(context)
    subject = subject(context.cwd)
    assert String.length(subject) in 60..72
    assert String.starts_with?(context.answered, subject)
    context
  end

  step "the commit subject is cut to at most 72 characters without splitting one", context do
    result(context)
    assert subject(context.cwd) == String.duplicate("a", 70) <> "e\u0301" <> @family
    context
  end

  step "the user chose Conventional Commits for generated messages", context do
    World.put_settings(context, %{"sourceControlWritingStyle" => @styles["Conventional Commits"]})
  end

  step "the writer proposes {string}", %{args: [subject]} = context do
    World.put_env("FAKE_TEXT_ANSWER", JSON.encode!(%{"subject" => subject, "body" => ""}))
    commit(context, %{})
  end

  step "the suggested subject is {string}", %{args: [subject]} = context do
    assert result(context)["commit"]["subject"] == subject
    context
  end

  # A writer that follows the conversation answers with the state of the checks; one that
  # is given the branch alone describes it.
  @status "Two checks are still running. I will report back once they are green."
  @described "## Summary\n- Adds a tax rate to the cart\n\n## Testing\n- Not run"

  step "the thread's conversation ends with the user asking the agent to watch the pull request's checks",
       context do
    World.put_env(
      "FAKE_TEXT_ANSWER",
      JSON.encode!(%{"title" => "Add tax to the cart", "body" => @described})
    )

    context
    |> World.numbered_run("work", 1, "completed")
    |> World.add_message("work", "user", "Add tax to the cart", nil, %{"runId" => "run-1"})
    |> World.add_message("work", "user", "Watch the pull request's checks", nil, %{
      "runId" => "run-1"
    })
  end

  step "the user opens a pull request without writing its text", context do
    World.put_env(
      "FAKE_TEXT_ANSWER_WHEN",
      JSON.encode!(%{
        "Watch the pull request's checks" => %{
          "title" => "Watching the checks",
          "body" => @status
        }
      })
    )

    context
    |> pushed_branch("feature/tax")
    |> commit(%{"action" => "create_pr", "threadId" => World.thread_id(context, "work")})
  end

  step "the title and description describe the branch's changes", context do
    assert result(context)["pr"]["title"] == "Add tax to the cart"
    assert [%{"bodyFile" => %{"text" => @described}}] = World.cli_calls(context, "pr create")

    # The conversation is given as reference, and the task is said again after it.
    prompt = prompt(context, "change request content")
    assert [_, after_request] = String.split(prompt, "Watch the pull request's checks", parts: 2)
    assert after_request =~ "End of thread history."
    assert after_request =~ "Now write the title and body for the commits and diff above."
    context
  end

  step "a description that only reports a status is not accepted", context do
    assert [steered, again] = Shared.writer_prompts(context)
    assert steered =~ "Watch the pull request's checks"
    refute again =~ "Watch the pull request's checks"
    assert section(again, "Diff patch:") != ""
    context
  end

  # --- the first commit ------------------------------------------------------------------------

  step "the user staged a new one-line file and replaced that line without staging again",
       context do
    World.git!(context.cwd, ~w(checkout -q --orphan first))
    World.git!(context.cwd, ~w(rm -rqf --cached .))
    file = Path.join(context.cwd, "rate.ts")
    File.write!(file, "export const rate = 1\n")
    World.git!(context.cwd, ~w(add rate.ts))
    File.write!(file, "export const rate = 2\n")
    context
  end

  step "the user prepares the first commit with all changes", context do
    {listed, context} = listed(context)
    Map.put(context, :listed, listed)
  end

  step "the file shows one addition and no deletions", context do
    assert %{"insertions" => 1, "deletions" => 0} =
             Enum.find(context.listed["files"], &(&1["path"] == "rate.ts"))

    context
  end

  # --- the description's file ------------------------------------------------------------------

  step "the user runs \"Create PR\" and the host accepts or refuses the pull request", context do
    context = pushed_branch(context, "feature/tax")
    accepts = %{"args" => ["pr create"], "stdout" => "https://github.com/acme/shop/pull/7\n"}
    refuses = %{"args" => ["pr create"], "stderr" => "GraphQL: No commits\n", "exit" => 1}

    context = context |> World.cli_rules([refuses]) |> commit(%{"action" => "create_pr"})
    assert World.failure(context) =~ "gh pr create failed"

    context = context |> World.cli_rules([accepts]) |> commit(%{"action" => "create_pr"})
    assert result(context)["pr"]["number"] == 7
    context
  end

  step "the description file in the MC's temporary folder is gone", context do
    assert [_, _] = calls = World.cli_calls(context, "pr create")
    scratch = Path.join(HalC2.Paths.scratch_dir(), "mc")

    for %{"bodyFile" => file} <- calls do
      assert %{"text" => "claude body", "mode" => "0o600", "path" => path} = file
      assert String.starts_with?(path, scratch <> "/")
      refute File.exists?(Path.dirname(path))
    end

    context
  end

  step "a description that cannot be written there fails the action with {string}",
       %{args: [message]} = context do
    scratch = Path.join(HalC2.Paths.scratch_dir(), "mc")
    File.rm_rf!(scratch)
    File.write!(scratch, "")

    context = commit(context, %{"action" => "create_pr"})
    assert World.failure(context) == message
    assert length(World.cli_calls(context, "pr create")) == 2
    context
  end

  # --- a bounded writer view --------------------------------------------------------------

  step ~r/^the branch has a (?<part>commit list|summary of files|patch) longer than (?<limit>[\d,]+) characters$/,
       %{args: [part, _limit]} = context do
    context = pushed_branch(context, "feature/tax")

    case part do
      "commit list" ->
        for _ <- 1..130 do
          World.git!(context.cwd, [
            "commit",
            "-q",
            "--allow-empty",
            "-m",
            String.duplicate("x", 180)
          ])
        end

      "summary of files" ->
        files = Map.new(1..800, &{"src/many/f#{&1}.ts", "export const f#{&1} = 1\n"})
        World.commit!(context.cwd, files, "Add many files")

      "patch" ->
        big = Enum.map_join(1..4_000, "\n", &"line #{&1} of the big file")
        World.commit!(context.cwd, %{"src/big.ts" => big <> "\n"}, "Add a big file")
    end

    Map.put(context, :bounded_part, part)
  end

  step ~r/^the writer is given at most (?<limit>[\d,]+) characters of the (?<part>commit list|summary of files|patch)$/,
       %{args: [limit, part]} = context do
    limit = limit |> String.replace(",", "") |> String.to_integer()
    prompt = Enum.find(Shared.writer_prompts(context), &(&1 =~ "change request content"))
    assert prompt, "no pull request prompt was written"

    {from, to} =
      case part do
        "commit list" -> {"Commits:\n", "\nDiff stat:"}
        "summary of files" -> {"Diff stat:\n", "\nDiff patch:"}
        "patch" -> {"Diff patch:\n", "\nThread history"}
      end

    section =
      prompt |> String.split(from, parts: 2) |> List.last() |> String.split(to, parts: 2) |> hd()

    assert String.length(section) <= limit,
           "#{part} section is #{String.length(section)} characters"

    context
  end

  # --- pull request creation ----------------------------------------------------------------

  # The Background's changes committed on `branch` and pushed to origin, tracking it.
  defp pushed_branch(context, branch) do
    World.git!(context.cwd, ["checkout", "-q", "-b", branch])
    World.git!(context.cwd, ["add", "-A"])
    World.git!(context.cwd, ["commit", "-q", "-m", "Add tax to the cart"])
    World.git!(context.cwd, ["push", "-q", "-u", "origin", branch])
    context
  end

  # A branch on origin (and a local remote-tracking ref), from the current HEAD.
  defp ensure_remote_branch(context, branch) do
    World.git!(context.cwd, ["branch", "-f", branch, "HEAD"])
    World.git!(context.cwd, ["push", "-q", "origin", branch])
    World.git!(context.cwd, ["fetch", "-q", "origin"])
    context
  end

  defp host_default(context, branch) do
    context = ensure_remote_branch(context, branch)
    World.git!(context.cwd, ["remote", "set-head", "origin", branch])
    context
  end

  step "the branch {string} is pushed and has the open pull request #\{int}",
       %{args: [branch, number]} = context do
    context = pushed_branch(context, branch)

    World.cli_rules(context, %{
      "args" => ["pr list", "--head #{branch}"],
      "stdout" => [Shared.gh_pr(context.repository, number, %{"headRefName" => branch})]
    })
  end

  step "no text is written and nothing is created on the host", context do
    assert Shared.writer_prompts(context) == []
    assert World.cli_calls(context, "pr create") == []
    context
  end

  step "the result is the existing pull request #\{int} with its link",
       %{args: [number]} = context do
    pr = result(context)["pr"]
    assert pr["status"] == "opened_existing"
    assert pr["number"] == number
    assert pr["url"] =~ "/pull/#{number}"
    context
  end

  step ~r/^"(?<branch>[^"]+)" has the recorded merge base "(?<base>[^"]+)" and the host's default is "(?<default>[^"]+)"$/,
       %{args: [branch, base, default]} = context do
    context
    |> pushed_branch(branch)
    |> ensure_remote_branch(String.replace_prefix(base, "origin/", ""))
    |> host_default(default)
    |> record_base(branch, base)
  end

  step ~r/^"(?<branch>[^"]+)" has the recorded merge base "(?<base>[^"]+)"$/,
       %{args: [branch, base]} = context do
    context
    |> pushed_branch(branch)
    |> ensure_remote_branch(String.replace_prefix(base, "origin/", ""))
    |> record_base(branch, base)
  end

  step ~r/^"(?<branch>[^"]+)" has the recorded merge base the (?<kind>commit|tag|revision) "(?<ref>[^"]+)" and the host's default is "(?<default>[^"]+)"$/,
       %{args: [branch, kind, ref, default]} = context do
    context = context |> pushed_branch(branch) |> host_default(default)

    value =
      case kind do
        "commit" -> World.git!(context.cwd, ~w(rev-parse HEAD))
        "tag" -> World.git!(context.cwd, ["tag", ref]) && ref
        "revision" -> ref
      end

    record_base(context, branch, value)
  end

  defp record_base(context, branch, base) do
    World.git!(context.cwd, ["config", "branch.#{branch}.gh-merge-base", base])
    context
  end

  step ~r/^"(?<branch>[^"]+)" tracks "(?<upstream>[^"]+)" and is not from a fork$/,
       %{args: [branch, upstream]} = context do
    [remote, name] = String.split(upstream, "/", parts: 2)
    context = ensure_remote_branch(context, name)
    World.git!(context.cwd, ["checkout", "-q", "-b", branch, upstream])
    World.git!(context.cwd, ["add", "-A"])
    World.git!(context.cwd, ["commit", "-q", "-m", "Add tax to the cart"])
    assert World.git!(context.cwd, ["config", "--get", "branch.#{branch}.remote"]) == remote
    context
  end

  step ~r/^"(?<branch>[^"]+)" tracks a branch of the same name and the host's default is "(?<default>[^"]+)"$/,
       %{args: [branch, default]} = context do
    context |> pushed_branch(branch) |> host_default(default)
  end

  step "the host cannot be asked and the remote's default branch is {string}",
       %{args: [default]} = context do
    # The fake gh already refuses `repo view` (the host's own answer); only the
    # remote's HEAD names a default.
    context |> pushed_branch("feature/tax") |> host_default(default)
  end

  step "nothing records a default branch", context do
    context = pushed_branch(context, "feature/tax")
    System.cmd("git", ["-C", context.cwd, "symbolic-ref", "-d", "refs/remotes/origin/HEAD"])
    context
  end

  step "the pull request targets {string}", %{args: [base]} = context do
    assert result(context)["pr"]["baseBranch"] == base
    context
  end

  step "the user makes a worktree for {string} from the commit {string}",
       %{args: [branch, _commit]} = context do
    sha = World.git!(context.cwd, ~w(rev-parse HEAD))

    {reply, context} =
      World.call(context, "vcs.createWorktree", %{
        "cwd" => context.cwd,
        "refName" => sha,
        "newRefName" => branch
      })

    assert {:ok, _} = reply
    context
  end

  step "{string} has no recorded merge base", %{args: [branch]} = context do
    assert {_, 1} =
             System.cmd("git", [
               "-C",
               context.cwd,
               "config",
               "--get",
               "branch.#{branch}.gh-merge-base"
             ])

    context
  end

  # --- selected-file commits at the edges --------------------------------------------------

  step "the user selects thousands of files whose combined paths exceed the OS argument length limit",
       context do
    # Two folders at the longest name a file system takes, so a few thousand files
    # add up to more than the argument list a program can be started with.
    {limit, 0} = System.cmd("getconf", ["ARG_MAX"])
    folder = Path.join(String.duplicate("d", 250), String.duplicate("e", 250))

    name =
      &"#{folder}/#{String.pad_leading(Integer.to_string(&1), 5, "0")}-#{String.duplicate("x", 200)}.txt"

    count = div(String.to_integer(String.trim(limit)), byte_size(name.(0))) + 100
    File.mkdir_p!(Path.join(context.cwd, folder))
    selected = for i <- 1..count, do: name.(i)
    for path <- selected, do: File.write!(Path.join(context.cwd, path), "")
    Map.put(context, :selected, selected)
  end

  step "the user commits the selected files", context do
    commit(context, %{"commitMessage" => "Add the data", "filePaths" => context.selected})
  end

  step "the MC streams the file paths over stdin so the commit succeeds without an E2BIG error",
       context do
    assert result(context)["commit"]["status"] == "created"
    assert length(head_files(context.cwd)) == length(context.selected)
    status = World.git!(context.cwd, ~w(status --porcelain --untracked-files=all))
    assert status =~ "src/cart.ts" and status =~ "src/tax.ts"
    context
  end

  step "the environment's Git binary is older than 2.25", context do
    # Git 2.24 has no `--pathspec-from-file`: it stops with a usage error, as git does
    # for an option it does not know. Every other call goes to the real git.
    real = System.find_executable("git")
    bin = HalC2.Test.Mc.tmp_dir(context.mc, "old-git")
    log = Path.join(bin, "calls.log")

    File.write!(Path.join(bin, "git"), """
    #!/bin/sh
    printf '%s\\n' "$*" >> #{sh(log)}
    case "$*" in
      *--pathspec-from-file*) echo "error: unknown option \\`pathspec-from-file=-'" >&2; exit 129 ;;
      version|--version) echo 'git version 2.24.4'; exit 0 ;;
    esac
    exec #{sh(real)} "$@"
    """)

    File.chmod!(Path.join(bin, "git"), 0o755)
    World.put_env("PATH", bin <> ":" <> System.get_env("PATH"))
    Map.put(context, :git_log, log)
  end

  step "the user commits only a subset of selected files", context do
    commit(context, %{"commitMessage" => "Add the cart", "filePaths" => ["src/cart.ts"]})
  end

  step "the MC stages the selected paths using the legacy pathspec argument form and commits them cleanly",
       context do
    assert result(context)["commit"]["status"] == "created"
    assert head_files(context.cwd) == ["src/cart.ts"]
    assert World.git!(context.cwd, ~w(status --porcelain)) == "?? src/tax.ts"
    # The commit went through the old git, by the paths' argument form.
    assert File.read!(context.git_log) =~ ~r/ add -A -- :\(top,literal\)src\/cart\.ts$/m
    context
  end

  step "a project's path is a symlink to a nested directory inside a git repository", context do
    repository = World.git_repo(context, "linked")
    nested = Path.join(repository, "sub/dir")
    File.mkdir_p!(nested)
    link = Path.join(HalC2.Test.Mc.tmp_dir(context.mc, "links"), "shop")
    File.ln_s!(nested, link)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => World.project(context, "shop").id,
        "workspaceRoot" => link
      })

    Map.merge(context, %{cwd: link, repository: repository})
  end

  step "{string} and {string} are both changed", %{args: paths} = context do
    for path <- paths, do: File.write!(Path.join(context.repository, path), "#{path}\n")
    context
  end

  step "the user commits only {string}", %{args: [path]} = context do
    # The message is left to the writer, which reads the picked files from a scratch
    # copy of the repository's index.
    commit(context, %{"filePaths" => [path]})
  end

  step "{string} remains uncommitted", %{args: [path]} = context do
    assert World.git!(context.repository, ~w(status --porcelain)) == "?? #{path}"
    context
  end

  # --- a merge, cherry-pick or revert the commit finishes -----------------------------------

  step "a resolved merge has no changes against HEAD", context do
    cwd = context.cwd
    for path <- context.changed, do: File.rm!(Path.join(cwd, path))
    branch = World.git!(cwd, ~w(branch --show-current))
    World.git!(cwd, ~w(checkout -q -b theirs))
    World.commit!(cwd, %{"README.md" => "# shop, theirs\n"}, "Theirs")
    World.git!(cwd, ["checkout", "-q", branch])
    World.commit!(cwd, %{"README.md" => "# shop, ours\n"}, "Ours")
    conflicted(cwd, ~w(merge theirs))
    # Resolved in favour of the current branch: the merge's tree is HEAD's.
    World.git!(cwd, ~w(checkout --ours README.md))
    World.git!(cwd, ~w(add README.md))
    assert World.git!(cwd, ~w(status --porcelain --untracked-files=all)) == ""
    Map.put(context, :parents, World.git!(cwd, ~w(rev-parse HEAD MERGE_HEAD)))
  end

  step "nothing is pushed and no pull request is opened", context do
    # The remote's branches as a step noted them, else the merge's own branch.
    if before = context[:remote_before] do
      assert World.git!(context.bare, ["for-each-ref", "--format=%(refname) %(objectname)"]) ==
               before
    else
      [head, _merge_head] = String.split(context.parents)
      branch = World.git!(context.cwd, ~w(branch --show-current))
      refute World.git!(context.bare, ["rev-parse", "refs/heads/" <> branch]) == head
    end

    assert World.cli_calls(context, "pr create") == []
    context
  end

  step "the merge commit records both parents", context do
    assert result(context)["commit"]["status"] == "created"
    [_commit | parents] = String.split(World.git!(context.cwd, ~w(rev-list --parents -1 HEAD)))
    assert parents == String.split(context.parents)
    refute git_ok?(context.cwd, ~w(rev-parse -q --verify MERGE_HEAD))
    context
  end

  step ~r/^the repository is stopped in (?<operation>.+)$/, %{args: [operation]} = context do
    cwd = context.cwd
    for path <- context.changed, do: File.rm!(Path.join(cwd, path))

    case operation do
      "a conflicted multi-commit cherry-pick with .git/sequencer" ->
        sequencer_cherry_pick(cwd)

      "a stopped " <> rest ->
        [kind, "in a reftable repository"] = String.split(rest, " ", parts: 2)
        {_, 0} = System.cmd("git", ~w(refs migrate --ref-format=reftable), cd: cwd)
        assert World.git!(cwd, ~w(rev-parse --show-ref-format)) == "reftable"
        stopped(cwd, kind)
    end

    Map.merge(context, %{
      operation_state: stopped_state(cwd),
      head_before: World.git!(cwd, ~w(rev-parse HEAD))
    })
  end

  step "the user tries to commit only a subset of selected files", context do
    commit(context, %{"commitMessage" => "Partly", "filePaths" => ["a.txt"]})
  end

  step "the partial commit is refused so the conflict state and ongoing operation are preserved",
       context do
    assert World.failure(context) =~ "must be committed whole"
    assert World.git!(context.cwd, ~w(rev-parse HEAD)) == context.head_before
    assert stopped_state(context.cwd) == context.operation_state
    context
  end

  step "committing all files still works", context do
    picked =
      context.cwd
      |> World.git!(~w(-c core.quotePath=false status --porcelain --untracked-files=all))
      |> String.split("\n", trim: true)
      |> Enum.map(&String.slice(&1, 3..-1//1))

    context = commit(context, %{"commitMessage" => "Finish", "filePaths" => picked})
    assert result(context)["commit"]["status"] == "created"
    assert World.git!(context.cwd, ~w(rev-parse HEAD~1)) == context.head_before
    assert World.git!(context.cwd, ~w(status --porcelain --untracked-files=all)) == ""
    context
  end

  # `cherry-pick --no-commit` of two commits, stopped on the first one's conflict: git
  # keeps the rest in .git/sequencer and writes no CHERRY_PICK_HEAD. The conflicts are
  # resolved in the working tree but not yet staged.
  defp sequencer_cherry_pick(cwd) do
    branch = World.git!(cwd, ~w(branch --show-current))
    World.commit!(cwd, %{"a.txt" => "base a\n", "b.txt" => "base b\n"}, "Base")
    World.git!(cwd, ~w(checkout -q -b feature))
    World.commit!(cwd, %{"a.txt" => "feature a\n", "b.txt" => "feature b\n"}, "Feature one")
    World.commit!(cwd, %{"later.txt" => "later\n"}, "Feature two")
    World.git!(cwd, ["checkout", "-q", branch])
    World.commit!(cwd, %{"a.txt" => "main a\n", "b.txt" => "main b\n"}, "Main")
    conflicted(cwd, ~w(cherry-pick --no-commit feature~1 feature))
    assert File.dir?(Path.join(cwd, ".git/sequencer"))
    refute File.exists?(Path.join(cwd, ".git/CHERRY_PICK_HEAD"))
    File.write!(Path.join(cwd, "a.txt"), "resolved a\n")
    File.write!(Path.join(cwd, "b.txt"), "resolved b\n")
  end

  # A cherry-pick or revert stopped on a conflict in a.txt, resolved and staged, beside
  # a second file the operation brings.
  defp stopped(cwd, kind) do
    branch = World.git!(cwd, ~w(branch --show-current))
    World.commit!(cwd, %{"a.txt" => "base\n"}, "Base")

    case kind do
      "cherry-pick" ->
        World.git!(cwd, ~w(checkout -q -b picks))
        World.commit!(cwd, %{"a.txt" => "theirs\n", "b.txt" => "picked\n"}, "Pick me")
        World.git!(cwd, ["checkout", "-q", branch])
        World.commit!(cwd, %{"a.txt" => "ours\n"}, "Ours")
        conflicted(cwd, ~w(cherry-pick picks))

      "revert" ->
        World.commit!(cwd, %{"a.txt" => "one\n", "b.txt" => "reverted\n"}, "Revert me")
        reverted = World.git!(cwd, ~w(rev-parse HEAD))
        World.commit!(cwd, %{"a.txt" => "two\n"}, "Two")
        conflicted(cwd, ["revert", "--no-edit", reverted])
    end

    head = if kind == "revert", do: "REVERT_HEAD", else: "CHERRY_PICK_HEAD"
    # Reftable keeps the operation's head as a ref, with no file under .git.
    refute File.exists?(Path.join([cwd, ".git", head]))
    World.git!(cwd, ["rev-parse", "--verify", head])
    File.write!(Path.join(cwd, "a.txt"), "resolved\n")
    World.git!(cwd, ~w(add a.txt))
  end

  # What a refused commit must leave alone: the operation's heads and sequencer, the
  # index and the working tree.
  defp stopped_state(cwd) do
    sequencer =
      for name <- ~w(todo head), path = Path.join([cwd, ".git/sequencer", name]), into: %{} do
        {name, File.read(path)}
      end

    heads =
      for head <- ~w(CHERRY_PICK_HEAD REVERT_HEAD),
          do: System.cmd("git", ["rev-parse", "-q", "--verify", head], cd: cwd)

    %{
      sequencer: sequencer,
      heads: heads,
      index: World.git!(cwd, ~w(ls-files --stage)),
      status: World.git!(cwd, ~w(status --porcelain --untracked-files=all)),
      diff: World.git!(cwd, ~w(diff))
    }
  end

  # --- a message written for a commit that does not follow -----------------------------------

  step "{string} has a large changed data file", %{args: [_project]} = context do
    File.write!(Path.join(context.cwd, "data.bin"), :crypto.strong_rand_bytes(2_000_000))

    Map.put(context, :objects, objects(context.cwd))
  end

  step "the user asks for a commit message and then cancels the commit", context do
    # The MC writes a message as part of the commit it is for; a writer that gives
    # none back is where the user is left without a commit, as after a cancel.
    World.put_env("FAKE_TEXT_FAIL", "cancelled")
    context = commit(context, %{})
    assert World.failure(context) =~ "Could not write a commit message"
    assert Shared.writer_prompts(context) != []
    context
  end

  step "the repository holds no new objects", context do
    assert objects(context.cwd) == context.objects

    for path <- ["data.bin" | context.changed] do
      blob = World.git!(context.cwd, ["hash-object", path])
      refute git_ok?(context.cwd, ["cat-file", "-e", blob]), path
    end

    context
  end

  # The loose objects and packs of the repository.
  defp objects(cwd),
    do: cwd |> World.git!(~w(count-objects -v)) |> String.split("\n") |> Enum.take(4)

  defp git_ok?(cwd, args),
    do: match?({_, 0}, System.cmd("git", args, cd: cwd, stderr_to_stdout: true))

  defp hook(context, script) do
    hook = Path.join([context.cwd, ".git", "hooks", "pre-commit"])
    File.write!(hook, "#!/bin/sh\n#{script}\n")
    File.chmod!(hook, 0o755)
    context
  end

  # The hook's start, its output line `text` and its finish with exit `code`, in order.
  defp hook_events(context, text, code) do
    events = context.git_events
    started = Enum.find_index(events, &(&1["kind"] == "hook_started"))
    output = Enum.find_index(events, &(&1["kind"] == "hook_output" and &1["text"] == text))
    finished = Enum.find_index(events, &(&1["kind"] == "hook_finished"))
    assert started && output && finished, "hook events missing: #{inspect(events)}"
    assert started < output and output < finished, "out of order: #{inspect(events)}"

    for at <- [started, output, finished],
        do: assert(Enum.at(events, at)["hookName"] == "pre-commit")

    assert Enum.at(events, finished)["exitCode"] == code
  end
end
