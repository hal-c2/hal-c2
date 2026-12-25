defmodule HalC2.Steps.SourceControl.GitActions do
  @moduledoc """
  What the git actions of `source-control/git-actions.feature` do to a checkout and its
  host. The Background's checkout is on `main`, its `origin` served from `context.bare`.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @branch "feature/tax"

  defp git(context, args), do: World.git!(context.cwd, args)

  defp write(context, path, text) do
    path = Path.join(context.cwd, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp commit(context, name) do
    World.commit!(context.cwd, %{"src/#{name}.ts" => "export const #{name} = 1\n"}, "Add #{name}")
    context
  end

  defp remote_heads(context),
    do: World.git!(context.bare, ["for-each-ref", "--format=%(refname) %(objectname)"])

  defp finished(context) do
    last = List.last(context.git_events)
    assert last["kind"] == "action_finished", "the action failed: #{inspect(last)}"
    last["result"]
  end

  # --- Create PR beside other changes ------------------------------------------------------

  @uncommitted ~w(src/prices.ts src/discount.ts notes/plan.md)

  # The index, the difference of the files to it, and each file's bytes.
  defp uncommitted(context) do
    %{
      status: git(context, ~w(status --porcelain --untracked-files=all)),
      staged: git(context, ~w(diff --cached --binary)),
      unstaged: git(context, ~w(diff --binary)),
      files: Map.new(@uncommitted, &{&1, File.read!(Path.join(context.cwd, &1))})
    }
  end

  step "a feature branch with commits of its own and staged, unstaged and untracked files besides",
       context do
    World.commit!(context.cwd, %{"src/prices.ts" => "export const price = 1\n"}, "Add prices")
    git(context, ~w(push -q origin main))
    git(context, ["checkout", "-q", "-b", @branch])
    context = context |> commit("tax") |> commit("rounding")

    # One file staged as new, one staged and changed again since, one git does not know.
    write(context, "src/discount.ts", "export const stagedDiscount = 1\n")
    write(context, "src/prices.ts", "export const stagedPrice = 2\n")
    git(context, ~w(add src/discount.ts src/prices.ts))
    write(context, "src/prices.ts", "export const unstagedPrice = 3\n")
    write(context, "notes/plan.md", "untracked plan\n")

    before = uncommitted(context)
    assert before.status == "A  src/discount.ts\nMM src/prices.ts\n?? notes/plan.md"

    Map.merge(context, %{
      own_commits: git(context, ~w(rev-list main..HEAD)),
      uncommitted: before
    })
  end

  step "the pull request holds the branch's commits, and its title and description are written from them",
       context do
    assert %{"commit" => commit, "pr" => %{"status" => "created", "number" => 43} = pr} =
             finished(context)

    assert commit["status"] == "skipped_not_requested"
    assert pr["headBranch"] == @branch
    assert World.git!(context.bare, ["rev-list", "main..#{@branch}"]) == context.own_commits
    assert git(context, ~w(rev-list main..HEAD)) == context.own_commits

    assert [%{"args" => args} = call] = World.cli_calls(context, "pr create")
    said = Enum.join(args, " ")
    assert said =~ "--head #{@branch}"
    assert said =~ "--base main"
    assert said =~ "claude title"
    assert call["bodyFile"]["text"] =~ "claude body"

    assert [prompt] = Shared.writer_prompts(context)

    for own <- ["Add tax", "Add rounding", "src/tax.ts", "src/rounding.ts"],
        do: assert(prompt =~ own)

    for other <-
          @uncommitted ++ ["stagedDiscount", "stagedPrice", "unstagedPrice", "untracked plan"],
        do: refute(prompt =~ other)

    context
  end

  step "the staged, unstaged and untracked files are left as they were", context do
    assert uncommitted(context) == context.uncommitted
    context
  end

  # --- a branch merged with new commits ----------------------------------------------------

  step "the branch's pull request was {word} into the default branch",
       %{args: [merged]} = context do
    git(context, ["checkout", "-q", "-b", @branch])
    context = context |> commit("tax") |> commit("rounding")
    # Pushed as `git push origin <branch>` does, tracking nothing, so what is unpushed is
    # counted against the default branch too.
    git(context, ["push", "-q", "origin", @branch])
    head = git(context, ~w(rev-parse HEAD))

    # The host lands the work as commits of its own, on a base that moved meanwhile.
    host = Mc.tmp_dir(context.mc, "host")
    World.git!(host, ["clone", "-q", context.bare, "."])
    World.commit!(host, %{"src/other.ts" => "export const other = 1\n"}, "Add other")

    case merged do
      "squash-merged" ->
        World.git!(host, ["merge", "-q", "--squash", "origin/#{@branch}"])
        World.commit!(host, %{}, "Add tax (#42)")

      "rebase-merged" ->
        World.git!(host, ["cherry-pick", "main..origin/#{@branch}"])
    end

    World.git!(host, ["push", "-q", "origin", "HEAD:main"])
    git(context, ~w(fetch -q origin))

    # As it lies, the branch has two commits the default branch lacks.
    assert git(context, ~w(rev-list --count origin/main..HEAD)) == "2"

    context
    |> World.cli_rules([
      %{
        "args" => ["pr list", "--head #{@branch}"],
        "stdout" => [
          %{
            "number" => 42,
            "title" => "Add tax",
            "url" => "https://github.com/acme/shop/pull/42",
            "baseRefName" => "main",
            "headRefName" => @branch,
            "headRefOid" => head,
            "state" => "MERGED",
            "isDraft" => false,
            "updatedAt" => "2026-09-20T10:00:00Z"
          }
        ]
      }
    ])
    |> Map.put(:merged_head, head)
  end

  step "the branch has no commits since the pull request's head and no changed files", context do
    assert git(context, ~w(rev-parse HEAD)) == context.merged_head
    assert git(context, ~w(status --porcelain)) == ""
    context
  end

  step "a client reads the branch's remote status", context do
    Mc.ensure(HalC2.PullRequests.Branches)
    context = World.watch_vcs(context, context.cwd)
    settled? = &match?(%{"pr" => %{"state" => "merged"}, "aheadCount" => 0}, &1)

    if settled?.(context.vcs.remote) do
      Map.put(context, :remote_status, context.vcs.remote)
    else
      {event, context} =
        World.await_vcs(context, &(&1["_tag"] == "remoteUpdated" and settled?.(&1["remote"])))

      Map.put(context, :remote_status, event["remote"])
    end
  end

  step "the branch has nothing to push and nothing to include in a pull request", context do
    assert %{"aheadCount" => 0, "aheadOfDefaultCount" => 0} = context.remote_status
    {reply, context} = World.call(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
    assert {:ok, %{"aheadCount" => 0, "aheadOfDefaultCount" => 0}} = reply
    context
  end

  step "a commit added after the merge is counted again", context do
    commit(context, "discount")
    HalC2.Vcs.Watch.refresh(context.cwd)

    {_event, context} =
      World.await_vcs(
        context,
        &match?(%{"remote" => %{"aheadCount" => 3, "aheadOfDefaultCount" => 3}}, &1)
      )

    {reply, context} = World.call(context, "vcs.refreshStatus", %{"cwd" => context.cwd})
    assert {:ok, %{"aheadCount" => 3, "aheadOfDefaultCount" => 3}} = reply
    context
  end

  # --- a pull request the host cannot list yet ----------------------------------------------

  step "the checkout has commits on a feature branch with a remote", context do
    git(context, ["checkout", "-q", "-b", @branch])
    commit(context, "tax")
  end

  # The host opens it without saying where, and no list answers from then on.
  step "the host fails to list pull requests once the new one is opened", context do
    opened = Path.join(Mc.tmp_dir(context.mc, "host"), "opened")

    Map.put(context, :host_answers, [
      %{"args" => ["pr create"], "run" => "touch #{sh(opened)}", "stdout" => ""},
      %{"args" => ["pr list"], "run" => "test ! -e #{sh(opened)}", "stdout" => []}
    ])
  end

  step "the action is reported as having created a pull request for {string}",
       %{args: [branch]} = context do
    assert %{"pr" => %{"status" => "created", "headBranch" => ^branch}, "toast" => toast} =
             finished(context)

    assert toast["title"] == "Created PR"

    # The list was asked once it was open, and the host for one pull request alone.
    calls = World.cli_calls(context)
    opened = Enum.find_index(calls, &(Enum.take(&1["args"], 2) == ~w(pr create)))
    assert Enum.any?(Enum.drop(calls, opened), &(Enum.take(&1["args"], 2) == ~w(pr list)))
    assert [_only] = World.cli_calls(context, "pr create")
    context
  end

  step "no link to it is offered", context do
    result = finished(context)
    assert result["pr"]["url"] == nil and result["pr"]["number"] == nil
    assert result["toast"]["cta"] == %{"kind" => "none"}
    context
  end

  # --- the base branch ---------------------------------------------------------------------

  step "the thread's checkout is on {string}, the repository's base branch",
       %{args: [base]} = context do
    assert git(context, ~w(branch --show-current)) == base
    assert git(context, ~w(symbolic-ref --short refs/remotes/origin/HEAD)) == "origin/#{base}"
    write(context, "src/tax.ts", "export const tax = 1\n")

    Map.merge(context, %{
      head_before: git(context, ~w(rev-parse HEAD)),
      status_before: git(context, ~w(status --porcelain)),
      remote_before: remote_heads(context)
    })
  end

  step "the user runs Commit, push & PR", context do
    {events, context} = World.git_action(context, context.cwd, "commit_push_pr")
    Map.put(context, :git_events, events)
  end

  step "the user is told to work on another branch first", context do
    assert World.failure(context) ==
             "main is the base branch. Work on another branch to open a pull request."

    # Refused before anything was done: the change is still there to commit elsewhere.
    assert git(context, ~w(rev-parse HEAD)) == context.head_before
    assert git(context, ~w(status --porcelain)) == context.status_before
    context
  end

  # --- an action that fails partway --------------------------------------------------------

  step "{string} commits and then the push is rejected", %{args: ["Commit & push"]} = context do
    git(context, ["checkout", "-q", "-b", @branch])
    git(context, ["push", "-q", "-u", "origin", @branch])
    hook = Path.join(context.bare, "hooks/pre-receive")
    File.mkdir_p!(Path.dirname(hook))
    File.write!(hook, "#!/bin/sh\necho 'the branch is frozen' >&2\nexit 1\n")
    File.chmod!(hook, 0o755)

    write(context, "src/tax.ts", "export const tax = 1\n")
    context = World.watch_vcs(context, context.cwd)
    assert context.vcs.local["hasWorkingTreeChanges"]

    Map.merge(context, %{
      head_before: git(context, ~w(rev-parse HEAD)),
      remote_before: remote_heads(context)
    })
  end

  step "the action fails", context do
    {events, context} = World.git_action(context, context.cwd, "commit_push")
    assert List.last(events)["kind"] == "action_failed"
    Map.put(context, :git_events, events)
  end

  step "the git status is read again and shows the new commit", context do
    assert git(context, ~w(rev-parse HEAD~1)) == context.head_before

    {_event, context} =
      World.await_vcs(
        context,
        &(&1["_tag"] == "localUpdated" and &1["local"]["hasWorkingTreeChanges"] == false)
      )

    {_event, context} =
      World.await_vcs(
        context,
        &(&1["_tag"] == "remoteUpdated" and &1["remote"]["aheadCount"] == 1)
      )

    context
  end

  step "the push's failure is reported", context do
    assert %{"phase" => "push"} = List.last(context.git_events)

    assert World.failure(context) ==
             "The remote rejected the push. Push this branch from a terminal to see the server's message."

    assert remote_heads(context) == context.remote_before
    context
  end

  # --- remotes at a path with spaces -------------------------------------------------------

  # It fetches from one folder and pushes to another, so neither address can stand in for
  # the other.
  step "a repository has a remote whose URL is a path containing spaces", context do
    dir = Path.join(Mc.tmp_dir(context.mc, "remotes at"), "my git  repositories")

    [fetch, push] =
      for name <- ["shop notes.git", "shop notes push.git"], do: Path.join(dir, name)

    File.mkdir_p!(dir)
    for bare <- [fetch, push], do: World.git!(dir, ["init", "-q", "--bare", "-b", "main", bare])

    git(context, ["remote", "rename", "origin", "elsewhere"])
    git(context, ["remote", "add", "notes", fetch])
    git(context, ["remote", "set-url", "--push", "notes", push])

    Map.merge(context, %{
      spaced: %{fetch: fetch, push: push},
      remotes: git(context, ~w(remote -v))
    })
  end

  # Publishing is where the MC ensures a remote: the host answers with the repository's
  # addresses, which a remote may already be at.
  step "the MC lists remotes or ensures that remote exists", context do
    %{fetch: fetch, push: push} = context.spaced

    context =
      World.cli_rules(World.fake_cli(context, ["gh", "glab"]), [
        %{"cmd" => "glab", "args" => ["api namespaces/acme"], "stdout" => %{"id" => 42}},
        %{
          "cmd" => "glab",
          "args" => ["api --method POST projects "],
          "stdout" => %{
            "path_with_namespace" => "acme/notes",
            "web_url" => fetch,
            "ssh_url_to_repo" => push
          }
        }
      ])

    listed = HalC2.Git.listed_remotes(context.cwd)

    {reply, context} =
      World.call(context, "sourceControl.publishRepository", %{
        "cwd" => context.cwd,
        "provider" => "gitlab",
        "repository" => "acme/notes",
        "visibility" => "private",
        "protocol" => "https"
      })

    Map.merge(context, %{listed: listed, reply: reply})
  end

  step "the remote's fetch and push URLs are preserved intact and the existing remote is reused",
       context do
    %{fetch: fetch, push: push} = context.spaced
    notes = for {"notes", url, use} <- context.listed, do: {use, url}
    assert notes == [{"fetch", fetch}, {"push", push}]

    assert {:ok, %{"status" => "pushed", "remoteName" => "notes", "remoteUrl" => ^fetch}} =
             context.reply

    assert git(context, ~w(remote -v)) == context.remotes
    assert World.git!(push, ~w(rev-parse main)) == git(context, ~w(rev-parse HEAD))
    context
  end
end
