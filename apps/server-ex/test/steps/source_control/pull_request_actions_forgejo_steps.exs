defmodule HalC2.Steps.SourceControl.PullRequestActionsForgejo do
  @moduledoc """
  Forgejo steps of `features/source-control/pull-request-actions.feature`. Forgejo is a
  fake server (`Shared.forgejo_api/3`) holding pull request 7 of `acme/forge` on
  codeberg.org, signed in as "octocat", in an Agent (`context.forgejo_state`): the
  repository's settings and the account's push access, the pull request, its branch
  and its target. A merge or a state change asked of it changes that state, as Forgejo
  would.

  What is offered is what the detail's capabilities and the account's permissions both
  allow (`offered/1`), as a client narrows its page.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.FakeHttp
  alias HalC2.Test.Mc.World

  @repository "acme/forge"
  @api "/api/v1/repos/#{@repository}"
  @number 7
  @head "1111111111111111111111111111111111111111"
  @base "2222222222222222222222222222222222222222"

  # --- the repository and its pull request ----------------------------------------------

  @mergeable %{
    "it is mergeable" => true,
    "it is not mergeable" => false,
    "it says nothing" => nil
  }

  step ~r/^a Forgejo pull request whose host says (?<answer>.+)$/, %{args: [answer]} = context do
    forgejo(context, pull: %{"mergeable" => Map.fetch!(@mergeable, answer)})
  end

  step "an open pull request in a Forgejo repository that is archived", context do
    forgejo(context, repo: %{"archived" => true})
  end

  step "a Forgejo pull request whose conversation is locked", context do
    forgejo(context, pull: %{"is_locked" => true})
  end

  step "an open Forgejo pull request opened by someone else", context do
    forgejo(context)
  end

  step "a Forgejo pull request the user opened", context do
    forgejo(context, pull: %{"user" => user("octocat")})
  end

  step "the user cannot push to the repository", context do
    push(context, false)
  end

  step "a Forgejo repository that does not allow rebase merges", context do
    forgejo(context, repo: %{"allow_rebase" => false})
  end

  step ~r/^a Forgejo repository whose setting to delete a branch after merging is (?<setting>on|off|not reported by Forgejo)$/,
       %{args: [setting]} = context do
    repo =
      case setting do
        "on" -> %{"default_delete_branch_after_merge" => true}
        "off" -> %{"default_delete_branch_after_merge" => false}
        _ -> %{}
      end

    forgejo(context, repo: repo)
  end

  step "the settings of a Forgejo repository cannot be read", context do
    forgejo(context, repo_unreadable: true)
  end

  step "Forgejo merges a pull request but refuses to delete its branch", context do
    context
    |> forgejo(repo: %{"default_delete_branch_after_merge" => true}, branch_undeletable: true)
    |> merge("merge")
  end

  step "a Forgejo repository that does not allow updating a branch by rebase", context do
    forgejo(context, repo: %{"allow_rebase_update" => false})
  end

  step "a pull request in it that is behind its base", context do
    change(
      context,
      &put_in(&1, [:pull, "merge_base"], "3333333333333333333333333333333333333333")
    )
  end

  step "a Forgejo repository permits only fast-forward merges", context do
    forgejo(context,
      repo: %{
        "allow_merge_commits" => false,
        "allow_squash_merge" => false,
        "allow_rebase" => false,
        "allow_fast_forward_only_merge" => true
      }
    )
  end

  # --- people and labels ------------------------------------------------------------------

  step ~r/^an open change request on (?<host>Forgejo) opened by "(?<author>[^"]+)"$/,
       %{args: [_host, author]} = context do
    context
    |> forgejo(
      pull: %{"user" => user(author), "requested_reviewers" => [user("hubot")]},
      assignees: [author, "hubot", "mona"]
    )
    |> Map.merge(%{people: ["hubot", "mona"], asked: ["hubot"]})
  end

  step ~r/^a pull request on (?<host>Forgejo|Gitea) whose repository has the assignees "hubot", "mona" and "octo"$/,
       %{args: [host]} = context do
    forgejo(context,
      host: if(host == "Gitea", do: "gitea.com", else: "codeberg.org"),
      pull: %{"user" => user("octo")},
      assignees: ["hubot", "mona", "octo"]
    )
  end

  step "{string}, {string} and {string} are each listed once, apart from the pull request's author",
       %{args: logins} = context do
    author = Agent.get(context.forgejo_state, & &1.pull["user"]["login"])
    assert author in logins
    assert Enum.sort(for c <- context.suggested, do: c["login"]) == Enum.sort(logins -- [author])
    :ok
  end

  step "the list is read with one request", context do
    assert [_] = requests(context, "GET", "#{@api}/assignees")
    :ok
  end

  step ~r/^a change request on (?<host>Forgejo) in a repository with more labels than one read holds$/,
       context do
    labels = for n <- 1..600, do: "label-#{n}"
    context |> forgejo(labels: labels) |> Map.put(:labels_read, Enum.take(labels, 500))
  end

  step "an open pull request on Forgejo", context do
    forgejo(context, number: 42, labels: ["bug", "tax"])
  end

  step "the user adds the labels {string} and {string}", %{args: labels} = context do
    {reply, context} =
      World.call(
        context,
        "pullRequests.setLabels",
        Map.merge(Shared.pr_ref(context), %{"labels" => labels, "applied" => true})
      )

    Map.put(context, :reply, reply)
  end

  step "pull request {int} gets neither label", %{args: [number]} = context do
    assert number == context.pr_number
    assert Agent.get(context.forgejo_state, & &1.pull["labels"]) == []

    assert for(%{"method" => m} = r when m != "GET" <- FakeHttp.requests(context.forgejo), do: r) ==
             []

    :ok
  end

  # --- looking and acting ---------------------------------------------------------------

  step "a reader without write access looks at its actions", context do
    context |> push(false) |> Map.put(:offered, offered(Shared.pr_detail!(context)))
  end

  step "a user who may push looks at its actions", context do
    context |> push(true) |> Map.put(:offered, offered(Shared.pr_detail!(context)))
  end

  step "the user looks at the actions of one of its pull requests", context do
    Map.put(context, :offered, offered(Shared.pr_detail!(context)))
  end

  step "the user merges one of its pull requests", context do
    merge(context, "merge")
  end

  # The method the page offers first, as the merge button does.
  step "the user merges an eligible pull request", context do
    [method | _] = offered(Shared.pr_detail!(context)).merge_methods
    merge(context, method)
  end

  # --- what is offered ------------------------------------------------------------------

  step "no action, comment, review, review request or label change is offered", context do
    offered = offered!(context)
    assert offered.actions == []
    refute offered.comment
    assert offered.verdicts == []
    refute offered.request_reviewers
    refute offered.labels
    :ok
  end

  step "commenting is not offered", context do
    refute offered!(context).comment
    :ok
  end

  step "a user with write access may still comment", context do
    context = push(context, true)
    assert offered(Shared.pr_detail!(context)).comment

    {reply, context} =
      World.call(
        context,
        "pullRequests.comment",
        Map.put(Shared.pr_ref(context), "body", "Noted")
      )

    assert {:ok, _} = reply
    assert [%{"body" => body}] = requests(context, "POST", "#{@api}/issues/#{@number}/comments")
    assert JSON.decode!(body) == %{"body" => "Noted"}
    context
  end

  step "merging, updating the branch and changing labels are not offered", context do
    offered = offered!(context)
    refute "merge" in offered.actions
    refute "update-branch" in offered.actions
    refute offered.labels
    :ok
  end

  step "closing and asking for reviews are not offered either", context do
    offered = offered!(context)
    refute "close" in offered.actions
    refute offered.request_reviewers
    :ok
  end

  step "closing, reopening and asking for reviews are offered", context do
    offered = offered!(context)
    assert "close" in offered.actions
    assert "reopen" in offered.actions
    assert offered.request_reviewers
    :ok
  end

  step "rebase is not among the merge methods offered", context do
    refute "rebase" in offered!(context).merge_methods
    :ok
  end

  # The repository says nothing of merge commits or squashing here.
  step "a repository that reports nothing about a method is taken as allowing it", context do
    offered = offered!(context)
    assert "merge" in offered.merge_methods
    assert "squash" in offered.merge_methods
    :ok
  end

  step "updating the branch is offered by merge only", context do
    offered = offered!(context)
    assert offered.behind
    assert "update-branch" in offered.actions
    assert offered.update_methods == ["merge"]
    :ok
  end

  # --- what came of it ------------------------------------------------------------------

  step ~r/^its branch is (?<outcome>deleted|kept)$/, %{args: [outcome]} = context do
    assert {:ok, _} = context.reply
    state = Agent.get(context.forgejo_state, & &1)
    assert state.pull["merged"] == true
    assert state.branch == if(outcome == "deleted", do: :deleted, else: :kept)
    :ok
  end

  step "the pull request is not merged and the user is told why", context do
    assert {:error, _, %{"detail" => detail}} = context.reply
    assert is_binary(detail) and detail != ""
    assert requests(context, "POST", "#{@api}/pulls/#{@number}/merge") == []
    refute Agent.get(context.forgejo_state, & &1.pull["merged"])
    :ok
  end

  step "the user is told the pull request was merged", context do
    assert {:ok, _} = context.reply
    assert Agent.get(context.forgejo_state, & &1.pull["merged"])
    :ok
  end

  step "the target advances to the head without a merge commit", context do
    assert {:ok, _} = context.reply
    assert [%{"body" => body}] = requests(context, "POST", "#{@api}/pulls/#{@number}/merge")
    assert JSON.decode!(body)["Do"] == "fast-forward-only"
    state = Agent.get(context.forgejo_state, & &1)
    assert state.target == @head
    assert state.pull["merge_commit_sha"] == @head
    :ok
  end

  # --- the fake -------------------------------------------------------------------------

  # Makes the project and the fake server, `opts` reshaping the repository (`:repo`) and
  # the pull request (`:pull`), or making the repository unreadable or its branch
  # undeletable; `:number` and `:host` place it elsewhere, `:assignees` (logins) and
  # `:labels` (names) are the repository's.
  defp forgejo(context, opts \\ []) do
    context = World.create_project(context, @repository)
    root = World.project(context, @repository).root
    host = opts[:host] || "codeberg.org"
    number = opts[:number] || @number
    World.git!(root, ["remote", "add", "origin", "https://#{host}/#{@repository}.git"])

    state =
      ExUnit.Callbacks.start_supervised!(
        {Agent,
         fn ->
           %{
             repo:
               Map.merge(
                 %{
                   "full_name" => @repository,
                   "permissions" => %{"pull" => true, "push" => true}
                 },
                 opts[:repo] || %{}
               ),
             pull: Map.merge(pull(number), opts[:pull] || %{}),
             assignees: Enum.map(opts[:assignees] || [], &user/1),
             labels:
               for(
                 {name, id} <- Enum.with_index(opts[:labels] || [], 1),
                 do: %{"id" => id, "name" => name, "color" => "0e8a16", "description" => ""}
               ),
             repo_unreadable: opts[:repo_unreadable] == true,
             branch_undeletable: opts[:branch_undeletable] == true,
             branch: :kept,
             target: @base
           }
         end},
        id: :forgejo_state
      )

    context
    |> Shared.forgejo_api(routes(state, number), host)
    |> Map.merge(%{forgejo_state: state, pr_repository: @repository, pr_number: number})
  end

  defp pull(number) do
    %{
      "number" => number,
      "title" => "Forge work",
      "body" => "",
      "html_url" => "https://codeberg.org/#{@repository}/pulls/#{number}",
      "state" => "open",
      "merged" => false,
      "mergeable" => true,
      "is_locked" => false,
      "user" => user("hubot"),
      "labels" => [],
      "requested_reviewers" => [],
      "created_at" => "2026-12-01T10:00:00Z",
      "updated_at" => "2026-12-02T10:00:00Z",
      "merge_base" => @base,
      "base" => %{"ref" => "main", "sha" => @base, "repo" => %{"full_name" => @repository}},
      "head" => %{
        "ref" => "feature/forge",
        "sha" => @head,
        "repo" => %{"full_name" => @repository}
      }
    }
  end

  defp user(login), do: %{"login" => login, "full_name" => "", "avatar_url" => ""}

  defp routes(state, number) do
    %{
      "/api/v1/user" => {200, user("octocat")},
      @api => fn _conn ->
        case Agent.get(state, & &1) do
          %{repo_unreadable: true} -> {500, %{"message" => "The repository could not be read."}}
          %{repo: repo} -> {200, repo}
        end
      end,
      # The assignees come whole whatever page is asked for; labels come a page at a time.
      "#{@api}/assignees" => fn _conn -> {200, Agent.get(state, & &1.assignees)} end,
      "#{@api}/labels" => fn conn ->
        %{"page" => page, "limit" => limit} = Plug.Conn.fetch_query_params(conn).query_params
        {page, limit} = {String.to_integer(page), String.to_integer(limit)}
        {200, state |> Agent.get(& &1.labels) |> Enum.slice((page - 1) * limit, limit)}
      end,
      "#{@api}/issues/#{number}/labels" => fn conn ->
        ids = JSON.decode!(conn.assigns.fake_http_body)["labels"]

        Agent.update(state, fn s ->
          put_in(s, [:pull, "labels"], Enum.filter(s.labels, &(&1["id"] in ids)))
        end)

        {200, []}
      end,
      "#{@api}/pulls/#{number}" => fn conn ->
        if conn.method == "PATCH" do
          wanted = JSON.decode!(conn.assigns.fake_http_body)["state"]
          Agent.update(state, &put_in(&1, [:pull, "state"], wanted))
        end

        {200, Agent.get(state, & &1.pull)}
      end,
      "#{@api}/pulls/#{number}/merge" => fn conn -> merged(state, conn) end,
      "#{@api}/pulls/#{number}/update" => {200, %{}},
      "#{@api}/issues/#{number}/comments" => {201, %{"id" => 1, "body" => "Noted"}},
      "#{@api}/pulls/#{number}/requested_reviewers" => {201, []}
    }
  end

  # Forgejo merges as `Do` says; a fast-forward only merge moves the target to the head
  # and makes no merge commit. With the branch undeletable, the merge stands and the
  # answer is an error.
  defp merged(state, conn) do
    request = JSON.decode!(conn.assigns.fake_http_body)
    delete? = request["delete_branch_after_merge"] == true
    undeletable? = Agent.get(state, & &1.branch_undeletable)
    fast_forward? = request["Do"] == "fast-forward-only"

    Agent.update(state, fn s ->
      %{
        s
        | pull:
            Map.merge(s.pull, %{
              "merged" => true,
              "state" => "closed",
              "merge_commit_sha" => if(fast_forward?, do: @head, else: "merge-commit")
            }),
          branch: if(delete? and not undeletable?, do: :deleted, else: :kept),
          target: if(fast_forward?, do: @head, else: "merge-commit")
      }
    end)

    if delete? and undeletable?,
      do: {500, %{"message" => "The branch could not be deleted."}},
      else: {200, %{}}
  end

  defp change(context, fun) do
    Agent.update(context.forgejo_state, fun)
    context
  end

  defp push(context, push?) do
    change(context, &put_in(&1, [:repo, "permissions", "push"], push?))
  end

  defp merge(context, method) do
    {reply, context} =
      World.call(
        context,
        "pullRequests.runAction",
        Map.merge(Shared.pr_ref(context), %{"action" => "merge", "mergeMethod" => method})
      )

    Map.put(context, :reply, reply)
  end

  defp requests(context, method, path),
    do:
      for(
        %{"method" => ^method, "path" => ^path} = r <- FakeHttp.requests(context.forgejo),
        do: r
      )

  defp offered!(context), do: context[:offered] || offered(Shared.pr_detail!(context))

  # What the page offers: what the host can do and the account may.
  defp offered(%{"capabilities" => caps, "viewerPermissions" => may} = detail) do
    allowed = detail["mergeCapabilities"] || %{}

    %{
      actions: Enum.filter(caps["actions"], &(&1 in may["actions"])),
      comment: caps["comment"] and may["comment"],
      verdicts: Enum.filter(caps["review"]["verdicts"], &(&1 in may["verdicts"])),
      request_reviewers: caps["reviewers"]["request"] and may["requestReviewers"],
      labels: caps["labels"] and may["labels"],
      merge_methods: Enum.filter(caps["mergeMethods"], &(allowed[&1] == true)),
      update_methods: Enum.filter(caps["updateMethods"] || [], &(&1 in may["updateMethods"])),
      behind: detail["baseComparison"] == "behind"
    }
  end
end
