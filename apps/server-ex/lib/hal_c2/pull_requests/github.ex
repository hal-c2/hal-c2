defmodule HalC2.PullRequests.GitHub do
  @moduledoc """
  GitHub pull requests through the `gh` CLI, for `HalC2.PullRequests`: reads and writes
  in the shapes of `packages/contracts/src/pullRequest.ts`.

  Calls take a context `%{cwd:, host:, repository:, number:}`: `owner/name` on
  `host`, read through the checkout at `cwd`. Failures are `{:error, {reason,
  detail}}` with `reason` one of `:missing`, `:unauthenticated`, `:rate_limited`,
  `:not_found` or `:failed` (`HalC2.GitHub`). Words a reader wrote travel over stdin rather than argv, which process
  listings show. The executable is `Application.get_env(:hal_c2, :gh_command, "gh")`.
  """

  alias HalC2.PullRequests.{Held, SeenCommit}

  require Logger

  @page 100
  @thread_pages 10
  @files_viewed_pages 5
  @file_lines_pages 10
  @approval_limit 1_000

  @list_fields "number,title,url,author,headRefName,headRefOid,baseRefName,state,isDraft,mergeable,reviewDecision,additions,deletions,createdAt,updatedAt,mergedAt,reviewRequests,latestReviews,labels,statusCheckRollup"
  @list_page 50
  @list_least_page 10
  # The most pull requests one `--head` look-up of a branch reads, so the repository's
  # own is found past forks' branches of the same name (`branch_pull_request/2`).
  @head_most 10
  # The most open pull requests one read of a repository takes in (`open_pull_requests/3`).
  @open_most 2_000
  @list_states %{"open" => ["OPEN"], "closed" => ["CLOSED"], "merged" => ["MERGED"]}
  @search_states %{
    "open" => ["is:open"],
    "closed" => ["is:closed", "is:unmerged"],
    "merged" => ["is:merged"]
  }
  @detail_fields @list_fields <>
                   ",body,changedFiles,closedAt,isCrossRepository,headRepositoryOwner,headRefOid,autoMergeRequest"

  @actions ~w(merge ready draft close reopen update-branch enable-auto-merge disable-auto-merge revert approve-workflows allow-maintainer-edits stop-maintainer-edits)
  @verdicts ~w(comment approve request-changes)

  @doc "What GitHub can do, as `PullRequestCapabilities`. Stack actions are not served."
  def capabilities,
    do: %{
      "diff" => true,
      "comment" => true,
      "actions" => @actions,
      "deleteBranch" => true,
      "mergeMethods" => ~w(merge squash rebase),
      "updateMethods" => ~w(merge rebase),
      "search" => true,
      "reactions" => true,
      "viewedFiles" => "host",
      "review" => %{
        "inlineComment" => true,
        "reply" => true,
        "resolve" => true,
        "verdicts" => @verdicts
      },
      "reviewers" => %{"request" => true, "listCandidates" => true},
      "edit" => %{"changeRequest" => true, "comment" => true},
      "stacks" => true,
      "stackActions" => true,
      "labels" => true,
      "referenceSigils" => ["#"]
    }

  # --- queries ----------------------------------------------------------------------

  @reaction_groups """
  reactionGroups {
    content
    viewerHasReacted
    reactors(first: 10) {
      totalCount
      nodes { ... on User { login } ... on Bot { login } ... on Organization { login } ... on Mannequin { login } }
    }
  }
  """

  @core_query """
  query($owner: String!, $name: String!, $number: Int!, $headRef: String!) {
    repository(owner: $owner, name: $name) {
      mergeCommitAllowed squashMergeAllowed rebaseMergeAllowed autoMergeAllowed viewerPermission
      pullRequest(number: $number) {
        number title url body state isDraft mergeable mergeStateStatus reviewDecision
        additions deletions changedFiles createdAt updatedAt mergedAt closedAt
        headRefName baseRefName headRefOid isCrossRepository maintainerCanModify
        headRepositoryOwner { login }
        headRef { id } headRepository { nameWithOwner viewerPermission defaultBranchRef { name } }
        author { login avatarUrl ... on User { id name } }
        autoMergeRequest { mergeMethod }
        viewerCanUpdate viewerDidAuthor viewerCanUpdateBranch
        baseRef { compare(headRef: $headRef) { behindBy } }
        reviewRequests(first: 100) {
          nodes { requestedReviewer { ... on User { login name avatarUrl } ... on Bot { login avatarUrl } ... on Team { slug name avatarUrl organization { login } } } }
        }
        latestReviews(first: 50) { nodes { isMinimized state author { login } } }
        labels(first: 100) { nodes { name color } }
        commits(last: 1) {
          nodes { commit { statusCheckRollup { contexts(first: 100) {
            nodes {
              __typename
              ... on StatusContext { context state targetUrl createdAt description }
              ... on CheckRun {
                name status conclusion startedAt completedAt detailsUrl
                checkSuite { workflowRun { workflow { name } } }
              }
            }
            pageInfo { hasNextPage }
          } } } }
        }
      }
    }
  }
  """

  @list_node """
  number title url author { __typename login ... on User { name } }
  headRefName headRefOid baseRefName state isDraft mergeable reviewDecision
  additions deletions createdAt updatedAt mergedAt autoMergeRequest { mergeMethod }
  reviewRequests(first: 50) {
    nodes { requestedReviewer { __typename ... on User { login } ... on Bot { login } ... on Mannequin { login } ... on Team { slug name } } }
  }
  latestReviews(first: 50) { nodes { isMinimized state author { login } } }
  labels(first: 100) { nodes { name color } }
  commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
  """

  @latest_reviews_query """
  query PullRequestLatestReviews($owner: String!, $name: String!, $number: Int!) {
    repository(owner: $owner, name: $name) {
      pullRequest(number: $number) { latestReviews(first: 50) { nodes { isMinimized state } } }
    }
  }
  """

  @list_search_query """
  query PullRequestListSearch($q: String!, $first: Int!, $after: String) {
    search(query: $q, type: ISSUE, first: $first, after: $after) {
      pageInfo { hasNextPage endCursor }
      nodes { ... on PullRequest { #{@list_node} } }
    }
  }
  """

  # How many pull requests the search index holds for a repository, without reading any.
  @list_indexed_query """
  query PullRequestListIndexed($q: String!) {
    search(query: $q, type: ISSUE, first: 1) { issueCount }
  }
  """

  @list_repository_query """
  query PullRequestListRepository($owner: String!, $name: String!, $states: [PullRequestState!], $first: Int!, $after: String) {
    repository(owner: $owner, name: $name) {
      pullRequests(states: $states, first: $first, after: $after, orderBy: { field: UPDATED_AT, direction: DESC }) {
        pageInfo { hasNextPage endCursor }
        nodes { #{@list_node} }
      }
    }
  }
  """

  # A repository's open pull requests, as little of each as matching a branch or a
  # commit to one needs (`open_pull_requests/3`).
  @list_open_query """
  query PullRequestListOpen($owner: String!, $name: String!, $first: Int!, $after: String) {
    repository(owner: $owner, name: $name) {
      pullRequests(states: [OPEN], first: $first, after: $after, orderBy: { field: UPDATED_AT, direction: DESC }) {
        pageInfo { hasNextPage endCursor }
        nodes { number title url state isDraft headRefName headRefOid baseRefName updatedAt isCrossRepository }
      }
    }
  }
  """

  @preview_query """
  query($owner: String!, $name: String!, $number: Int!) {
    repository(owner: $owner, name: $name) {
      pullRequest(number: $number) {
        number title url state isDraft createdAt
        author { login avatarUrl ... on User { name } }
      }
    }
  }
  """

  @threads_query """
  query($owner: String!, $name: String!, $number: Int!, $cursor: String) {
    viewer { login }
    repository(owner: $owner, name: $name) {
      pullRequest(number: $number) {
        reviewThreads(first: #{@page}, after: $cursor) {
          pageInfo { hasNextPage endCursor }
          nodes {
            id isResolved isOutdated path line diffSide
            comments(first: 10) {
              totalCount
              pageInfo { hasNextPage endCursor }
              nodes { id isMinimized author { __typename login avatarUrl ... on Node { id } } authorAssociation body createdAt url #{@reaction_groups} }
            }
          }
        }
        viewerCanUpdate viewerDidAuthor
        author { __typename login avatarUrl }
        #{@reaction_groups}
        comments(first: #{@page}) { nodes { id isMinimized author { __typename login avatarUrl } #{@reaction_groups} } }
        reviews(first: #{@page}) { nodes { id isMinimized author { __typename login avatarUrl } #{@reaction_groups} } }
        reviewRequests(first: 50) {
          nodes { requestedReviewer { ... on User { login name avatarUrl } ... on Bot { __typename login avatarUrl } } }
        }
        latestReviews(first: 50) { nodes { isMinimized state author { __typename login avatarUrl } } }
        reviewDismissals: timelineItems(itemTypes: [REVIEW_DISMISSED_EVENT], first: #{@page}) {
          nodes { ... on ReviewDismissedEvent { dismissalMessage review { id } } }
        }
        commits(last: #{@page}) {
          nodes { commit {
            oid messageHeadline committedDate additions deletions
            parents(first: 1) { totalCount }
            authors(first: 3) { nodes { name avatarUrl user { login } } }
          } }
        }
      }
    }
  }
  """

  @thread_comments_query """
  query($owner: String!, $name: String!, $number: Int!, $threadId: ID!, $cursor: String) {
    viewer { login }
    repository(owner: $owner, name: $name) { pullRequest(number: $number) { id } }
    node(id: $threadId) {
      ... on PullRequestReviewThread {
        pullRequest { id }
        comments(first: #{@page}, after: $cursor) {
          pageInfo { hasNextPage endCursor }
          nodes { id isMinimized author { __typename login avatarUrl ... on Node { id } } authorAssociation body createdAt url #{@reaction_groups} }
        }
      }
    }
  }
  """

  @node_id_query """
  query($owner: String!, $name: String!, $number: Int!) {
    repository(owner: $owner, name: $name) { pullRequest(number: $number) { id } }
  }
  """

  @node_head_query """
  query($owner: String!, $name: String!, $number: Int!) {
    repository(owner: $owner, name: $name) { pullRequest(number: $number) { id headRefOid } }
  }
  """

  @subject_query """
  query($owner: String!, $name: String!, $number: Int!, $subjectId: ID!) {
    repository(owner: $owner, name: $name) { pullRequest(number: $number) { id } }
    node(id: $subjectId) {
      id
      ... on IssueComment { pullRequest { id } }
      ... on PullRequestReviewComment { pullRequest { id } }
      ... on PullRequestReview { pullRequest { id } }
    }
  }
  """

  @permissions_query """
  query($owner: String!, $name: String!, $number: Int!) {
    repository(owner: $owner, name: $name) {
      mergeCommitAllowed squashMergeAllowed rebaseMergeAllowed autoMergeAllowed viewerPermission
      pullRequest(number: $number) {
        id isDraft#QUEUE headRefOid mergeStateStatus isCrossRepository state maintainerCanModify
        headRefName headRef { id } headRepository { viewerPermission defaultBranchRef { name } }
        viewerCanUpdate viewerDidAuthor }
    }
  }
  """

  # The branch of a pull request: where it is, what it is at now, and the open pull
  # requests from it.
  @branch_query """
  query($owner: String!, $name: String!, $number: Int!) {
    repository(owner: $owner, name: $name) {
      viewerPermission
      pullRequest(number: $number) {
        state headRefName headRefOid isCrossRepository
        headRef { target { oid } associatedPullRequests(states: OPEN, first: 1) { nodes { number } } }
        headRepository { id nameWithOwner viewerPermission defaultBranchRef { name } }
      }
    }
  }
  """

  @into_branch_query """
  query($repository: ID!, $branch: String!) {
    node(id: $repository) {
      ... on Repository { pullRequests(baseRefName: $branch, states: OPEN, first: 1) { nodes { number } } }
    }
  }
  """

  # GitHub compares `beforeOid` as it deletes, which an all-zero `afterOid` asks for.
  # https://docs.github.com/en/graphql/reference/git
  @delete_branch_mutation """
  mutation($repository: ID!, $branch: GitRefname!, $last: GitObjectID!, $none: GitObjectID!) {
    updateRefs(input: { repositoryId: $repository, refUpdates: [{ name: $branch, beforeOid: $last, afterOid: $none }] }) { clientMutationId }
  }
  """

  @reviewer_candidates_query """
  query($owner: String!, $name: String!, $number: Int!, $query: String) {
    repository(owner: $owner, name: $name) {
      assignableUsers(first: #{@page}, query: $query) { pageInfo { hasNextPage } nodes { login name avatarUrl } }
      pullRequest(number: $number) {
        author { login }
        reviewRequests(first: #{@page}) {
          nodes { requestedReviewer {
            ... on User { login name avatarUrl }
            ... on Team { slug name avatarUrl }
            ... on Bot { login avatarUrl }
          } }
        }
      }
    }
  }
  """

  @label_candidates_query """
  query($owner: String!, $name: String!, $number: Int!) {
    repository(owner: $owner, name: $name) {
      labels(first: #{@page}, orderBy: { field: NAME, direction: ASC }) {
        pageInfo { hasNextPage }
        nodes { name color description }
      }
      pullRequest(number: $number) { labels(first: #{@page}) { nodes { name } } }
    }
  }
  """

  # `search` covers issues and pull requests alike, though not by number: one named exactly
  # is read beside it.
  @reference_fields """
  __typename
  ... on Issue { number title state }
  ... on PullRequest { number title state }
  """
  @references_query """
  query PullRequestReferences(
    $owner: String!, $name: String!, $number: Int!, $exact: Boolean!,
    $recent: String!, $titled: String!, $typed: Boolean!
  ) {
    repository(owner: $owner, name: $name) @include(if: $exact) {
      issueOrPullRequest(number: $number) { #{@reference_fields} }
    }
    titled: search(query: $titled, type: ISSUE, first: 20) @include(if: $typed) {
      nodes { #{@reference_fields} }
    }
    recent: search(query: $recent, type: ISSUE, first: 20) { nodes { #{@reference_fields} } }
  }
  """

  # Who opened a pull request, who supplied its head and who asked for its review,
  # with the standing GitHub gives each in the repository (`trust/2`). Every actor
  # carries its account's node `id` and kind, which a rename does not change, beside
  # its login, which one does. GitHub's `Actor` has no `id` of its own, so it is read
  # from the node behind it. Named, so a fake GitHub can tell it apart.
  @trust_actor "__typename login ... on Node { id }"
  @trust_query """
  query PullRequestTrust($owner: String!, $name: String!, $number: Int!) {
    viewer { login id }
    repository(owner: $owner, name: $name) {
      pullRequest(number: $number) {
        author { #{@trust_actor} }
        authorAssociation
        isCrossRepository
        headRefOid
        baseRefName
        baseRef { target { oid } }
        headRepositoryOwner { __typename login id }
        commits(first: 100) {
          pageInfo { hasNextPage }
          nodes { commit {
            signature {
              isValid
              wasSignedByGitHub
              signer { __typename login id }
            }
          } }
        }
        comments(last: 100) { nodes { author { #{@trust_actor} } authorAssociation body createdAt } }
        timelineItems(last: 100, itemTypes: [LABELED_EVENT, REVIEW_REQUESTED_EVENT, HEAD_REF_FORCE_PUSHED_EVENT]) {
          pageInfo { hasPreviousPage }
          nodes {
            __typename
            ... on LabeledEvent { createdAt actor { #{@trust_actor} } label { name } }
            ... on ReviewRequestedEvent {
              createdAt
              actor { #{@trust_actor} }
              requestedReviewer { ... on User { login } }
            }
            ... on HeadRefForcePushedEvent { createdAt actor { #{@trust_actor} } }
          }
        }
      }
    }
  }
  """

  @files_viewed_query """
  query($owner: String!, $name: String!, $number: Int!, $after: String) {
    repository(owner: $owner, name: $name) {
      pullRequest(number: $number) {
        files(first: 100, after: $after) {
          pageInfo { hasNextPage endCursor }
          nodes { path viewerViewedState }
        }
      }
    }
  }
  """

  @file_lines_query """
  query($owner: String!, $name: String!, $number: Int!, $after: String) {
    repository(owner: $owner, name: $name) {
      pullRequest(number: $number) {
        additions deletions
        files(first: 100, after: $after) {
          pageInfo { hasNextPage endCursor }
          nodes { path additions deletions }
        }
      }
    }
  }
  """

  @reply_mutation """
  mutation($threadId: ID!, $body: String!) {
    addPullRequestReviewThreadReply(input: { pullRequestReviewThreadId: $threadId, body: $body }) { comment { id } }
  }
  """

  @reaction_mutations %{
    true => """
    mutation($subjectId: ID!, $content: ReactionContent!) {
      addReaction(input: { subjectId: $subjectId, content: $content }) { reaction { content } }
    }
    """,
    false => """
    mutation($subjectId: ID!, $content: ReactionContent!) {
      removeReaction(input: { subjectId: $subjectId, content: $content }) { reaction { content } }
    }
    """
  }

  @resolution_mutations %{
    true => """
    mutation($threadId: ID!) { resolveReviewThread(input: { threadId: $threadId }) { thread { isResolved } } }
    """,
    false => """
    mutation($threadId: ID!) { unresolveReviewThread(input: { threadId: $threadId }) { thread { isResolved } } }
    """
  }

  @update_mutation """
  mutation($pullRequestId: ID!, $title: String, $body: String) {
    updatePullRequest(input: { pullRequestId: $pullRequestId, title: $title, body: $body }) { pullRequest { id } }
  }
  """

  @maintainer_mutation """
  mutation($pullRequestId: ID!, $allow: Boolean!) {
    updatePullRequest(input: { pullRequestId: $pullRequestId, maintainerCanModify: $allow }) { pullRequest { id } }
  }
  """

  @maintainer_notice "Letting maintainers edit the branch also gives the branch's workflows access to the repository's secrets."

  @revert_mutation """
  mutation($pullRequestId: ID!) {
    revertPullRequest(input: { pullRequestId: $pullRequestId }) { revertPullRequest { id } }
  }
  """

  @comment_mutations %{
    "issue-comment" => """
    mutation($commentId: ID!, $body: String!) {
      updateIssueComment(input: { id: $commentId, body: $body }) { issueComment { id } }
    }
    """,
    "review-comment" => """
    mutation($commentId: ID!, $body: String!) {
      updatePullRequestReviewComment(input: { pullRequestReviewCommentId: $commentId, body: $body }) {
        pullRequestReviewComment { id }
      }
    }
    """
  }

  @reactions %{
    "THUMBS_UP" => "thumbs-up",
    "THUMBS_DOWN" => "thumbs-down",
    "LAUGH" => "laugh",
    "HOORAY" => "hooray",
    "CONFUSED" => "confused",
    "HEART" => "heart",
    "ROCKET" => "rocket",
    "EYES" => "eyes"
  }

  # --- gh --------------------------------------------------------------------------

  @doc "Runs `gh args` in `cwd` through the rate limit gate (`HalC2.GitHub.gh/3`)."
  defdelegate gh(cwd, args, opts \\ []), to: HalC2.GitHub

  defp gh_json(cwd, args, opts \\ []) do
    with {:ok, out} <- gh(cwd, args, opts) do
      case String.trim(out) do
        "" -> {:ok, nil}
        text -> decoded(JSON.decode(text))
      end
    end
  end

  defp decoded({:ok, value}), do: {:ok, value}
  defp decoded(_), do: {:error, {:failed, "GitHub answered in an unexpected shape."}}

  @doc "A GraphQL document and its variables, sent over stdin; the answer's `data`."
  def graphql(ctx, query, variables \\ %{}) do
    input = JSON.encode!(%{"query" => query, "variables" => variables})

    case gh_json(ctx.cwd, ["api", "graphql", "--hostname", ctx.host, "--input", "-"],
           input: input,
           partial: &beside_the_answer?/1
         ) do
      {:ok, %{"data" => %{} = data}} -> {:ok, data}
      {:ok, _} -> decoded(:error)
      error -> error
    end
  end

  # `graphql/3` for a document whose fields may fail one by one: `{:ok, data, errors}`
  # with the answer's own `errors`, `[]` when there were none.
  defp graphql_partial(ctx, query, variables \\ %{}) do
    input = JSON.encode!(%{"query" => query, "variables" => variables})

    case gh_json(ctx.cwd, ["api", "graphql", "--hostname", ctx.host, "--input", "-"],
           input: input,
           partial: true
         ) do
      {:ok, %{"data" => %{} = data} = body} -> {:ok, data, List.wrap(body["errors"])}
      {:ok, _} -> decoded(:error)
      error -> error
    end
  end

  # Whether the rest of the answer stands beside every error: GitHub refuses to show the
  # app a requested reviewer (a team or user its token may not see) or the fork the pull
  # request came from (an organisation's own sign-in guards it), has no head ref to
  # compare the base with, or no issue of the number typed. What the error names comes
  # back null.
  defp beside_the_answer?(errors),
    do: Enum.all?(errors, &(hidden_reviewer?(&1) or missing_part?(&1)))

  defp missing_part?(%{"type" => "NOT_FOUND", "path" => ["repository" | path]}),
    do: path in [["pullRequest", "baseRef", "compare"], ["issueOrPullRequest"]]

  defp missing_part?(%{"type" => "FORBIDDEN", "path" => ["repository", "pullRequest", part | _]}),
    do: part == "headRepository"

  defp missing_part?(_), do: false

  defp hidden_reviewer?(%{"type" => "FORBIDDEN", "path" => [_ | _] = path}),
    do: List.last(path) == "requestedReviewer"

  defp hidden_reviewer?(_), do: false

  # The answer's errors that are not a pull request GitHub no longer has, a reviewer it
  # hides, a failed read of one's comments or reviews (`activity_unread/1`) or check
  # suites (`unlisted_runs/1`), nor one it refuses this account (`refused/1`): none means
  # the rest is an answer.
  defp other_errors(errors) do
    case Enum.reject(
           errors,
           &(is_map(&1) and
               (&1["type"] == "NOT_FOUND" or hidden_reviewer?(&1) or activity_alias(&1) != nil or
                  suites?(&1) or refused_alias(&1) != nil))
         ) do
      [] -> nil
      [%{"message" => message} | _] when is_binary(message) -> {:failed, message}
      _ -> {:failed, "GitHub answered the summaries with an error."}
    end
  end

  defp suites?(%{"path" => [_ | _] = path}), do: "checkSuites" in path
  defp suites?(_error), do: false

  # The aliases whose comments or reviews GitHub could not read (upstream #33452): their
  # summaries carry no activity, and keep their checks, state and merge queue news.
  # Maps each such alias to the kind of failure: the field and GitHub's message.
  defp activity_unread(errors) do
    for error <- errors, alias = activity_alias(error), into: %{} do
      [_, _, field | _] = error["path"]
      {alias, {field, error["message"]}}
    end
  end

  # The warning for an unread pull request is logged once per failure kind and says so
  # again only when the kind changes or a read in between succeeded, so a failure GitHub
  # keeps repeating does not fill the log on every sweep.
  defp note_unread(ctx, repository, number, unread_kind) do
    table = HalC2.GitHub.Limits.unread_table()
    key = {ctx.host, String.downcase(repository), number}
    told = if table, do: :ets.lookup(table, key), else: []

    case {unread_kind, told} do
      {nil, []} ->
        :ok

      {nil, _told} ->
        :ets.delete(table, key)

      {kind, [{_, kind}]} ->
        :ok

      {{field, message} = kind, _} ->
        Logger.warning(
          "pull request #{repository}##{number} on #{ctx.host}: its #{field} were not " <>
            "read (#{message}); its other news stands"
        )

        if table, do: :ets.insert(table, {key, kind})
    end

    :ok
  end

  defp activity_alias(%{"path" => [alias, "pullRequest", field | _]})
       when is_binary(alias) and field in ["comments", "reviews"],
       do: alias

  defp activity_alias(_error), do: nil

  # The aliases whose repository or pull request GitHub refuses this account (a
  # `FORBIDDEN` there, such as an organization's SAML enforcement or a token without
  # access), each with GitHub's message: those are answered `{:error, {:forbidden,
  # message}}`, and the rest of the batch stands (upstream #29450).
  defp refused(errors) do
    for error <- errors, alias = refused_alias(error), into: %{} do
      {alias, error["message"] || "GitHub refused access to it."}
    end
  end

  defp refused_alias(%{"type" => "FORBIDDEN", "path" => [alias | rest]})
       when is_binary(alias) and rest in [[], ["pullRequest"]],
       do: alias

  defp refused_alias(_error), do: nil

  @doc "A REST call against the repository's own API root (`method`, `input`)."
  def rest_api(ctx, path, opts \\ []), do: rest(ctx, path, opts)

  # A REST call against the repository's own API root.
  defp rest(ctx, path, opts \\ []) do
    {owner, name} = split(ctx.repository)

    args =
      ["api", "--hostname", ctx.host] ++
        if(opts[:method], do: ["--method", opts[:method]], else: []) ++
        ["repos/#{owner}/#{name}/#{path}"] ++
        if(opts[:input], do: ["--input", "-"], else: [])

    gh_json(ctx.cwd, args, Keyword.take(opts, [:input, :timeout]))
  end

  # `gh` resolves a bare `owner/repo` against github.com; naming the host keeps an
  # Enterprise repository on its own install.
  defp repo_args(ctx), do: ["--repo", "#{ctx.host}/#{ctx.repository}"]

  defp vars(ctx) do
    {owner, name} = split(ctx.repository)
    %{"owner" => owner, "name" => name, "number" => ctx.number}
  end

  defp split(repository) do
    [owner, name] = String.split(repository, "/", parts: 2)
    {owner, name}
  end

  # --- identity ----------------------------------------------------------------------

  @doc """
  A digest of the token `gh` holds for `host`, or nil when it cannot be read; it tells
  one signed-in account from another without keeping the token.
  """
  def credential_fingerprint(cwd, host) do
    if token = HalC2.GitHub.token(cwd, host),
      do: :crypto.hash(:sha256, token) |> Base.encode16(case: :lower)
  end

  @doc "Who `gh` is signed in as on `host`: `%{\"id\" => id, \"login\" => login}`."
  def viewer(cwd, host) do
    case gh_json(cwd, ["api", "user", "--hostname", host]) do
      {:ok, %{"id" => id, "login" => login}} when is_integer(id) and is_binary(login) ->
        {:ok, %{"id" => Integer.to_string(id), "login" => login}}

      {:ok, _} ->
        {:error, {:failed, "The signed-in account could not be verified."}}

      # A credential that may read pull requests can be refused `GET /user` (a plain 403,
      # not a rate limit, which classifies apart): GraphQL names the same account.
      {:error, {:failed, detail}} = error ->
        if String.contains?(detail, "HTTP 403"),
          do: graphql_viewer(cwd, host, error),
          else: error

      error ->
        error
    end
  end

  defp graphql_viewer(cwd, host, refusal) do
    case graphql(%{cwd: cwd, host: host}, "query { viewer { databaseId login } }") do
      {:ok, %{"viewer" => %{"databaseId" => id, "login" => login}}}
      when is_integer(id) and id > 0 and is_binary(login) and login != "" ->
        {:ok, %{"id" => Integer.to_string(id), "login" => login}}

      _ ->
        refusal
    end
  end

  # --- listing ----------------------------------------------------------------------

  @doc """
  One repository's pull requests. `opts`: state, involvement, viewer, limit, query,
  filters, cursor (`%{boundary: iso}` or nil). The first read is a search sorted by
  update, which a cursor carries on from; GitHub leaves some repositories out of its
  search index, so an empty first answer with no text to match, from a repository
  the index holds nothing for, is read again from the repository's own list, narrowed
  here, and cannot be continued. Reading that list is costly on a busy repository, so
  an empty answer from an indexed one stands.

  Pages start at `opts.page` (nil: the usual size) and shrink when GitHub gives up on
  one (`gave_up?/1`); the answer's `page` is the size the read ended at, nil while that
  is the usual one.
  """
  def list(ctx, opts) do
    read =
      case list_read(ctx, opts, true) do
        {:ok, %{items: []}} = empty ->
          if opts.cursor == nil and String.trim(opts.query || "") == "",
            do: unindexed(ctx, opts, empty),
            else: empty

        other ->
          other
      end

    # Rows carry the stack they belong to, where GitHub can say; a stack read
    # that fails leaves the rows as they are rather than failing the list.
    case read do
      {:ok, %{items: [_ | _]} = page} ->
        memberships = stack_memberships(ctx)

        items =
          Enum.map(page.items, fn item ->
            case memberships[item["number"]] do
              nil -> item
              stack -> Map.put(item, "stack", stack)
            end
          end)

        {:ok, %{page | items: items}}

      other ->
        other
    end
  end

  # Every stack of the repository as `{pull request number => membership}`: its
  # stack's number, its one-based place in it, its size and its base, read a
  # hundred stacks at a time until a short page ends them. Any failure (a
  # host without stacks, a read refused) keeps the memberships already read;
  # a stack that names no base is skipped, since a membership must name one.
  defp stack_memberships(ctx), do: stack_memberships(ctx, 1, %{})

  defp stack_memberships(ctx, page, acc) do
    case rest(ctx, "stacks?per_page=100&page=#{page}") do
      {:ok, stacks} when is_list(stacks) ->
        acc =
          Enum.reduce(stacks, acc, fn stack, acc ->
            case stack_membership(stack) do
              nil -> acc
              entries -> Map.merge(acc, Map.new(entries))
            end
          end)

        if length(stacks) >= 100 and page < 100,
          do: stack_memberships(ctx, page + 1, acc),
          else: acc

      _ ->
        acc
    end
  end

  defp stack_membership(%{"number" => number} = stack)
       when is_integer(number) do
    base = trimmed(if is_map(stack["base"]), do: stack["base"]["ref"], else: stack["base"])
    layers = stack["pull_requests"] || []

    if base do
      for {layer, index} <- Enum.with_index(layers),
          is_integer(layer["number"]) do
        {layer["number"],
         %{
           "number" => number,
           "position" => index + 1,
           "size" => length(layers),
           "base" => base
         }}
      end
    end
  end

  defp stack_membership(_stack), do: nil

  defp unindexed(ctx, opts, empty) do
    q = "repo:#{ctx.repository} is:pr"

    with {:ok, data} <- graphql(ctx, @list_indexed_query, %{"q" => q}) do
      case get_in(data, ["search", "issueCount"]) do
        0 -> list_read(ctx, opts, false)
        n when is_integer(n) -> empty
        _ -> decoded(:error)
      end
    end
  end

  defp list_read(ctx, opts, true) do
    variables = %{"q" => Enum.join(search_terms(ctx, opts), " ")}

    # A continuation asks for the boundary instant inclusively, so the rows
    # already sent at it come back first: read past them, or a page that shares
    # one update time would hand back only what was already listed.
    seen = if opts.cursor, do: opts.cursor.seen || [], else: []

    with {:ok, raw, more, page} <-
           list_pages(
             ctx,
             opts,
             @list_search_query,
             variables,
             ["search"],
             opts.limit + 1 + length(seen)
           ) do
      items =
        raw
        |> Enum.flat_map(&list_node/1)
        |> Enum.reject(
          &(opts.cursor && &1["updatedAt"] == opts.cursor.boundary && &1["number"] in seen)
        )

      truncated = length(items) > opts.limit or more

      {:ok,
       %{items: Enum.take(items, opts.limit), truncated: truncated, sorted: true, page: page}}
    end
  end

  defp list_read(ctx, opts, false) do
    {owner, name} = split(ctx.repository)

    variables = %{
      "owner" => owner,
      "name" => name,
      "states" => @list_states[opts.state]
    }

    # The repository's own list is wider than the request, so it is narrowed here.
    kept = fn raw ->
      raw |> Enum.flat_map(&list_node/1) |> Enum.filter(&unsorted_match?(&1, opts))
    end

    enough? = &(length(kept.(&1)) > opts.limit)
    path = ["repository", "pullRequests"]

    with {:ok, raw, more, page} <-
           list_pages(
             ctx,
             opts,
             @list_repository_query,
             variables,
             path,
             max(opts.limit + 1, 1_000),
             enough?
           ) do
      kept = kept.(raw)
      truncated = length(kept) > opts.limit or more

      {:ok,
       %{items: Enum.take(kept, opts.limit), truncated: truncated, sorted: false, page: page}}
    end
  end

  # Up to `most` nodes of the connection at `path`, a page at a time, until `enough?`
  # holds for what was read; `{:ok, nodes, more?, page}`. GitHub gives up on a query it
  # cannot answer in about ten seconds, which a page of a busy repository's pull
  # requests can take: a page it gave up on is asked for again at half the size,
  # down to `@list_least_page`, and the rest are read at that size.
  defp list_pages(ctx, opts, query, variables, path, most, enough? \\ fn _ -> false end) do
    read = fn first, cursor ->
      with {:ok, data} <-
             graphql(ctx, query, Map.merge(variables, %{"first" => first, "after" => cursor})),
           %{"nodes" => nodes} = connection when is_list(nodes) <- get_in(data, path) do
        {:ok, Enum.reject(nodes, &is_nil/1), next_cursor(connection["pageInfo"])}
      else
        {:error, _} = error -> error
        _ -> decoded(:error)
      end
    end

    page = Map.get(opts, :page) || @list_page
    page = page |> min(@list_page) |> max(@list_least_page)

    with {:ok, nodes, more, page} <- read_pages(read, most, enough?, page, nil, []),
         do: {:ok, nodes, more, if(page < @list_page, do: page)}
  end

  defp read_pages(read, most, enough?, page, cursor, acc) do
    first = min(page, most - length(acc))

    case read.(first, cursor) do
      {:ok, nodes, next} ->
        acc = acc ++ nodes

        if next == nil or nodes == [] or length(acc) >= most or enough?.(acc),
          do: {:ok, acc, next != nil, page},
          else: read_pages(read, most, enough?, page, next, acc)

      {:error, {:failed, detail}} = error ->
        if first > @list_least_page and gave_up?(detail),
          do: read_pages(read, most, enough?, max(div(first, 2), @list_least_page), cursor, acc),
          else: error

      error ->
        error
    end
  end

  @doc """
  Whether `detail` is GitHub giving up on a query that took too long: a gateway's 502,
  503 or 504, an answer cut off ("unexpected end of JSON input"), or GraphQL's own
  timeout. `gh` itself not answering is not among them: a stalled network or prompt
  would stall every smaller page as long.
  """
  def gave_up?(detail) when is_binary(detail),
    do: detail =~ ~r/HTTP 50[234]|unexpected end of JSON|timeout|something went wrong/i

  def gave_up?(_detail), do: false

  # A listed pull request as `list_item/1` reads it. The row needs only GitHub's own
  # summary of its checks, not each of them, which keeps a page cheap to answer.
  defp list_node(node) when is_map(node) do
    rollup = get_in(node, ["commits", "nodes", Access.at(0), "commit", "statusCheckRollup"])

    node
    |> Map.merge(%{
      "reviewRequests" => nodes(node, ["reviewRequests", "nodes"], "requestedReviewer"),
      "latestReviews" => get_in(node, ["latestReviews", "nodes"]),
      "labels" => get_in(node, ["labels", "nodes"]),
      "statusCheckRollup" => nil
    })
    |> list_item()
    |> Enum.map(&Map.put(&1, "checksState", checks_state(rollup && rollup["state"])))
  end

  defp list_node(_node), do: []

  defp checks_state(state) do
    case up(state) do
      "SUCCESS" -> "passing"
      s when s in ~w(FAILURE ERROR) -> "failing"
      s when s in ~w(PENDING EXPECTED) -> "pending"
      _ -> nil
    end
  end

  # The search a sorted read sends. Closed is asked for unmerged, as GitHub counts
  # merged pull requests closed too; GitHub's search takes the reader's text among
  # its qualifiers.
  defp search_terms(ctx, opts) do
    query = String.trim(opts.query || "")

    ["repo:#{ctx.repository}", "is:pr"] ++
      Map.get(@search_states, opts.state, []) ++
      if(opts.involvement == "authored", do: ["author:#{opts.viewer}"], else: []) ++
      if(opts.involvement == "reviewing", do: ["review-requested:#{opts.viewer}"], else: []) ++
      if(query == "", do: [], else: [phrase(query)]) ++
      if(opts.cursor, do: ["updated:<=#{opts.cursor.boundary}"], else: []) ++
      qualifiers(opts.filters, opts.viewer) ++ ["sort:updated-desc"]
  end

  # The reader's words as one quoted phrase, so `is:merged` typed into the box stays text.
  defp phrase(query) do
    escaped = query |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")
    "\"" <> escaped <> "\""
  end

  # A label or login holds no double quote, so one is dropped rather than escaped.
  defp qualifier(value), do: "\"" <> (value |> String.replace("\"", "") |> String.trim()) <> "\""

  @review_qualifiers %{
    "approved" => "approved",
    "changes-requested" => "changes_requested",
    "review-required" => "required",
    "none" => "none"
  }

  defp qualifiers(nil, _viewer), do: []

  defp qualifiers(filters, viewer) do
    for(
      group <- filters["labels"] || [],
      group != [],
      do: "label:" <> Enum.map_join(group, ",", &qualifier/1)
    ) ++
      for(label <- filters["excludedLabels"] || [], do: "-label:" <> qualifier(label)) ++
      if(filters["author"],
        do: ["author:" <> qualifier(author_filter(filters["author"], viewer))],
        else: []
      ) ++
      if(filters["draft"], do: ["draft:#{filters["draft"] == "only"}"], else: []) ++
      if(filters["review"], do: ["review:#{@review_qualifiers[filters["review"]]}"], else: []) ++
      if(filters["checks"],
        do: ["status:#{if filters["checks"] == "passing", do: "success", else: "failure"}"],
        else: []
      )
  end

  @doc "`author:me` names whoever is signed in, as `resolvePullRequestAuthorFilter` does."
  def author_filter(author, viewer) do
    author = String.trim(author)
    if Regex.match?(~r/^@?me$/i, author) and viewer not in [nil, ""], do: viewer, else: author
  end

  defp unsorted_match?(item, opts) do
    viewer = String.downcase(opts.viewer)

    involved? =
      case opts.involvement do
        "authored" ->
          login(item["author"]) == viewer

        "reviewing" ->
          item["hasTeamReviewRequest"] or
            Enum.any?(item["reviewRequestLogins"], &(String.downcase(&1) == viewer))

        _ ->
          true
      end

    (opts.state == "all" or item["state"] == opts.state) and involved? and
      row_match?(item, opts.filters, opts.viewer, true)
  end

  @doc """
  Whether a row satisfies the filters a row can be judged by. `checks` is judged only
  on the fallback read (`checks?`), since search already narrowed the rest.
  """
  def row_match?(_item, nil, _viewer, _checks?), do: true

  def row_match?(item, filters, viewer, checks?) do
    labels = MapSet.new(item["labels"], &String.downcase(&1["name"]))
    holds? = &MapSet.member?(labels, String.downcase(String.trim(&1)))

    (filters["draft"] == nil or item["isDraft"] == (filters["draft"] == "only")) and
      (filters["review"] == nil or
         if(filters["review"] == "none",
           do: item["reviewDecision"] == nil,
           else: item["reviewDecision"] == filters["review"]
         )) and
      (not checks? or filters["checks"] == nil or item["checksState"] == filters["checks"]) and
      Enum.all?(filters["labels"] || [], &Enum.any?(&1, holds?)) and
      not Enum.any?(filters["excludedLabels"] || [], holds?) and
      (filters["author"] == nil or
         login(item["author"]) == String.downcase(author_filter(filters["author"], viewer)))
  end

  defp login(nil), do: nil
  defp login(actor), do: String.downcase(actor["login"])

  # A malformed row is skipped rather than failing the listing.
  defp list_item(
         %{
           "number" => number,
           "title" => title,
           "url" => url,
           "headRefName" => head,
           "baseRefName" => base,
           "createdAt" => created,
           "updatedAt" => updated
         } = raw
       )
       when is_integer(number) and is_binary(title) and is_binary(url) and is_binary(head) and
              is_binary(base) and is_binary(created) and is_binary(updated) do
    requests = raw["reviewRequests"] || []

    [
      %{
        "number" => number,
        "title" => title,
        "url" => url,
        "author" => actor(raw["author"]),
        "headBranch" => head,
        "headSha" => trimmed(raw["headRefOid"]),
        "baseBranch" => base,
        "state" => state(raw),
        "isDraft" => raw["isDraft"] == true,
        "mergeability" => mergeability(raw["mergeable"]),
        "reviewDecision" => review_decision(raw["reviewDecision"], raw["latestReviews"]),
        "additions" => raw["additions"] || 0,
        "deletions" => raw["deletions"] || 0,
        "createdAt" => created,
        "updatedAt" => updated,
        "reviewRequestLogins" => for(r <- requests, login = trimmed(r["login"]), do: login),
        "hasTeamReviewRequest" =>
          Enum.any?(
            requests,
            &(trimmed(&1["login"]) == nil and (trimmed(&1["slug"]) || trimmed(&1["name"])) != nil)
          ),
        "labels" => labels(raw["labels"]),
        "checksState" => rollup(raw["statusCheckRollup"])
      }
      |> put_present("autoMergeEnabled", if(raw["autoMergeRequest"] != nil, do: true))
    ]
  end

  defp list_item(_raw), do: []

  @doc "Line counts for pull requests on one host, as `[{repository, number, additions, deletions}]`."
  def stats(ctx, refs) do
    refs
    |> Enum.chunk_every(25)
    |> Task.async_stream(&stats_chunk(ctx, &1), max_concurrency: 4, timeout: :infinity)
    |> Enum.flat_map(fn
      {:ok, {:ok, stats}} -> stats
      _ -> []
    end)
  end

  # Aliased lookups, one per row; owner, name and number are checked before they are
  # written into the document.
  defp stats_chunk(ctx, chunk) do
    selections =
      for {{repository, number}, index} <- Enum.with_index(chunk),
          {owner, name} = split(repository),
          Regex.match?(~r/^[A-Za-z0-9._-]+$/, owner) and Regex.match?(~r/^[A-Za-z0-9._-]+$/, name),
          is_integer(number) and number > 0 do
        ~s[s#{index}: repository(owner: "#{owner}", name: "#{name}") { pullRequest(number: #{number}) { additions deletions } }]
      end

    with true <- selections != [],
         {:ok, data} <- graphql(ctx, "query {\n#{Enum.join(selections, "\n")}\n}") do
      {:ok,
       for {{repository, number}, index} <- Enum.with_index(chunk),
           pr = get_in(data, ["s#{index}", "pullRequest"]) do
         {repository, number, pr["additions"] || 0, pr["deletions"] || 0}
       end}
    else
      false -> {:ok, []}
      error -> error
    end
  end

  @doc """
  Summaries for pull requests anywhere on one host, as `%{{repository, number} =>
  summary}` with the repository lowercased: 25 aliased lookups to a read, so a sweep
  costs one `gh` call rather than one apiece. One GitHub answered nothing for is absent;
  one whose read failed is `{:error, reason}`, `{:error, {:forbidden, message}}` when
  GitHub refused this account that pull request and answered the rest.

  The activities of a pull request in `known` (`%{{repository, number} => activities}`,
  those its stored snapshot already has) carry the `"excerpt"` a wake quotes
  (`with_excerpts/3`); those of one not in it carry none.
  """
  def summaries(ctx, refs, known \\ %{}) do
    known =
      Map.new(known, fn {{repository, number}, seen} ->
        {{String.downcase(repository), number}, seen}
      end)

    refs
    |> Enum.uniq_by(fn {repository, number} -> {String.downcase(repository), number} end)
    |> Enum.chunk_every(25)
    |> Task.async_stream(&{&1, ctx |> summaries_chunk(&1) |> with_excerpts(ctx, known)},
      max_concurrency: 4,
      timeout: :infinity
    )
    |> Enum.reduce(%{}, fn
      {:ok, {_chunk, {:ok, found}}}, acc ->
        Map.merge(acc, found)

      {:ok, {chunk, {:error, _} = error}}, acc ->
        Enum.reduce(chunk, acc, fn {repository, number}, acc ->
          Map.put(acc, {String.downcase(repository), number}, error)
        end)

      _, acc ->
        acc
    end)
  end

  # `comments` and `reviews` are the marker `HalC2.PullRequests.Wakes` reads news from:
  # the last few of each, enough to find the newest from a trusted author (`activity/2`).
  # The rollup's contexts ride the same read so a wake can name the checks
  # that failed (`failed_checks/1`); no extra host call is made for them. So do the check
  # suites, for the workflow runs the rollup leaves out (`unlisted_runs/1`).
  @summary_selection "number title url state isDraft mergeable reviewDecision additions deletions changedFiles updatedAt mergedAt closedAt autoMergeRequest { mergeMethod } headRefName headRefOid baseRefName author { __typename login avatarUrl ... on User { name } } latestReviews(first: 20) { nodes { isMinimized state author { login } } } commits(last: 1) { nodes { commit { statusCheckRollup { state contexts(first: 100) { nodes { __typename ... on StatusContext { context state targetUrl createdAt description } ... on CheckRun { name status conclusion startedAt completedAt detailsUrl checkSuite { workflowRun { workflow { name } } } } } } } checkSuites(first: 100) { nodes { status conclusion app { slug } } } } } } comments(last: 10, orderBy: { field: UPDATED_AT, direction: ASC }) { nodes { id isMinimized createdAt lastEditedAt authorAssociation author { __typename login } } } reviews(last: 10, states: [APPROVED, CHANGES_REQUESTED, COMMENTED]) { nodes { id isMinimized state submittedAt authorAssociation author { __typename login } } }"
  # Kept apart: an Enterprise host whose schema has no merge queue rejects the whole
  # document over these, so a chunk that fails for them is read again without them
  # (`summaries_chunk/2`).
  @summary_queue_selection " mergeQueueEntry { state position } mergeQueueRemoval: timelineItems(last: 1, itemTypes: [REMOVED_FROM_MERGE_QUEUE_EVENT]) { nodes { ... on RemovedFromMergeQueueEvent { createdAt reason } } }"

  # Review bots whose reviews and comments count as a member's (logins without `[bot]`).
  @trusted_bots ~w(copilot-pull-request-reviewer copilot chatgpt-codex-connector coderabbitai)
  @trusted_associations ~w(OWNER MEMBER COLLABORATOR)

  defp summaries_chunk(ctx, chunk), do: with_queue(ctx, &summaries_chunk(ctx, chunk, &1))

  # `read.(queue?)`, a query that has merge-queue fields when `queue?`. A host that proved
  # to have no merge queue in its schema is asked without them from then on, so its
  # summaries (and every wake that rides on them) keep flowing.
  defp with_queue(ctx, read) do
    queue? = :persistent_term.get({__MODULE__, :merge_queue, ctx.host}, true)

    case read.(queue?) do
      {:error, reason} = error when queue? ->
        if merge_queue_unknown?(reason) do
          Logger.warning(
            "pull requests on #{ctx.host}: its schema has no merge queue; " <>
              "reading without the merge-queue fields from now on"
          )

          HalC2.PersistentTerm.put({__MODULE__, :merge_queue, ctx.host}, false)
          read.(false)
        else
          error
        end

      other ->
        other
    end
  end

  defp merge_queue_unknown?(reason),
    do:
      String.contains?(
        inspect(reason),
        ~w(mergeQueueEntry isMergeQueueEnabled RemovedFromMergeQueueEvent REMOVED_FROM_MERGE_QUEUE_EVENT)
      )

  defp summaries_chunk(ctx, chunk, queue?) do
    selection =
      if queue?, do: @summary_selection <> @summary_queue_selection, else: @summary_selection

    selections =
      for {{repository, number}, index} <- Enum.with_index(chunk),
          [owner, name] <- [String.split(repository, "/")],
          Regex.match?(~r/^[A-Za-z0-9._-]+$/, owner) and Regex.match?(~r/^[A-Za-z0-9._-]+$/, name),
          is_integer(number) and number > 0 do
        ~s[s#{index}: repository(owner: "#{owner}", name: "#{name}") { pullRequest(number: #{number}) { #{selection} } }]
      end

    with true <- selections != [],
         {:ok, data, errors} <-
           graphql_partial(
             ctx,
             "query PullRequestSummaries {\nviewer { login }\n#{Enum.join(selections, "\n")}\n}"
           ),
         nil <- other_errors(errors) do
      viewer = get_in(data, ["viewer", "login"])
      unread = activity_unread(errors)
      refused = refused(errors)

      denied =
        for {{repository, number}, index} <- Enum.with_index(chunk),
            message = refused["s#{index}"],
            into: %{},
            do: {{String.downcase(repository), number}, {:error, {:forbidden, message}}}

      {:ok,
       for {{repository, number}, index} <- Enum.with_index(chunk),
           not Map.has_key?(refused, "s#{index}"),
           %{"title" => title, "url" => url, "updatedAt" => updated} = pr <-
             [get_in(data, ["s#{index}", "pullRequest"])],
           is_binary(title) and is_binary(url) and is_binary(updated) and
             is_binary(pr["headRefName"]) and is_binary(pr["baseRefName"]),
           into: %{} do
         head_rollup =
           for node <- get_in(pr, ["commits", "nodes"]) || [],
               state = trimmed(get_in(node || %{}, ["commit", "statusCheckRollup", "state"])),
               do: %{"state" => state}

         head_checks = head_checks(pr)
         runs = unlisted_runs(pr)
         head = trimmed(pr["headRefOid"])

         {{String.downcase(repository), number},
          %{
            "number" => number,
            "title" => title,
            "url" => url,
            "headBranch" => pr["headRefName"],
            "headSha" => head,
            "baseBranch" => pr["baseRefName"],
            "state" => state(pr),
            "isDraft" => pr["isDraft"] == true,
            "closedAt" => trimmed(pr["closedAt"]),
            "mergedAt" => trimmed(pr["mergedAt"]),
            "updatedAt" => updated,
            "author" => with_avatar(actor(pr["author"]), ctx.host),
            "additions" => pr["additions"] || 0,
            "deletions" => pr["deletions"] || 0,
            "changedFiles" => pr["changedFiles"] || 0,
            "reviewDecision" => review_decision(pr["reviewDecision"], pr["latestReviews"]),
            "checksState" => checks_state(rollup(head_rollup), runs),
            "mergeability" => mergeability(pr["mergeable"]),
            "mergeQueue" => merge_queue(pr["mergeQueueEntry"]),
            "mergeQueueRemoval" => merge_queue_removal(pr["mergeQueueRemoval"])
          }
          |> put_present("autoMergeEnabled", if(pr["autoMergeRequest"] != nil, do: true))
          |> then(fn summary ->
            case failed_checks(head_checks) do
              [] -> summary
              failed -> Map.put(summary, "failedChecks", failed)
            end
          end)
          |> HalC2.Projection.PullRequests.with_running(
            Enum.map(head_checks, & &1["status"]) ++ if(is_list(runs), do: runs, else: [])
          )
          |> then(fn summary ->
            cond do
              runs == :unread and head_checks != [] ->
                Map.put(summary, "checksSeenHead", head)

              head != nil and is_list(runs) and "action-required" in runs ->
                Map.put(summary, "checksAwaitingApproval", head)

              true ->
                summary
            end
          end)
          |> then(fn summary ->
            kind = Map.get(unread, "s#{index}")
            note_unread(ctx, repository, number, kind)
            if kind, do: summary, else: Map.merge(summary, activity(pr, viewer))
          end)}
       end
       |> Map.merge(denied)}
    else
      false -> {:ok, %{}}
      {:failed, _} = reason -> {:error, reason}
      error -> error
    end
  end

  # The checks that failed on the head, named with their links, from this same
  # read's rollup contexts (`checks/1`, as the detail reads them): what a wake
  # names so the agent need not ask the host which broke. Only the first
  # hundred contexts are read, and at most ten failures are named.
  defp failed_checks(checks) do
    checks
    |> Enum.filter(&(&1["status"] in ~w(failure cancelled)))
    |> Enum.take(10)
    |> Enum.map(&Map.take(&1, ~w(name url)))
  end

  # The checks this read's rollup lists on the head. A job held for a deployment's
  # approval (`WAITING`) waits on a person, as one that asks for action does.
  defp head_checks(pr) do
    contexts =
      for node <- get_in(pr, ["commits", "nodes"]) || [],
          context <-
            get_in(node || %{}, ["commit", "statusCheckRollup", "contexts", "nodes"]) || [],
          is_map(context),
          do:
            Map.put(
              context,
              "workflowName",
              get_in(context, ["checkSuite", "workflowRun", "workflow", "name"])
            )

    contexts
    |> Enum.map(fn context ->
      if up(context["status"]) == "WAITING",
        do: Map.merge(context, %{"status" => "COMPLETED", "conclusion" => "ACTION_REQUIRED"}),
        else: context
    end)
    |> checks()
  end

  # The head's GitHub Actions runs that have no result yet, as check statuses, by their
  # check suites: the rollup lists a run's jobs, so it says nothing of one still queued
  # with none (upstream #34624) or held until a maintainer approves it (upstream #24599).
  # Other apps are left out: GitHub makes each a suite that stays queued when the app has
  # nothing to say. `:unread` when GitHub did not answer the suites, or left some out and
  # showed none unfinished; `[]` when they were not asked for.
  defp unlisted_runs(pr) do
    commits =
      for %{"commit" => %{"checkSuites" => s}} <- get_in(pr, ["commits", "nodes"]) || [], do: s

    # A suite GitHub refuses this account is null among the others.
    suites = Enum.flat_map(commits, &((&1 || %{})["nodes"] || [nil]))

    runs =
      for %{"app" => %{"slug" => "github-actions"}} = suite <- suites,
          status = unfinished(up(suite["status"]), up(suite["conclusion"])),
          do: status

    if runs == [] and nil in suites, do: :unread, else: runs
  end

  defp unfinished("COMPLETED", "ACTION_REQUIRED"), do: "action-required"
  defp unfinished("COMPLETED", _conclusion), do: nil
  defp unfinished(_status, _conclusion), do: "pending"

  # A rollup that passes while a run is still to come is pending, and one whose runs could
  # not be read is not known to pass.
  defp checks_state("passing", :unread), do: nil
  defp checks_state(state, runs) when runs in [[], :unread] or state == "failing", do: state
  defp checks_state(_state, _runs), do: "pending"

  # The newest published review or comment by the repository's owner, a member or a
  # collaborator, or a trusted review bot (`activity`), and the newest by the signed-in
  # account (`ownActivity`), which may be the agent's own, each as
  # `%{"at", "author", "kind", "state"}` (and `"bodyId"`, which `with_excerpts/3` turns
  # into its `"excerpt"`) or nil; and the newest review and the newest
  # comment of each (`activities`, `ownActivities`), so a subscriber to one kind still
  # hears it when the other lands after. One without an author is skipped.
  defp activity(pr, viewer) do
    viewer = String.downcase(viewer || "")

    # A comment's news is when it was last edited: an edit is news once, as a
    # new comment is (upstream #18120). `lastEditedAt`, not `updatedAt`,
    # which other changes (a minimize) also bump.
    comments =
      for node <- shown(get_in(pr, ["comments", "nodes"])),
          is_map(node),
          do: {node, latest(node["createdAt"], node["lastEditedAt"]), "comment", nil}

    reviews =
      for node <- shown(get_in(pr, ["reviews", "nodes"])),
          is_map(node) and up(node["state"]) not in [nil, "PENDING"],
          do: {node, node["submittedAt"], "review", String.downcase(up(node["state"]))}

    {own, others} =
      (comments ++ reviews)
      |> Enum.filter(fn {node, at, _, _} -> is_binary(at) and author_login(node) != nil end)
      |> Enum.split_with(fn {node, _, _, _} -> String.downcase(author_login(node)) == viewer end)

    trusted = Enum.filter(others, fn {node, _, _, _} -> trusted?(node) end)

    %{
      "activity" => newest(trusted),
      "ownActivity" => newest(own),
      "activities" => newest_of_each_kind(trusted),
      "ownActivities" => newest_of_each_kind(own),
      # Comment times here are edit times; a snapshot without this was synced
      # under the creation-time stamp (`Wakes.advance_activity/3`).
      "commentStamp" => "edited"
    }
  end

  defp latest(a, b) do
    Enum.max_by([a, b] |> Enum.reject(&is_nil/1), &(HalC2.Projection.JS.epoch_ms(&1) || 0), fn ->
      nil
    end)
  end

  defp newest_of_each_kind(activities) do
    activities
    |> Enum.group_by(fn {_, _, kind, _} -> kind end)
    |> Enum.map(fn {_, of_kind} -> newest(of_kind) end)
    |> Enum.sort_by(&(HalC2.Projection.JS.epoch_ms(&1["at"]) || 0))
  end

  defp newest(activities) do
    activities
    |> Enum.max_by(fn {_, at, _, _} -> HalC2.Projection.JS.epoch_ms(at) || 0 end, fn -> nil end)
    |> case do
      nil ->
        nil

      {node, at, kind, state} ->
        %{
          "at" => at,
          "author" => author_login(node),
          "kind" => kind,
          "state" => state,
          "bodyId" => node["id"]
        }
    end
  end

  @activity_fields ~w(activity ownActivity activities ownActivities)
  @known_by ~w(at author kind)
  @bodies_query "query PullRequestBodies($ids: [ID!]!) { nodes(ids: $ids) { ... on IssueComment { id body } ... on PullRequestReview { id body } } }"

  # Each picked activity's `"excerpt"` (`HalC2.PullRequests.Wakes.excerpt/1`): the one
  # the stored snapshot has for it (same time, author and kind, in `known`), else its
  # text read in one `nodes` call for the whole chunk. Review bots write many KB, so
  # the sweep reads no bodies: only news is read, and none on a sweep without any. An
  # activity the snapshot has without a quote (an empty body, a failed read) is not
  # read again; its wake has gone out. A failed read leaves the news unquoted.
  defp with_excerpts({:ok, found}, ctx, known) do
    ids =
      for {key, %{} = summary} <- found,
          seen = known[key],
          activity <- picked(summary),
          is_binary(activity["bodyId"]) and seen_as(seen, activity) == nil,
          uniq: true,
          do: activity["bodyId"]

    bodies = if ids == [], do: %{}, else: bodies(ctx, ids)

    {:ok,
     Map.new(found, fn
       # A pull request GitHub refused (`refused/1`).
       {key, {:error, _} = error} ->
         {key, error}

       {key, summary} ->
         {
           key,
           # A summary whose comments were not read has no activity fields, and gets none.
           Enum.reduce(@activity_fields, summary, fn field, summary ->
             case summary do
               %{^field => list} when is_list(list) ->
                 %{summary | field => Enum.map(list, &excerpt(&1, known[key], bodies))}

               %{^field => %{} = activity} ->
                 %{summary | field => excerpt(activity, known[key], bodies)}

               _ ->
                 summary
             end
           end)
         }
     end)}
  end

  defp with_excerpts(error, _ctx, _known), do: error

  defp picked(summary),
    do: for(field <- @activity_fields, activity <- List.wrap(summary[field]), do: activity)

  defp seen_as(nil, _activity), do: nil

  defp seen_as(seen, activity) do
    same =
      Enum.filter(
        seen,
        &(is_map(&1) and Map.take(&1, @known_by) == Map.take(activity, @known_by))
      )

    Enum.find(same, & &1["excerpt"]) || List.first(same)
  end

  defp excerpt(activity, seen, bodies) do
    {id, activity} = Map.pop(activity, "bodyId")

    excerpt =
      case seen_as(seen, activity) do
        %{} = known -> known["excerpt"]
        nil -> HalC2.PullRequests.Wakes.excerpt(bodies[id])
      end

    if excerpt, do: Map.put(activity, "excerpt", excerpt), else: activity
  end

  # The markdown as written: GitHub's `bodyText` renders it, losing `Promise<void>`
  # and the like; `HalC2.PullRequests.Wakes.excerpt/1` drops the HTML itself.
  defp bodies(ctx, ids) do
    case graphql_partial(ctx, @bodies_query, %{"ids" => ids}) do
      {:ok, %{"nodes" => nodes}, _errors} when is_list(nodes) ->
        for %{"id" => id, "body" => body} <- nodes, into: %{}, do: {id, body}

      other ->
        Logger.warning("pull request bodies on #{ctx.host} were not read: #{inspect(other)}")
        %{}
    end
  end

  defp trusted?(node) do
    up(node["authorAssociation"]) in @trusted_associations or
      String.downcase(author_login(node)) in @trusted_bots
  end

  defp author_login(node) do
    case get_in(node, ["author", "login"]) do
      login when is_binary(login) -> String.replace_suffix(login, "[bot]", "")
      _ -> nil
    end
  end

  @doc """
  The newest pull request whose head is `branch` (`HalC2.PullRequests.Head`), in
  whichever repository `gh` reads the checkout at `cwd` against: `%{"number", "url",
  "state", "title", "baseRef", "headRef", "headSha", "isDraft", "updatedAt",
  "mergedAt", "closedAt", "crossRepository"}`, or nil. `--head` matches a fork's branch
  of the same name too, so only one from the branch's own repository is taken, and an
  open one before the rest. Every reader of this answer asks it through
  `HalC2.PullRequests.Branches`.

  A branch no remote holds (`:unpublished`, `:cut_from_base`) is still asked by its
  own name: a merged pull request's branch the host deleted is one, and discovery and
  merged-worktree cleanup need its answer. Branch status skips them (`HalC2.Vcs`).
  """
  def branch_pull_request(cwd, branch) do
    case HalC2.PullRequests.Head.context(cwd, branch) do
      %{} = context ->
        head_pull_request(cwd, context)

      _unpublished ->
        head_pull_request(cwd, %{head: branch, cross?: false, repository: nil, identity: nil})
    end
  end

  defp head_pull_request(cwd, context) do
    args =
      ~w(pr list --state all --limit #{@head_most} --json number,title,url,baseRefName,headRefName,headRefOid,state,isDraft,updatedAt,mergedAt,closedAt,isCrossRepository,headRepositoryOwner,headRepository --head) ++
        [context.head]

    # A status read waits on it, so a hung `gh` gives up sooner than the 30 s default.
    with {:ok, prs} when is_list(prs) <- gh_json(cwd, args, timeout: 10_000) do
      found =
        for %{"number" => number, "url" => url} = pr <- prs,
            is_integer(number) and is_binary(url),
            pr = head_pull(pr),
            HalC2.PullRequests.Head.matches?(pr, context),
            do: pr

      pr = Enum.find(found, &(&1["state"] == "open")) || List.first(found)

      {:ok,
       pr &&
         pr |> Map.drop(~w(headOwner headRepository)) |> Map.put("headIdentity", context.identity)}
    else
      {:ok, _} -> {:ok, nil}
      error -> error
    end
  end

  defp head_pull(pr) do
    %{
      "number" => pr["number"],
      "url" => pr["url"],
      "state" => state(pr),
      "title" => pr["title"],
      "baseRef" => pr["baseRefName"],
      "headRef" => pr["headRefName"],
      "headSha" => trimmed(pr["headRefOid"]),
      "isDraft" => pr["isDraft"] == true,
      "updatedAt" => pr["updatedAt"],
      "mergedAt" => trimmed(pr["mergedAt"]),
      "closedAt" => trimmed(pr["closedAt"]),
      "crossRepository" => pr["isCrossRepository"] == true,
      "headOwner" => field(pr["headRepositoryOwner"], "login"),
      "headRepository" => field(pr["headRepository"], "name")
    }
  end

  defp field(%{} = map, key), do: trimmed(map[key])
  defp field(_, _), do: nil

  @doc """
  The open pull requests of `repository` on `host`, read from checkout `cwd` a page at
  a time, each as `branch_pull_request/2` gives one: `{:ok, %{pulls: [pull request],
  complete: boolean}}`, where `complete` is false when there were more than were read.
  One read answers every branch and commit of the repository; every reader asks it
  through `HalC2.PullRequests.Branches`.
  """
  def open_pull_requests(cwd, host, repository) do
    {owner, name} = split(repository)
    ctx = %{cwd: cwd, host: host, repository: repository}
    variables = %{"owner" => owner, "name" => name}
    path = ["repository", "pullRequests"]

    with {:ok, nodes, more, _page} <-
           list_pages(ctx, %{}, @list_open_query, variables, path, @open_most) do
      pulls =
        for %{"number" => number, "url" => url} = pr <- nodes,
            is_integer(number) and is_binary(url) and state(pr) == "open",
            do: %{
              "number" => number,
              "url" => url,
              "state" => state(pr),
              "title" => pr["title"],
              "baseRef" => pr["baseRefName"],
              "headRef" => pr["headRefName"],
              "headSha" => trimmed(pr["headRefOid"]),
              "isDraft" => pr["isDraft"] == true,
              "updatedAt" => pr["updatedAt"],
              "mergedAt" => nil,
              "closedAt" => nil,
              "crossRepository" => pr["isCrossRepository"] == true
            }

      {:ok, %{pulls: pulls, complete: not more}}
    end
  end

  # --- one pull request ----------------------------------------------------------------

  @doc "`PullRequestSummary`'s host fields: `summary/1`'s, which `summaries/3` has too."
  def summary_fields,
    do:
      ~w(number title url state isDraft headBranch baseBranch updatedAt additions deletions reviewDecision checksState mergeability closedAt mergedAt author changedFiles autoMergeEnabled)

  @doc "`PullRequestSummary`'s host fields, from `gh pr view`."
  def summary(ctx) do
    with {:ok, %{} = raw} <- view(ctx, @detail_fields),
         [item] <- list_item(visible_reviews(ctx, raw)) do
      {:ok,
       item
       |> Map.take(summary_fields())
       |> Map.merge(%{
         "closedAt" => trimmed(raw["closedAt"]),
         "mergedAt" => trimmed(raw["mergedAt"]),
         "author" => with_avatar(item["author"], ctx.host),
         "changedFiles" => raw["changedFiles"] || 0
       })}
    else
      {:error, _} = error -> error
      _ -> decoded(:error)
    end
  end

  # `gh pr view` does not say which reviews were hidden, so a request for changes that
  # would decide the verdict by itself is read again with that.
  defp visible_reviews(ctx, raw) do
    with true <- trimmed(raw["reviewDecision"]) == nil,
         "changes-requested" <- review_decision(nil, raw["latestReviews"]),
         {:ok, data} <- graphql(ctx, @latest_reviews_query, vars(ctx)),
         %{} = latest <- get_in(data, ["repository", "pullRequest", "latestReviews"]) do
      Map.put(raw, "latestReviews", latest)
    else
      _ -> raw
    end
  end

  defp view(ctx, fields),
    do: gh_json(ctx.cwd, ["pr", "view", "#{ctx.number}"] ++ repo_args(ctx) ++ ["--json", fields])

  @doc "`PullRequestPreview`'s host fields."
  def preview(ctx) do
    with {:ok, data} <- graphql(ctx, @preview_query, vars(ctx)),
         %{"number" => _} = pr <- get_in(data, ["repository", "pullRequest"]) do
      {:ok,
       pr
       |> Map.take(~w(number title url isDraft createdAt))
       |> Map.merge(%{"author" => actor(pr["author"]), "state" => state(pr)})}
    else
      {:error, _} = error -> error
      _ -> not_found(ctx)
    end
  end

  @doc """
  The detail read: `PullRequestDetail`'s host fields, with fork workflows waiting on
  approval added to the checks. `{:ok, detail, head}`, where `head` is what an
  approval is checked against, with the `"summary"` fields the detail does not have.
  """
  def detail(ctx) do
    variables = Map.put(vars(ctx), "headRef", "refs/pull/#{ctx.number}/head")

    with {:ok, data} <- graphql(ctx, @core_query, variables),
         %{"pullRequest" => %{"number" => _} = pr} = repo <- data["repository"],
         {:ok, raw_checks} <- core_checks(ctx, pr),
         [item] <-
           list_item(
             Map.merge(pr, %{
               "reviewRequests" => nodes(pr, ["reviewRequests", "nodes"], "requestedReviewer"),
               "labels" => get_in(pr, ["labels", "nodes"])
             })
           ) do
      comparison =
        if pr["state"] == "OPEN" and is_map(get_in(pr, ["baseRef", "compare"])),
          do: pr["baseRef"]["compare"]["behindBy"]

      access =
        ctx
        |> access(repo, pr["viewerCanUpdate"], pr["viewerDidAuthor"])
        |> Map.put(
          :can_update_branch,
          # A base GitHub could not compare (`missing_head_ref?/1`) may still be updated from.
          pr["state"] == "OPEN" and is_map(pr["baseRef"]) and pr["viewerCanUpdateBranch"] == true
        )
        |> Map.put(:auto_merge_waits, auto_merge_waits?(repo, pr))
        |> Map.put(:maintainer_edits, maintainer_edits(pr))
        |> then(&Map.put(&1, :delete_branch, delete_branch?(&1, pr)))

      method = merge_method(get_in(pr, ["autoMergeRequest", "mergeMethod"]))
      {checks, approvals} = with_approvals(ctx, pr, checks(raw_checks))

      detail =
        item
        |> Map.take(
          ~w(number title url state isDraft mergeability additions deletions headBranch baseBranch createdAt updatedAt labels)
        )
        |> Map.merge(%{
          "body" => pr["body"] || "",
          "author" => with_avatar(item["author"], ctx.host),
          "changedFiles" => pr["changedFiles"] || 0,
          "mergedAt" => trimmed(pr["mergedAt"]),
          "closedAt" => trimmed(pr["closedAt"]),
          "reviewers" =>
            Enum.flat_map(
              nodes(pr, ["reviewRequests", "nodes"], "requestedReviewer"),
              &reviewer_actor/1
            ),
          "checks" => checks,
          "mergeCapabilities" => merge_capabilities(repo),
          "viewerPermissions" => permissions(access),
          "baseComparison" =>
            cond do
              comparison == nil -> "unknown"
              comparison > 0 -> "behind"
              true -> "up-to-date"
            end,
          "autoMergeEnabled" => pr["autoMergeRequest"] != nil
        })
        |> put_present("headSha", item["headSha"])
        |> put_present("headRepositoryNameWithOwner", pr["headRepository"]["nameWithOwner"])
        |> put_present("behindBy", comparison)
        |> put_present("autoMergeMethod", method)
        |> put_present("workflowApprovalsRequired", approvals)
        |> put_present(
          "maintainerEdits",
          if(access.maintainer_edits != nil,
            do: %{"allowed" => access.maintainer_edits, "notice" => @maintainer_notice}
          )
        )

      summary = %{
        "reviewDecision" => item["reviewDecision"],
        "checksState" => rollup(raw_checks)
      }

      {:ok, detail, Map.put(pr, "summary", summary)}
    else
      {:error, _} = error -> error
      _ -> not_found(ctx)
    end
  end

  # `gh` pages check contexts itself, so a suite past the first hundred is read through it.
  defp core_checks(ctx, pr) do
    first = List.first(get_in(pr, ["commits", "nodes"]) || []) || %{}
    contexts = get_in(first, ["commit", "statusCheckRollup", "contexts"]) || %{}

    nodes =
      for n <- contexts["nodes"] || [],
          do:
            Map.put(
              n,
              "workflowName",
              get_in(n, ["checkSuite", "workflowRun", "workflow", "name"])
            )

    head = pr["headRefOid"]

    if get_in(contexts, ["pageInfo", "hasNextPage"]) == true do
      case view(ctx, "statusCheckRollup,headRefOid") do
        {:ok, %{"headRefOid" => ^head} = raw} ->
          {:ok, raw["statusCheckRollup"] || []}

        {:ok, _} ->
          {:error, {:failed, "Pull request head changed while reading checks."}}

        error ->
          error
      end
    else
      {:ok, nodes}
    end
  end

  # An open pull request from a fork may have workflow runs waiting on a maintainer;
  # they are listed as checks, with a warning check when they could not be read.
  defp with_approvals(ctx, pr, checks) do
    if pr["state"] != "OPEN" or pr["isCrossRepository"] != true do
      {checks, 0}
    else
      case approval_runs(ctx, pr) do
        {:ok, runs} ->
          shown =
            for c <- checks,
                c["status"] == "action-required",
                [_, id] <- [Regex.run(~r{/actions/runs/(\d+)(?:/|$)}, c["url"] || "")],
                into: MapSet.new(),
                do: String.to_integer(id)

          added =
            for run <- runs,
                not MapSet.member?(shown, run.id),
                do: %{
                  "name" => run.name,
                  "status" => "action-required",
                  "description" => "A maintainer must approve this workflow before it can run.",
                  "url" => run.url
                }

          {checks ++ added, length(runs)}

        {:error, _} ->
          unavailable = %{
            "name" => "Workflow approval status",
            "status" => "action-required",
            "description" =>
              "GitHub could not determine whether workflows are awaiting approval.",
            "url" => nil
          }

          {checks ++ [unavailable], nil}
      end
    end
  end

  # Runs of the head commit waiting on approval, `pr` naming the head as GitHub does
  # (`headRefOid`, `headRefName`, `headRepositoryOwner`). Refused unless the head names
  # this pull request alone, so a run belonging to another one is never approved.
  defp approval_runs(ctx, pr) do
    sha = trimmed(pr["headRefOid"])
    owner = String.downcase(get_in(pr, ["headRepositoryOwner", "login"]) || "")
    branch = pr["headRefName"]
    limit = "#{@approval_limit + 1}"

    heads =
      ["pr", "list"] ++
        repo_args(ctx) ++
        ~w(--state open --head) ++
        [
          branch,
          "--limit",
          limit,
          "--json",
          "number,headRefOid,isCrossRepository,headRepositoryOwner"
        ]

    runs =
      ["run", "list"] ++
        repo_args(ctx) ++
        ["--commit", sha || "", "--branch", branch] ++
        ~w(--event pull_request --status action_required --limit) ++
        [limit, "--json", "databaseId,workflowName,url"]

    with :ok <- complete_head(ctx, sha, owner, branch),
         {:ok, heads} <- gh_json(ctx.cwd, heads),
         :ok <- within_limit(heads, "pull requests for this head branch"),
         :ok <- only_head(ctx, heads, sha, owner),
         {:ok, runs} <- gh_json(ctx.cwd, runs),
         :ok <- within_limit(runs, "workflow runs awaiting approval") do
      {:ok,
       for %{"databaseId" => id} = run <- runs, is_integer(id) do
         %{
           id: id,
           name: trimmed(run["workflowName"]) || "Workflow run #{id}",
           url: trimmed(run["url"])
         }
       end}
    end
  end

  # A deleted fork leaves the head without an owner.
  defp complete_head(ctx, sha, owner, branch) do
    if sha == nil or owner == "" or trimmed(branch) == nil,
      do:
        {:error, {:failed, "GitHub did not report a complete head revision for ##{ctx.number}."}},
      else: :ok
  end

  defp within_limit(found, what) do
    if length(found) > @approval_limit,
      do: {:error, {:failed, "GitHub returned more than #{@approval_limit} #{what}."}},
      else: :ok
  end

  defp only_head(ctx, heads, sha, owner) do
    same =
      for head <- heads,
          head["headRefOid"] == sha and head["isCrossRepository"] == true and
            String.downcase(get_in(head, ["headRepositoryOwner", "login"]) || "") == owner,
          do: head["number"]

    if same == [ctx.number],
      do: :ok,
      else:
        {:error,
         {:failed,
          "The head revision matched #{length(same)} pull requests instead of uniquely matching ##{ctx.number}."}}
  end

  # Whether maintainers may edit the branch, known only to the author of an open pull
  # request from a fork, where GitHub offers the choice; nil elsewhere.
  defp maintainer_edits(pr) do
    if pr["isCrossRepository"] == true and pr["viewerDidAuthor"] == true and
         pr["state"] == "OPEN" and is_boolean(pr["maintainerCanModify"]),
       do: pr["maintainerCanModify"]
  end

  # Whether the branch a done pull request came from is there to delete. What takes
  # another read to know is told by `delete_branch/1`.
  defp delete_branch?(access, pr) do
    done?(pr) and is_map(pr["headRef"]) and is_map(pr["headRepository"]) and
      not default_branch?(pr) and branch_writable?(access, pr)
  end

  defp done?(pr), do: pr["state"] in ["MERGED", "CLOSED"]

  defp default_branch?(pr),
    do: pr["headRefName"] == pr["headRepository"]["defaultBranchRef"]["name"]

  # A fork's branch is the fork's to let go of, whatever the account may do here.
  defp branch_writable?(access, pr) do
    if pr["isCrossRepository"] == false,
      do: access.can_write,
      else: up(pr["headRepository"]["viewerPermission"]) in ~w(ADMIN MAINTAIN WRITE)
  end

  # GitHub answers no `viewerPermission` to a GitHub App ("Will return null if
  # authenticated as an GitHub App"), whose own permissions it does not say either: an
  # app is offered what takes write access, and GitHub refuses what it was not given.
  # Any other account without one is not taken to have write access, and is told so.
  defp access(ctx, repo, can_update, did_author) do
    permission = trimmed(repo["viewerPermission"]) && up(repo["viewerPermission"])
    app? = permission == nil and app_token?(ctx)
    can_write = app? or permission in ~w(ADMIN MAINTAIN WRITE)

    %{
      can_write: can_write,
      can_triage: can_write or permission in ~w(TRIAGE TRIAGE_PLUS MODERATE),
      unreported: permission == nil and not app?,
      can_update: can_update != false,
      did_author: did_author == true,
      can_update_branch: false,
      maintainer_edits: nil
    }
  end

  @doc """
  Whether `gh` calls the pull request's host with a GitHub App installation token, told
  by its published prefix alone: the rest of its format changes.
  """
  def app_token?(ctx),
    do: String.starts_with?(HalC2.GitHub.token(ctx.cwd, ctx.host) || "", "ghs_")

  # Auto-merge is worth arming only where GitHub would wait: the repository allows it,
  # and the pull request is not mergeable this moment (`CLEAN`, or `UNSTABLE` with only
  # optional checks failing, or `HAS_HOOKS`), which GitHub refuses to arm.
  defp auto_merge_waits?(repo, pr),
    do:
      repo["autoMergeAllowed"] != false and
        up(pr["mergeStateStatus"]) not in ~w(CLEAN UNSTABLE HAS_HOOKS)

  defp merge_capabilities(repo),
    do: %{
      "merge" => repo["mergeCommitAllowed"] == true,
      "squash" => repo["squashMergeAllowed"] == true,
      "rebase" => repo["rebaseMergeAllowed"] == true
    }

  @unreported_access "GitHub did not report which access you have on this repository, so " <>
                       "what needs write or triage access is not offered."

  @doc """
  `PullRequestViewerPermissions`. Merging needs write; the author may also close,
  reopen and move a draft; anyone may comment; an author may not approve their own.
  `notice` says why something is missing when GitHub did not say what the account may do.
  """
  def permissions(access) do
    %{
      "actions" =>
        if(access.can_write,
          do:
            if(Map.get(access, :auto_merge_waits, true),
              do: ~w(merge enable-auto-merge disable-auto-merge revert approve-workflows),
              else: ~w(merge disable-auto-merge revert approve-workflows)
            ),
          else: []
        ) ++
          if(access.can_update, do: ~w(ready draft close reopen), else: []) ++
          if(access.can_update_branch, do: ["update-branch"], else: []) ++
          case access.maintainer_edits do
            nil -> []
            true -> ["stop-maintainer-edits"]
            false -> ["allow-maintainer-edits"]
          end,
      "comment" => true,
      "resolve" => access.can_write or access.did_author,
      "verdicts" => if(access.did_author, do: ["comment"], else: @verdicts),
      "requestReviewers" => access.can_write,
      "labels" => access.can_triage
    }
    |> put_present("stackRebase", if(access.can_write, do: true))
    |> put_present("deleteBranch", if(access[:delete_branch], do: true))
    |> put_present("notice", if(access.unreported, do: @unreported_access))
    |> put_present("updateMethods", if(access.can_update_branch, do: ~w(merge rebase)))
  end

  @doc """
  What the signed-in account may do here, asked fresh. Updating the branch is only
  known from the base comparison, which the detail read carries (`update_branch?`);
  the maintainer-edit toggles need only the light read, which has the head commit too
  (`"headSha"`), and what `act/6` goes by (`:pull`).
  """
  def viewer_permissions(ctx, update_branch? \\ false) do
    if update_branch? do
      with {:ok, detail, _} <- detail(ctx), do: {:ok, detail["viewerPermissions"]}
    else
      with {:ok, data} <- with_queue(ctx, &graphql(ctx, permissions_query(&1), vars(ctx))),
           %{} = repo <- data["repository"] do
        pr = repo["pullRequest"] || %{}

        # The detail's own answer, so `runAction` refuses what the detail does not offer.
        access =
          ctx
          |> access(repo, pr["viewerCanUpdate"], pr["viewerDidAuthor"])
          |> Map.put(:auto_merge_waits, auto_merge_waits?(repo, pr))
          |> Map.put(:maintainer_edits, maintainer_edits(pr))
          |> then(&Map.put(&1, :delete_branch, delete_branch?(&1, pr)))

        {:ok, Map.merge(permissions(access), %{"headSha" => trimmed(pr["headRefOid"]), pull: pr})}
      else
        {:error, _} = error -> error
        _ -> not_found(ctx)
      end
    end
  end

  defp permissions_query(queue?) do
    queue = if queue?, do: " isMergeQueueEnabled", else: ""
    String.replace(@permissions_query, "#QUEUE", queue)
  end

  @doc """
  The host-native stack the pull request is in, or nil; a host without stacks answers 404.
  Any other failure is an error, and so is an answer that cannot be read: neither says the
  pull request is in no stack.
  """
  def stack(ctx, details? \\ true) do
    with {:ok, stacks} <- rest(ctx, "stacks?pull_request=#{ctx.number}"),
         [%{"number" => number} = found | _] when is_integer(number) <- stacks,
         {:ok, %{"pull_requests" => layers} = found} when is_list(layers) <-
           if(details?, do: rest(ctx, "stacks/#{number}"), else: {:ok, found}) do
      base = if is_map(found["base"]), do: found["base"]["ref"], else: found["base"]

      {:ok,
       %{
         "id" =>
           if(found["id"] == nil,
             do: trimmed(found["node_id"]) || "#{number}",
             else: "#{found["id"]}"
           ),
         "number" => number,
         "url" => trimmed(found["html_url"]) || found["url"],
         "base" => base,
         "layers" =>
           for pr <- layers do
             %{
               "number" => pr["number"],
               "headBranch" => get_in(pr, ["head", "ref"]),
               "state" => state(%{"state" => pr["state"], "mergedAt" => pr["merged_at"]})
             }
             |> put_present("title", pr["title"])
             |> put_present("isDraft", pr["draft"])
             |> put_present("headSha", get_in(pr, ["head", "sha"]))
           end
       }}
    else
      [] -> {:ok, nil}
      {:error, {:not_found, _}} -> {:ok, nil}
      {:error, _} = error -> error
      _ -> decoded(:error)
    end
  end

  # --- activity ---------------------------------------------------------------------

  @doc """
  `PullRequestActivity`: the conversation from `gh pr view`, with the review threads,
  reactions, avatars, reviewers and commit stats that only GraphQL reaches. A failed
  thread read leaves a conversation marked truncated rather than none.
  """
  def activity(ctx) do
    token = Held.token()

    [view, threads] =
      Task.await_many(
        [
          Task.async(fn -> view(ctx, "author,comments,reviews,commits") end),
          Task.async(fn -> review_threads(ctx) end)
        ],
        :infinity
      )

    with {:ok, %{} = raw} <- view do
      t =
        case threads do
          {:ok, t} -> t
          _ -> empty_threads()
        end

      avatar = &with_avatar(&1, ctx.host, t.avatars, t.bots)
      # `gh pr view` marks a hidden comment, but not a hidden review.
      said = Enum.reject(view_comments(raw), &(&1["id"] in t.hidden))

      comments =
        (said ++ conversation(t.threads))
        |> Enum.map(fn comment ->
          body =
            if comment["kind"] == "review" and up(comment["reviewState"]) == "DISMISSED" and
                 renders_empty?(comment["body"]),
               do: t.dismissals[comment["id"]] || comment["body"],
               else: comment["body"]

          Map.merge(comment, %{
            "body" => body,
            "author" => avatar.(comment["author"]),
            "reactions" => comment["reactions"] || t.reactions_by_id[comment["id"]] || []
          })
        end)
        |> Enum.sort_by(& &1["createdAt"])

      commits =
        for commit <- if(t.commits != [], do: t.commits, else: view_commits(raw["commits"])) do
          commit
          |> Map.merge(t.stats[commit["oid"]] || %{})
          |> Map.update!("authors", &Enum.map(&1, fn author -> avatar.(author) end))
        end

      Held.put_commits(
        held_key(ctx),
        for(%{"oid" => "" <> oid} <- commits, do: oid),
        now(),
        token
      )

      {:ok,
       %{
         "author" => avatar.(actor(raw["author"])),
         "reviewers" => t.reviewers,
         "reactions" => t.reactions,
         "commits" => commits,
         "comments" => comments,
         "commentCount" => length(said) + t.count,
         "commentsTruncated" => t.truncated,
         "reviewThreads" =>
           for thread <- t.threads do
             Map.update!(thread, "comments", fn comments ->
               Enum.map(comments, &Map.update!(&1, "author", avatar))
             end)
           end
       }}
    else
      {:error, _} = error -> error
      _ -> decoded(:error)
    end
  end

  # A review with no words is kept only when its state is the event itself: GitHub
  # also opens an empty COMMENTED review around line comments, read from the threads.
  defp view_comments(raw) do
    issue =
      for c <- shown(raw["comments"]) do
        %{
          "id" => c["id"],
          "kind" => "issue-comment",
          "author" => actor(c["author"]),
          "body" => c["body"] || "",
          "createdAt" => c["createdAt"],
          "url" => trimmed(c["url"]),
          "path" => nil,
          "reviewState" => nil
        }
      end

    reviews =
      for r <- raw["reviews"] || [],
          at = trimmed(r["submittedAt"]),
          String.trim(r["body"] || "") != "" or
            up(r["state"]) in ~w(APPROVED CHANGES_REQUESTED DISMISSED) do
        %{
          "id" => r["id"],
          "kind" => "review",
          "author" => actor(r["author"]),
          "body" => r["body"] || "",
          "createdAt" => at,
          "url" => trimmed(r["url"]),
          "path" => nil,
          "reviewState" => trimmed(r["state"])
        }
      end

    Enum.sort_by(issue ++ reviews, & &1["createdAt"])
  end

  defp view_commits(commits) do
    for c <- commits || [] do
      %{
        "oid" => c["oid"],
        "messageHeadline" => c["messageHeadline"] || "",
        "committedDate" => c["committedDate"],
        "authors" =>
          for(
            a <- c["authors"] || [],
            login = trimmed(a["login"]) || trimmed(a["name"]) || trimmed(a["email"]),
            do: %{"login" => login, "name" => trimmed(a["name"]), "avatarUrl" => nil}
          )
      }
    end
  end

  # Without the comments and reviews a maintainer hid on GitHub.
  defp shown(nodes), do: Enum.reject(nodes || [], &hidden?/1)
  defp hidden?(node), do: is_map(node) and node["isMinimized"] == true

  defp renders_empty?(body),
    do: body |> String.replace(~r/<!--[\s\S]*?-->/, "") |> String.trim() == ""

  defp conversation(threads) do
    for thread <- threads, comment <- thread["comments"] do
      %{
        "id" => comment["id"],
        "kind" => "review-comment",
        "author" => comment["author"],
        "body" => comment["body"],
        "createdAt" => comment["createdAt"],
        "url" => comment["url"],
        "path" => thread["path"],
        "reviewState" => nil,
        "reactions" => comment["reactions"]
      }
    end
  end

  defp empty_threads,
    do: %{
      threads: [],
      count: 0,
      truncated: true,
      reactions: [],
      reactions_by_id: %{},
      reviewers: [],
      avatars: %{},
      bots: MapSet.new(),
      stats: %{},
      commits: [],
      dismissals: %{},
      hidden: []
    }

  # Review threads, up to ten pages of them; everything else rides on the first page.
  defp review_threads(ctx) do
    Enum.reduce_while(1..@thread_pages, {:more, nil, nil}, fn _, {:more, cursor, acc} ->
      case graphql(ctx, @threads_query, Map.put(vars(ctx), "cursor", cursor)) do
        {:ok, %{"repository" => %{"pullRequest" => %{} = pr}} = data} ->
          acc = threads_page(acc, pr, trimmed(get_in(data, ["viewer", "login"])))
          next = next_cursor(get_in(pr, ["reviewThreads", "pageInfo"]))
          if next, do: {:cont, {:more, next, acc}}, else: {:halt, {:ok, acc}}

        {:ok, _} ->
          {:halt, not_found(ctx)}

        error ->
          {:halt, error}
      end
    end)
    |> case do
      {:more, _, acc} -> {:ok, %{acc | truncated: true}}
      done -> done
    end
  end

  defp threads_page(acc, pr, viewer) do
    threads =
      for t <- get_in(pr, ["reviewThreads", "nodes"]) || [],
          path = trimmed(t["path"]),
          id = trimmed(t["id"]),
          loaded = get_in(t, ["comments", "nodes"]) || [],
          comments = shown(loaded),
          comments != [] do
        %{
          "id" => id,
          "path" => path,
          "line" => if(is_integer(t["line"]) and t["line"] > 0, do: t["line"]),
          "side" => if(up(t["diffSide"]) == "LEFT", do: "left", else: "right"),
          "isResolved" => t["isResolved"] == true,
          "isOutdated" => t["isOutdated"] == true,
          "comments" => Enum.map(comments, &thread_comment(&1, viewer)),
          "commentCount" =>
            (get_in(t, ["comments", "totalCount"]) || length(loaded)) -
              Enum.count(loaded, &hidden?/1)
        }
        |> put_present("nextCommentsCursor", next_cursor(get_in(t, ["comments", "pageInfo"])))
      end

    raw_actors =
      [pr["author"]] ++
        nodes(pr, ["comments", "nodes"], "author") ++
        nodes(pr, ["reviews", "nodes"], "author") ++
        nodes(pr, ["reviewRequests", "nodes"], "requestedReviewer") ++
        nodes(pr, ["latestReviews", "nodes"], "author") ++
        for(
          t <- get_in(pr, ["reviewThreads", "nodes"]) || [],
          c <- get_in(t, ["comments", "nodes"]) || [],
          do: c["author"]
        )

    avatars =
      for a <- raw_actors,
          l = a && trimmed(a["login"]),
          u = trimmed(a["avatarUrl"]),
          into: %{},
          do: {l, u}

    bots =
      for a <- raw_actors,
          actor = actor(a),
          actor["isBot"],
          into: MapSet.new(),
          do: actor["login"]

    page = %{
      threads: threads,
      count: Enum.sum_by(threads, & &1["commentCount"]),
      truncated: Enum.any?(threads, &Map.has_key?(&1, "nextCommentsCursor")),
      avatars: avatars,
      bots: bots
    }

    case acc do
      nil ->
        Map.merge(page, first_page(pr, viewer))

      acc ->
        %{
          acc
          | threads: acc.threads ++ page.threads,
            count: acc.count + page.count,
            truncated: acc.truncated or page.truncated,
            avatars: Map.merge(acc.avatars, page.avatars),
            bots: MapSet.union(acc.bots, page.bots)
        }
    end
  end

  defp first_page(pr, viewer) do
    reviewers =
      (nodes(pr, ["reviewRequests", "nodes"], "requestedReviewer") ++
         Enum.map(shown(get_in(pr, ["latestReviews", "nodes"])), &(&1 && &1["author"])))
      |> Enum.flat_map(&List.wrap(actor(&1)))
      |> Enum.uniq_by(& &1["login"])

    commit_nodes = nodes(pr, ["commits", "nodes"], "commit")

    %{
      reviewers: reviewers,
      reactions: reactions(pr["reactionGroups"], viewer),
      reactions_by_id:
        for(
          n <-
            (get_in(pr, ["comments", "nodes"]) || []) ++ (get_in(pr, ["reviews", "nodes"]) || []),
          id = trimmed(n["id"]),
          r = reactions(n["reactionGroups"], viewer),
          r != [],
          into: %{},
          do: {id, r}
        ),
      # A merge commit measured against its first parent would count the base's changes.
      stats:
        for(
          c <- commit_nodes,
          (get_in(c, ["parents", "totalCount"]) || 1) <= 1,
          is_integer(c["additions"]) and is_integer(c["deletions"]),
          into: %{},
          do:
            {c["oid"],
             %{"additions" => max(c["additions"], 0), "deletions" => max(c["deletions"], 0)}}
        ),
      commits: Enum.flat_map(commit_nodes, &graphql_commit/1),
      hidden:
        for(
          key <- ["comments", "reviews"],
          n <- get_in(pr, [key, "nodes"]) || [],
          hidden?(n),
          do: n["id"]
        ),
      dismissals:
        for(
          n <- get_in(pr, ["reviewDismissals", "nodes"]) || [],
          id = trimmed(get_in(n, ["review", "id"])),
          message = trimmed(n["dismissalMessage"]),
          into: %{},
          do: {id, message}
        )
    }
  end

  defp graphql_commit(c) do
    with oid when is_binary(oid) <- trimmed(c["oid"]),
         date when is_binary(date) <- trimmed(c["committedDate"]) do
      authors =
        for a <- get_in(c, ["authors", "nodes"]) || [],
            login = trimmed(get_in(a, ["user", "login"])) || trimmed(a["name"]) do
          %{
            "login" => login,
            "name" => trimmed(a["name"]),
            "avatarUrl" => trimmed(a["avatarUrl"])
          }
        end

      [
        %{
          "oid" => oid,
          "messageHeadline" => c["messageHeadline"] || "",
          "committedDate" => date,
          "authors" => authors
        }
      ]
    else
      _ -> []
    end
  end

  defp nodes(pr, path, key),
    do: Enum.flat_map(get_in(pr, path) || [], &List.wrap(&1 && &1[key]))

  # The author carries the facts the code review plugin trusts a comment by (`trust/2`'s
  # `isUser`, `association`, `id` and `type`).
  defp thread_comment(c, viewer),
    do: %{
      "id" => c["id"],
      "author" =>
        with(
          %{} = author <- actor(c["author"]),
          do:
            author
            |> put_present("isUser", if(c["author"]["__typename"] == "User", do: true))
            |> put_present("association", up(c["authorAssociation"]))
            |> put_present("id", trimmed(c["author"]["id"]))
            |> put_present("type", trimmed(c["author"]["__typename"]))
        ),
      "body" => c["body"] || "",
      "createdAt" => c["createdAt"],
      "url" => trimmed(c["url"]),
      "reactions" => reactions(c["reactionGroups"], viewer)
    }

  @doc "The rest of one review thread's comments, refused unless it is this pull request's."
  def thread_comments(ctx, thread_id, cursor) do
    variables = Map.merge(vars(ctx), %{"threadId" => thread_id, "cursor" => cursor})

    with {:ok, data} <- graphql(ctx, @thread_comments_query, variables) do
      own = get_in(data, ["repository", "pullRequest", "id"])
      node = data["node"] || %{}

      if own != nil and own == get_in(node, ["pullRequest", "id"]) do
        viewer = trimmed(get_in(data, ["viewer", "login"]))

        {:ok,
         %{
           "comments" =>
             for(c <- shown(get_in(node, ["comments", "nodes"])), do: thread_comment(c, viewer)),
           "nextCursor" => next_cursor(get_in(node, ["comments", "pageInfo"]))
         }}
      else
        out_of_scope()
      end
    end
  end

  # --- diffs ------------------------------------------------------------------------

  @diff_timeout 60_000
  @diff_max_bytes 8 * 1024 * 1024
  @files_page 100
  @listed_commits 250

  @doc """
  `PullRequestDiffResult`: a slice of the patch. The whole change comes from `gh pr
  diff` in one slice; GitHub refuses that past 300 files, and it can be too large to
  hold, so then (and for one commit, or a cursor) the files API is read a page of a
  hundred files at a time, the cursor being the page number.
  """
  def diff(ctx, cursor, commit) do
    page = cursor && Regex.match?(~r/^[1-9][0-9]{0,6}$/, cursor) && String.to_integer(cursor)

    cond do
      commit != nil and not sha?(commit) ->
        {:error, {:failed, "The named commit was not a commit sha."}}

      cursor != nil and not is_integer(page) ->
        {:error, {:failed, "The diff cursor was not one this pull request handed out."}}

      commit != nil ->
        with {:ok, commit} <- member(ctx, commit), do: files_page(ctx, page || 1, commit)

      cursor != nil ->
        files_page(ctx, page, nil)

      true ->
        args = ["pr", "diff", "#{ctx.number}"] ++ repo_args(ctx) ++ ["--color", "never"]

        case gh(ctx.cwd, args, timeout: @diff_timeout, max_bytes: @diff_max_bytes) do
          {:ok, patch} ->
            {:ok, %{"patch" => patch, "truncated" => false, "nextCursor" => nil}}

          # Refused (past 300 files) or too large: the files API serves it in pages. A
          # fallback that fails too reports the refusal, which explains the page.
          {:error, {reason, _}} = refused when reason in [:failed, :too_large] ->
            with {:error, _} <- files_page(ctx, 1, nil), do: refused

          error ->
            error
        end
    end
  end

  # One page of files as a unified patch: the files API gives each file's hunks with
  # no `diff --git` header, so the headers are written here.
  defp files_page(ctx, page, commit) do
    {owner, name} = split(ctx.repository)
    paging = "per_page=#{@files_page}&page=#{page}"

    args =
      if commit,
        do: ["repos/#{owner}/#{name}/commits/#{commit}?#{paging}", "--jq", ".files // []"],
        else: ["repos/#{owner}/#{name}/pulls/#{ctx.number}/files?#{paging}"]

    case gh(ctx.cwd, ["api", "--hostname", ctx.host | args],
           timeout: @diff_timeout,
           max_bytes: @diff_max_bytes
         ) do
      {:ok, out} ->
        case JSON.decode(out) do
          {:ok, files} when is_list(files) ->
            sections =
              for %{"filename" => path} = file when is_binary(path) <- files, do: file_patch(file)

            omitted = for {_, stat} <- sections, stat, do: stat

            {:ok,
             %{
               "patch" => Enum.map_join(sections, &elem(&1, 0)),
               "truncated" => omitted != [],
               # Counted before decoding, so a page of unreadable files still pages on.
               "nextCursor" => if(length(files) >= @files_page, do: "#{page + 1}")
             }
             |> put_present("omittedFileStats", if(omitted != [], do: omitted))}

          _ ->
            decoded(:error)
        end

      {:error, {:too_large, _}} ->
        {:error, {:failed, "Page #{page} of the changed files was too large to read."}}

      error ->
        error
    end
  end

  # A file's section and, for one whose hunks GitHub withheld (binary, or too large to
  # inline), its own line counts. A pure rename has no hunks and nothing withheld.
  defp file_patch(file) do
    path = file["filename"]
    hunks = file["patch"] || ""
    status = String.downcase(file["status"] || "")
    old = if status == "renamed", do: trimmed(file["previous_filename"]) || path, else: path
    additions = file["additions"] || 0
    deletions = file["deletions"] || 0

    header =
      ["diff --git #{quote_path("a/" <> old)} #{quote_path("b/" <> path)}"] ++
        if(status == "added", do: ["new file mode 100644"], else: []) ++
        if(status == "removed", do: ["deleted file mode 100644"], else: []) ++
        if(status == "renamed",
          do: ["rename from #{quote_path(old)}", "rename to #{quote_path(path)}"],
          else: []
        ) ++
        [
          "--- " <> if(status == "added", do: "/dev/null", else: quote_path("a/" <> old)),
          "+++ " <> if(status == "removed", do: "/dev/null", else: quote_path("b/" <> path))
        ]

    body = if hunks == "" or String.ends_with?(hunks, "\n"), do: hunks, else: hunks <> "\n"

    stat =
      if hunks == "" and additions + deletions > 0,
        do: %{"path" => path, "additions" => additions, "deletions" => deletions}

    {Enum.join(header, "\n") <> "\n" <> body, stat}
  end

  @escapes %{
    ?" => "\\\"",
    ?\\ => "\\\\",
    7 => "\\a",
    ?\b => "\\b",
    ?\t => "\\t",
    ?\n => "\\n",
    ?\v => "\\v",
    ?\f => "\\f",
    ?\r => "\\r"
  }

  @doc """
  A path as a patch header carries it, as `quoteGitPatchPath` writes it: git's quoted
  form when it holds a quote, a backslash or a control character.
  """
  def quote_path(path) do
    escaped =
      for <<char::utf8 <- path>>, into: "" do
        cond do
          escape = @escapes[char] ->
            escape

          char < 0x20 or char == 0x7F ->
            "\\" <> String.pad_leading(Integer.to_string(char, 8), 3, "0")

          true ->
            <<char::utf8>>
        end
      end

    if escaped == path, do: path, else: ~s("#{escaped}")
  end

  # The full sha of `commit`, or a refusal when it is not one of the pull request's:
  # GitHub answers for any commit of the repository. Ids read a moment ago (by the
  # conversation, or an earlier check) are not asked for again.
  defp member(ctx, commit) do
    sha = String.downcase(commit)

    case named(Held.commits(held_key(ctx), now()), sha) do
      nil -> listed_member(ctx, sha, Held.token(), 1, [])
      oid -> {:ok, oid}
    end
  end

  # GitHub lists 250 of a pull request's commits at most, so one missing from a full
  # list is compared with the pull request's ends instead.
  defp listed_member(ctx, sha, token, page, read) do
    {owner, name} = split(ctx.repository)
    path = "repos/#{owner}/#{name}/pulls/#{ctx.number}/commits?per_page=100&page=#{page}"

    with {:ok, oids} when is_list(oids) <- api_json(ctx, path, "[.[].sha]") do
      read = read ++ oids
      Held.put_commits(held_key(ctx), read, now(), token)

      cond do
        oid = named(oids, sha) -> {:ok, oid}
        length(read) >= @listed_commits -> held_compared(ctx, sha, token, read)
        length(oids) == 100 -> listed_member(ctx, sha, token, page + 1, read)
        true -> not_its_commit()
      end
    else
      {:ok, _} -> decoded(:error)
      error -> error
    end
  end

  defp named(oids, sha), do: Enum.find(oids, &String.starts_with?(&1, sha))

  # An accepted commit is held with the listed ones.
  defp held_compared(ctx, sha, token, read) do
    with {:ok, oid} <- compared_member(ctx, sha) do
      Held.put_commits(held_key(ctx), [oid | read], now(), token)
      {:ok, oid}
    end
  end

  # A commit of the pull request is in its head's history and not in its base's.
  defp compared_member(ctx, sha) do
    {owner, name} = split(ctx.repository)

    # A later page of a comparison leaves out its files.
    compare = fn from, to ->
      api_json(
        ctx,
        "repos/#{owner}/#{name}/compare/#{from}...#{to}?per_page=1&page=2",
        "[.ahead_by, .merge_base_commit.sha]"
      )
    end

    with {:ok, [base, head]} <-
           api_json(ctx, "repos/#{owner}/#{name}/pulls/#{ctx.number}", "[.base.sha, .head.sha]"),
         # The head holds the commit only when their merge base is the commit itself,
         # which also gives its full id.
         {:ok, [_, oid]} <- compare.(head, sha),
         true <- String.starts_with?(oid, sha),
         {:ok, [ahead, _]} when ahead > 0 <- compare.(base, oid) do
      {:ok, oid}
    else
      {:error, {:not_found, _}} -> not_its_commit()
      {:error, _} = error -> error
      _ -> not_its_commit()
    end
  end

  defp api_json(ctx, path, jq) do
    with {:ok, out} <- gh(ctx.cwd, ["api", "--hostname", ctx.host, path, "--jq", jq]),
         do: decoded(JSON.decode(out))
  end

  defp not_its_commit,
    do: {:error, {:failed, "The named commit is not one of this pull request's."}}

  defp held_key(ctx),
    do: {String.downcase(ctx.host), String.downcase(ctx.repository), ctx.number, ctx.cwd}

  # `HalC2.PullRequests`' clock, which tests move.
  defp now,
    do:
      (Application.get_env(:hal_c2, :pull_requests_clock) ||
         fn -> System.system_time(:millisecond) end).()

  @doc "Both sides of one file of the pull request (or of one of its commits)."
  def file_contents(ctx, input) do
    case input["commit"] do
      nil ->
        contents(ctx, input, nil)

      commit ->
        with true <- sha?(commit),
             {:ok, oid} <- member(ctx, commit) do
          contents(ctx, input, oid)
        else
          false -> {:error, {:failed, "The named commit was not a commit sha."}}
          error -> error
        end
    end
  end

  defp contents(ctx, input, commit) do
    {owner, name} = split(ctx.repository)

    {path, jq} =
      if commit,
        do: {"commits/#{commit}", "[.parents[0].sha, .sha] | @tsv"},
        else: {"pulls/#{ctx.number}", "[.base.sha, .head.sha] | @tsv"}

    revisions = fn ->
      gh(ctx.cwd, ["api", "--hostname", ctx.host, "repos/#{owner}/#{name}/#{path}", "--jq", jq])
    end

    # The revisions and the changed-file guard are independent reads; neither
    # waits on the other.
    with [revisions, changed] <-
           Task.await_many(
             [Task.async(revisions), Task.async(fn -> changed_file(ctx, commit, input) end)],
             :infinity
           ),
         :ok <- changed,
         {:ok, out} <- revisions,
         [base, head] <- out |> String.trim_trailing() |> String.split("\t"),
         true <-
           sha?(head) and
             (sha?(base) or (commit != nil and input["changeType"] == "new" and base == "")) do
      [old, new] =
        Task.await_many(
          [
            Task.async(fn ->
              if input["changeType"] == "new",
                do: {:ok, ""},
                else: raw_file(ctx, base, input["oldPath"])
            end),
            Task.async(fn ->
              if input["changeType"] == "deleted",
                do: {:ok, ""},
                else: raw_file(ctx, head, input["newPath"])
            end)
          ],
          :infinity
        )

      with {:ok, old} <- old,
           {:ok, new} <- new,
           do: {:ok, %{"oldContents" => old, "newContents" => new}}
    else
      {:error, _} = error ->
        error

      _ ->
        {:error,
         {:failed, "Pull request ##{ctx.number} reported no usable base and head revisions."}}
    end
  end

  # Only a file this change (or the named commit of it) actually changes may be
  # expanded: both paths a client names must be the two sides of one entry of
  # the host's own list of changed files, exactly as they will be read, so
  # contents of any other file of the repository at the base or head are never
  # handed out through a pull request.
  defp changed_file(ctx, commit, input, page \\ 1) do
    {owner, name} = split(ctx.repository)
    paging = "per_page=#{@files_page}&page=#{page}"

    args =
      if commit,
        do: ["repos/#{owner}/#{name}/commits/#{commit}?#{paging}", "--jq", ".files // []"],
        else: ["repos/#{owner}/#{name}/pulls/#{ctx.number}/files?#{paging}"]

    case gh(ctx.cwd, ["api", "--hostname", ctx.host | args],
           timeout: @diff_timeout,
           max_bytes: @diff_max_bytes
         ) do
      {:ok, out} ->
        case JSON.decode(out) do
          {:ok, files} when is_list(files) ->
            found = Enum.any?(files, &sides_of?(&1, input))

            cond do
              found -> :ok
              length(files) < @files_page -> {:error, {:not_found, "The file was not found."}}
              true -> changed_file(ctx, commit, input, page + 1)
            end

          _ ->
            decoded(:error)
        end

      error ->
        error
    end
  end

  # The side a change type leaves empty is never read, so it need not match.
  defp sides_of?(file, input) do
    new = file["filename"]
    old = file["previous_filename"] || new

    is_binary(new) and
      (input["changeType"] == "deleted" or input["newPath"] == new) and
      (input["changeType"] == "new" or input["oldPath"] == old)
  end

  defp raw_file(ctx, revision, path) do
    {owner, name} = split(ctx.repository)

    encoded =
      path |> String.split("/") |> Enum.map_join("/", &encode/1)

    args = [
      "api",
      "--hostname",
      ctx.host,
      "--header",
      "Accept: application/vnd.github.raw+json",
      "repos/#{owner}/#{name}/contents/#{encoded}?ref=#{encode(revision)}"
    ]

    with {:ok, out} <- gh(ctx.cwd, args, timeout: 60_000), do: expandable(out, path)
  end

  @doc "`text`, the file at `path`, when its unchanged lines can be shown: up to 1 MB of text."
  def expandable(text, path) do
    cond do
      byte_size(text) > 1024 * 1024 ->
        oversized(path)

      String.contains?(text, <<0>>) or not String.valid?(text) ->
        {:error, {:failed, "The diff file '#{path}' is binary."}}

      true ->
        {:ok, text}
    end
  end

  @doc "Why the file at `path`, over 1 MB, is not shown whole."
  def oversized(path),
    do: {:error, {:failed, "The diff file '#{path}' exceeds the 1 MB expansion limit."}}

  # As `encodeURIComponent` does, for a path segment or query value.
  defp encode(text), do: URI.encode(text, &URI.char_unreserved?/1)

  defp sha?(value), do: is_binary(value) and Regex.match?(~r/^[0-9a-f]{7,64}$/i, value)

  @doc """
  The lines each changed file adds and removes and the pull request's own totals:
  `{:ok, [{path, additions, deletions}], {additions, deletions}}`. A thousand files are
  read at most; past that the files add up to less than the totals.
  """
  def file_lines(ctx, cursor \\ nil, page \\ 1, read \\ []) do
    with {:ok, data} <- graphql(ctx, @file_lines_query, Map.put(vars(ctx), "after", cursor)) do
      pr = get_in(data, ["repository", "pullRequest"]) || %{}

      read =
        read ++
          for %{"path" => path} = file <- get_in(pr, ["files", "nodes"]) || [],
              do: {path, file["additions"] || 0, file["deletions"] || 0}

      case next_cursor(get_in(pr, ["files", "pageInfo"])) do
        next when next != nil and page < @file_lines_pages ->
          file_lines(ctx, next, page + 1, read)

        _ ->
          {:ok, read, {pr["additions"], pr["deletions"]}}
      end
    end
  end

  @doc "Which files the signed-in account has marked viewed, five pages at most."
  def files_viewed(ctx) do
    Enum.reduce_while(1..@files_viewed_pages, {nil, []}, fn page, {after_cursor, files} ->
      case graphql(ctx, @files_viewed_query, Map.put(vars(ctx), "after", after_cursor)) do
        {:ok, data} ->
          found = get_in(data, ["repository", "pullRequest", "files"]) || %{}

          files =
            files ++
              for n <- found["nodes"] || [], n, n["path"] not in [nil, ""] do
                state =
                  case up(n["viewerViewedState"]) do
                    "VIEWED" -> "viewed"
                    "DISMISSED" -> "dismissed"
                    _ -> "unviewed"
                  end

                %{"path" => n["path"], "state" => state}
              end

          case next_cursor(found["pageInfo"]) do
            nil ->
              {:halt, {:ok, %{"files" => files, "truncated" => false}}}

            _ when page == @files_viewed_pages ->
              {:halt, {:ok, %{"files" => files, "truncated" => true}}}

            next ->
              {:cont, {next, files}}
          end

        error ->
          {:halt, error}
      end
    end)
  end

  @doc """
  Marks files viewed or not. GitHub marks whatever its head has of a file, so with `seen`,
  the commit the user read, one that differs between the two is left unmarked and named in
  the refusal, the others being marked all the same.
  """
  def set_files_viewed(ctx, files, seen \\ nil)
  def set_files_viewed(_ctx, [], _seen), do: :ok

  def set_files_viewed(ctx, files, nil) do
    with {:ok, id} <- node_id(ctx), do: mark_files(ctx, id, files)
  end

  # GitHub's mutation takes no commit: a push between this read of the head and the mark is
  # not noticed, and its version of the file is marked.
  def set_files_viewed(ctx, files, seen) do
    with {:ok, id, head} <- node_head(ctx),
         {:ok, changed} <-
           changed_since(ctx, for(%{"viewed" => true} = f <- files, do: f["path"]), seen, head),
         :ok <-
           mark_files(
             ctx,
             id,
             Enum.reject(files, &(&1["viewed"] == true and &1["path"] in changed))
           ) do
      if changed == [], do: :ok, else: SeenCommit.refuse_marks(changed)
    end
  end

  defp node_head(ctx) do
    case graphql(ctx, @node_head_query, vars(ctx)) do
      {:ok, %{"repository" => %{"pullRequest" => %{"id" => id, "headRefOid" => head}}}} ->
        {:ok, id, head}

      {:ok, _} ->
        not_found(ctx)

      error ->
        error
    end
  end

  # Which of `paths` the commit `head` has another version of than `seen` has. The entries
  # of their folders tell, in one read: asked for by its path, a submodule or a file that is
  # not there is an error. Every file changed since a commit GitHub does not have.
  defp changed_since(ctx, paths, seen, head) do
    if paths == [] or SeenCommit.head?(seen, head) do
      {:ok, []}
    else
      folders = paths |> Enum.map(&folder/1) |> Enum.uniq() |> Enum.with_index()
      params = Enum.map_join(folders, fn {_, i} -> ", $seen#{i}: String!, $head#{i}: String!" end)

      fields =
        for {_, i} <- folders, side <- ["seen", "head"] do
          "  #{side}#{i}: object(expression: $#{side}#{i}) { ... on Tree { entries { name oid mode } } }\n"
        end

      query = """
      query($owner: String!, $name: String!, $seen: GitObjectID!#{params}) {
        repository(owner: $owner, name: $name) {
        known: object(oid: $seen) { oid }
      #{fields}  }
      }
      """

      variables =
        for {folder, i} <- folders,
            {side, commit} <- [{"seen", seen}, {"head", head}],
            into: ctx |> vars() |> Map.delete("number") |> Map.put("seen", seen),
            do: {"#{side}#{i}", "#{commit}:#{folder}"}

      with {:ok, data} <- graphql(ctx, query, variables) do
        repository = data["repository"] || %{}
        index = Map.new(folders)

        version = fn side, path ->
          Enum.find_value(
            get_in(repository, ["#{side}#{index[folder(path)]}", "entries"]) || [],
            &(&1["name"] == Path.basename(path) and {&1["oid"], &1["mode"]})
          )
        end

        {:ok,
         Enum.filter(
           paths,
           &(repository["known"] == nil or version.("seen", &1) != version.("head", &1))
         )}
      end
    end
  end

  # The folder a file is in, as git names it: the root is nothing.
  defp folder(path) do
    case Path.dirname(path) do
      "." -> ""
      folder -> folder
    end
  end

  # Marks each of `files` as it says, in one aliased mutation.
  defp mark_files(_ctx, _id, []), do: :ok

  defp mark_files(ctx, id, files) do
    params = Enum.map_join(Enum.with_index(files), ", ", fn {_, i} -> "$path#{i}: String!" end)

    fields =
      Enum.map_join(Enum.with_index(files), "\n", fn {file, i} ->
        verb = if file["viewed"], do: "markFileAsViewed", else: "unmarkFileAsViewed"

        "  f#{i}: #{verb}(input: { pullRequestId: $pullRequestId, path: $path#{i} }) { clientMutationId }"
      end)

    variables =
      for(
        {file, i} <- Enum.with_index(files),
        into: %{"pullRequestId" => id},
        do: {"path#{i}", file["path"]}
      )

    done(graphql(ctx, "mutation($pullRequestId: ID!, #{params}) {\n#{fields}\n}", variables))
  end

  # --- changes ----------------------------------------------------------------------

  @doc """
  Runs a pull request action through `gh pr`, or GraphQL and REST where `gh` has none. With
  `seen`, a full commit id, `merge` and `enable-auto-merge` are of that head or not made.
  """
  def action(ctx, action, merge, update, seen \\ nil)

  def action(ctx, "revert", _merge, _update, _seen) do
    with {:ok, id} <- node_id(ctx),
         do: done(graphql(ctx, @revert_mutation, %{"pullRequestId" => id}))
  end

  def action(ctx, "allow-maintainer-edits", _merge, _update, _seen),
    do: maintainer_edits(ctx, true)

  def action(ctx, "stop-maintainer-edits", _merge, _update, _seen),
    do: maintainer_edits(ctx, false)

  # GitHub itself compares the head, for a merge, for auto-merge and for a merge queue alike.
  # What a later push does to an auto-merge that was turned on is the repository's to say. gh
  # succeeds without merging when the pull request is merged or queued already, so one
  # somebody else merges at a newer commit, after the caller's read of the head and before
  # this, is answered as merged.
  def action(ctx, action, merge, _update, seen)
      when seen != nil and action in ["merge", "enable-auto-merge"] do
    auto = if action == "enable-auto-merge", do: ["--auto"], else: []
    flags = auto ++ ["--#{merge || "merge"}", "--match-head-commit=#{seen}"]
    gh = gh(ctx.cwd, ["pr", "merge", "#{ctx.number}"] ++ repo_args(ctx) ++ flags)
    with {:error, _} = error <- done(gh), do: settled(ctx, error, action, seen)
  end

  def action(ctx, action, merge, update, _seen) do
    [sub | flags] =
      case action do
        "merge" -> ["merge", "--#{merge || "merge"}"]
        "enable-auto-merge" -> ["merge", "--auto", "--#{merge || "merge"}"]
        "disable-auto-merge" -> ["merge", "--disable-auto"]
        "update-branch" -> ["update-branch" | if(update == "rebase", do: ["--rebase"], else: [])]
        "ready" -> ["ready"]
        "draft" -> ["ready", "--undo"]
        "close" -> ["close"]
        "reopen" -> ["reopen"]
      end

    done(gh(ctx.cwd, ["pr", sub, "#{ctx.number}"] ++ repo_args(ctx) ++ flags))
  end

  defp settled(ctx, error, action, seen) do
    SeenCommit.settle(error, action, seen, fn ->
      with {:ok, pr} <- view(ctx, "headRefOid,state"),
           do: {:ok, up(pr["state"]) == "MERGED", pr["headRefOid"]}
    end)
  end

  # The mutations that answer with the pull request as they leave it, which `gh pr` does
  # not say. https://docs.github.com/en/graphql/reference/mutations
  @replying %{
    "merge" => "mergePullRequest",
    "enable-auto-merge" => "enablePullRequestAutoMerge",
    "disable-auto-merge" => "disablePullRequestAutoMerge",
    "ready" => "markPullRequestReadyForReview",
    "draft" => "convertPullRequestToDraft",
    "close" => "closePullRequest"
  }

  @doc """
  As `action/5` on `pull`, the pull request as `viewer_permissions/2` just read it, but
  `{:replied, reply}` when GitHub's reply says what the pull request is now
  (`HalC2.PullRequests.Reply`). It is asked for one only where `gh pr` would do no more
  than ask the same: a merge that GitHub would refuse without an administrator's say,
  or that goes through a merge queue, is left to `gh`, which knows both.
  """
  def act(ctx, action, merge, update, seen, pull) do
    if replies?(action, pull),
      do: ask(ctx, action, merge, seen, pull["id"]),
      else: action(ctx, action, merge, update, seen)
  end

  defp replies?(action, %{"id" => id, "state" => "OPEN"} = pull) when is_binary(id) do
    queued? = pull["isMergeQueueEnabled"] == true
    now? = up(pull["mergeStateStatus"]) in ~w(CLEAN UNSTABLE HAS_HOOKS)

    case action do
      "merge" -> now? and not queued? and pull["isDraft"] == false
      # `gh` merges at once what waits for nothing, which GitHub refuses to arm.
      "enable-auto-merge" -> not now? and not queued?
      "ready" -> pull["isDraft"] == true
      "draft" -> pull["isDraft"] == false
      _ -> is_map_key(@replying, action)
    end
  end

  defp replies?(_action, _pull), do: false

  defp ask(ctx, action, merge, seen, id) do
    merges? = action in ["merge", "enable-auto-merge"]

    {params, input, variables} =
      if merges?,
        do:
          {", $method: PullRequestMergeMethod, $head: GitObjectID",
           ", mergeMethod: $method, expectedHeadOid: $head",
           %{"method" => up(merge || "merge"), "head" => seen}},
        else: {"", "", %{}}

    mutation = """
    mutation($pullRequestId: ID!#{params}) {
      #{@replying[action]}(input: { pullRequestId: $pullRequestId#{input} }) {
        pullRequest { state isDraft updatedAt mergedAt closedAt headRefOid autoMergeRequest { mergeMethod } }
      }
    }
    """

    case graphql(ctx, mutation, Map.put(variables, "pullRequestId", id)) do
      {:ok, data} -> replied(action, get_in(data, [@replying[action], "pullRequest"]))
      error when merges? and seen != nil -> settled(ctx, error, action, seen)
      error -> error
    end
  end

  # A reply that does not show what was done is from before it, and says nothing.
  defp replied(action, %{"state" => _, "updatedAt" => updated} = pr) when is_binary(updated) do
    armed? = pr["autoMergeRequest"] != nil

    reply =
      %{
        "state" => state(pr),
        "isDraft" => pr["isDraft"] == true,
        "updatedAt" => updated,
        "mergedAt" => trimmed(pr["mergedAt"]),
        "closedAt" => trimmed(pr["closedAt"]),
        "headSha" => trimmed(pr["headRefOid"]),
        "autoMergeEnabled" => armed?
      }
      |> put_present("autoMergeMethod", merge_method(pr["autoMergeRequest"]["mergeMethod"]))

    shown? =
      case action do
        "merge" -> reply["state"] == "merged"
        "close" -> reply["state"] == "closed"
        "ready" -> not reply["isDraft"]
        "draft" -> reply["isDraft"]
        "enable-auto-merge" -> armed? or reply["state"] == "merged"
        "disable-auto-merge" -> not armed?
      end

    if shown?, do: {:replied, reply}, else: :ok
  end

  defp replied(_action, _pull), do: :ok

  @doc """
  Deletes the branch a merged or closed pull request came from, in the repository it is in,
  or says why it was kept. It goes only at the pull request's last commit, which GitHub
  compares in the request that deletes it, so a push in between keeps it.
  """
  def delete_branch(ctx) do
    with {:ok, data} <- graphql(ctx, @branch_query, vars(ctx)),
         %{"pullRequest" => %{} = pr} = repo <- data["repository"],
         nil <- kept(ctx, access(ctx, repo, nil, nil), pr),
         %{"headRepository" => %{"id" => home}, "headRefName" => branch} <- pr,
         into = %{"repository" => home, "branch" => branch},
         {:ok, %{"node" => %{"pullRequests" => %{"nodes" => []}}}} <-
           graphql(ctx, @into_branch_query, into) do
      deletion = %{
        "repository" => home,
        "branch" => "refs/heads/" <> branch,
        "last" => pr["headRefOid"],
        "none" => String.duplicate("0", 40)
      }

      done(graphql(ctx, @delete_branch_mutation, deletion))
    else
      {:error, _} = error ->
        error

      {:ok, %{"node" => %{"pullRequests" => %{"nodes" => [%{"number" => other} | _]}}}} ->
        {:error, {:failed, "Pull request ##{other} merges into this branch, so it was kept."}}

      {:ok, _} ->
        decoded(:error)

      _ ->
        not_found(ctx)
    end
  end

  # Why the branch is not to be deleted, as an error, or nil.
  defp kept(ctx, access, pr) do
    branch = ~s("#{pr["headRefName"]}")
    home = pr["headRepository"]["nameWithOwner"]
    tip = pr["headRef"]["target"]["oid"]

    why =
      cond do
        not done?(pr) ->
          "Pull request ##{ctx.number} is still open, so #{branch} was kept."

        home == nil or pr["headRef"] == nil ->
          "#{branch} was not found on GitHub, so nothing was deleted."

        default_branch?(pr) ->
          "#{branch} is the default branch of #{home}, so it was kept."

        not branch_writable?(access, pr) ->
          "You need write access to #{home} to delete #{branch}, so it was kept."

        tip == nil or tip != pr["headRefOid"] ->
          "#{branch} has commits that came after pull request ##{ctx.number}, so it was kept."

        other = List.first(pr["headRef"]["associatedPullRequests"]["nodes"] || []) ->
          "Pull request ##{other["number"]} is open from #{branch} too, so it was kept."

        true ->
          nil
      end

    if why, do: {:error, {:failed, why}}
  end

  @approval_head "headRefOid,headRefName,isCrossRepository,headRepositoryOwner"

  @doc """
  Approves the workflow runs of a fork's pull request that wait for a maintainer, for
  `seen` alone: the head commit the user was shown, or the head GitHub has now when the
  client named none. The head is read again before each run, so a push in between stops
  there. Every run is one GitHub lists for that commit, which is what approving it lets
  run. A pull request from the repository itself has none to approve.
  """
  def approve_workflows(ctx, seen \\ nil) do
    with {:ok, pr} <- view(ctx, @approval_head) do
      if pr["isCrossRepository"] == false,
        do: :ok,
        else: approve_runs(ctx, pr, trimmed(seen) || trimmed(pr["headRefOid"]))
    end
  end

  defp approve_runs(ctx, pr, seen) do
    with :ok <- same_head(ctx, pr, seen),
         {:ok, runs} <- approval_runs(ctx, pr) do
      Enum.reduce_while(runs, :ok, fn run, :ok ->
        with {:ok, now} <- view(ctx, @approval_head),
             :ok <- same_head(ctx, now, seen),
             {:ok, _} <- rest(ctx, "actions/runs/#{run.id}/approve", method: "POST") do
          {:cont, :ok}
        else
          error -> {:halt, error}
        end
      end)
    end
  end

  # A head GitHub does not report is `approval_runs/2`'s to refuse in its own words.
  defp same_head(ctx, pr, seen) do
    if trimmed(pr["headRefOid"]) in [nil, seen],
      do:
        complete_head(
          ctx,
          trimmed(pr["headRefOid"]),
          get_in(pr, ["headRepositoryOwner", "login"]) || "",
          pr["headRefName"]
        ),
      else:
        {:error,
         {:failed,
          "The head revision of ##{ctx.number} changed before its workflows could be approved."}}
  end

  defp maintainer_edits(ctx, allow) do
    with {:ok, id} <- node_id(ctx),
         do: done(graphql(ctx, @maintainer_mutation, %{"pullRequestId" => id, "allow" => allow}))
  end

  def comment(ctx, body),
    do:
      done(
        gh(ctx.cwd, ["pr", "comment", "#{ctx.number}"] ++ repo_args(ctx) ++ ["--body-file", "-"],
          input: body
        )
      )

  @doc "Rewrites the title, the description, or both; an absent one is left as it is."
  def update(ctx, fields) do
    with {:ok, id} <- node_id(ctx),
         do: done(graphql(ctx, @update_mutation, Map.put(fields, "pullRequestId", id)))
  end

  def update_comment(ctx, id, kind, body) do
    with :ok <- own_subject(ctx, id),
         do: done(graphql(ctx, @comment_mutations[kind], %{"commentId" => id, "body" => body}))
  end

  # GitHub keeps one pending review per account per pull request, and refuses a new
  # one while a draft started on GitHub is unsubmitted. The draft is the user's: it is
  # named, never submitted or discarded for them.
  @pending_review "This account has an unsubmitted draft review on this pull request on GitHub. " <>
                    "Submit or discard it there, then publish again."

  @doc """
  Submits a whole review, its line comments with it, of `commit_id` when given (else
  of the head GitHub has then).
  """
  def submit_review(ctx, verdict, body, comments, commit_id \\ nil) do
    review = %{
      "event" =>
        %{"comment" => "COMMENT", "approve" => "APPROVE", "request-changes" => "REQUEST_CHANGES"}[
          verdict
        ],
      "body" => body,
      "comments" =>
        for c <- comments do
          {line, side} =
            case c["position"] do
              %{"kind" => "added", "newLine" => line} -> {line, "RIGHT"}
              %{"kind" => "deleted", "oldLine" => line} -> {line, "LEFT"}
              %{"kind" => "context", "side" => "left", "oldLine" => line} -> {line, "LEFT"}
              %{"kind" => "context", "newLine" => line} -> {line, "RIGHT"}
            end

          %{"path" => c["path"], "line" => line, "side" => side, "body" => c["body"]}
        end
    }

    review = if is_binary(commit_id), do: Map.put(review, "commit_id", commit_id), else: review

    case rest(ctx, "pulls/#{ctx.number}/reviews", method: "POST", input: JSON.encode!(review)) do
      {:error, {reason, detail}} = error when is_binary(detail) ->
        if String.contains?(String.downcase(detail), "one pending review"),
          do: {:error, {reason, @pending_review}},
          else: error

      answer ->
        done(answer)
    end
  end

  def reply(ctx, thread_id, body),
    do: done(graphql(ctx, @reply_mutation, %{"threadId" => thread_id, "body" => body}))

  def resolve(ctx, thread_id, resolved),
    do: done(graphql(ctx, @resolution_mutations[resolved == true], %{"threadId" => thread_id}))

  @doc "Reacts to a remark, or to the pull request itself when `subject` is nil."
  def react(ctx, subject, content, reacted) do
    subject =
      if subject,
        do: with(:ok <- own_subject(ctx, subject), do: {:ok, subject}),
        else: node_id(ctx)

    content = Enum.find_value(@reactions, fn {github, ours} -> ours == content && github end)

    with {:ok, subject} <- subject,
         do:
           done(
             graphql(ctx, @reaction_mutations[reacted == true], %{
               "subjectId" => subject,
               "content" => content
             })
           )
  end

  @doc """
  Who stands behind a pull request, for deciding whether to act on it: `%{"viewer",
  "viewerId", "author", "isCrossRepository", "headOwner", "headOwnerId",
  "headOwnerType", "headSha", "baseRef", "baseSha", "mergeBase", "committers",
  "committersComplete", "committersInferred", "pusher", "comments", "labeled",
  "requested"}`. An actor is
  `%{"login", "id", "type", "isBot", "isUser", "association", "role"}`: `id` is the
  account's immutable node id and `type` its kind (`User`, `Bot`, `Organization`,
  `Mannequin`), so a renamed account keeps its identity and a recycled login does
  not take it. `association` is GitHub's `authorAssociation` (`OWNER`, `MEMBER`,
  `COLLABORATOR`, `CONTRIBUTOR`, `NONE`, ...), known for the author and each
  commenter; `role` is the actor's permission on the repository (`admin`, `maintain`,
  `write`, `triage`, `read`), read for an author who is a member or collaborator, as
  neither says what they can do, and for whoever last added `label`, last asked the
  viewer for a review, last force-pushed the head and supplied its commits, and nil
  where GitHub would not say. `committers` are the distinct accounts that supplied
  the head's commits, never by Git's own author or committer fields: a commit's
  signer where GitHub verified a user's signature; for any other, one GitHub signed
  itself (`web-flow`) included, whoever can push to the head repository: no one added
  on a branch of the repository itself, whose writers alone can push there, and the
  owner of a fork. A supplier GitHub links to no account (a gone fork) is an actor
  with a nil `login`. `committersComplete` is false when the head has more commits
  than one read holds, and `committersInferred` is true when a fork's owner was
  named for a commit no signature vouches for: anyone the owner lets push to the
  fork may have supplied it. `pusher` is whoever last force-pushed the head, or nil; an
  actor with a nil `login` when the last hundred events may have left it out or its
  account is gone.
  `baseRef` and `baseSha` are the base branch and its tip as read, and `mergeBase`
  the merge-base of that tip and the head (nil where GitHub would not compare
  them). `comments` are
  the last hundred, each an actor with its `body` and `createdAt`; `labeled` and
  `requested` are that event's actor with its `createdAt`, or nil, and when other
  events matched at the same time, `tied` lists their actors who are someone else
  (an unreadable one, or one the last hundred events may have left out at that time,
  with a nil `login`). `isUser` says the account is a user's: a bot or a mannequin
  of an import may have a user's login, so only a user's login can name the viewer
  or a user, and only a user has a `role` read.
  """
  def trust(ctx, label \\ nil) do
    with {:ok, data} <- graphql(ctx, @trust_query, vars(ctx)),
         %{} = pr <- get_in(data, ["repository", "pullRequest"]) do
      viewer = trimmed(get_in(data, ["viewer", "login"]))
      author = trust_author(ctx, trust_actor(pr["author"], pr["authorAssociation"]))
      events = get_in(pr, ["timelineItems", "nodes"]) || []
      label = trimmed(label)
      # A full page GitHub does not say is all there is may have left older events out:
      # those at its earliest time are not all seen.
      cut =
        if length(events) >= 100 and
             get_in(pr, ["timelineItems", "pageInfo", "hasPreviousPage"]) != false,
           do: events |> Enum.filter(&is_map/1) |> Enum.map(&event_at/1) |> Enum.min(fn -> 0 end)

      labeled =
        if label,
          do:
            last_event(
              events,
              cut,
              "LabeledEvent",
              &(String.downcase(trimmed(get_in(&1, ["label", "name"])) || "") ==
                  String.downcase(label))
            ),
          else: {nil, []}

      requested =
        if viewer,
          do:
            last_event(
              events,
              cut,
              "ReviewRequestedEvent",
              &same_login?(get_in(&1, ["requestedReviewer", "login"]), viewer)
            ),
          else: {nil, []}

      pushed = last_event(events, cut, "HeadRefForcePushedEvent", fn _ -> true end)

      # A full page that may have left older events out and shows no force-push says
      # nothing of the last one: whoever made it is unknown, never no one.
      pusher =
        case pushed do
          {nil, _} when cut != nil -> %{"login" => nil}
          {nil, _} -> nil
          # A force-push by an account since deleted has no actor: someone unknown.
          _ -> event_actors(ctx, pushed, author) || %{"login" => nil}
        end

      {committers, complete, inferred} = trust_committers(ctx, pr["commits"], author, pr)

      # The merge-base the diff is taken from, as GitHub compares the base's tip
      # with the head: it moves only when the head is rebased onto the base or the
      # base is rewritten, where the base's tip moves with every merge into it.
      merge_base =
        with base when is_binary(base) <- trimmed(get_in(pr, ["baseRef", "target", "oid"])),
             head when is_binary(head) <- trimmed(pr["headRefOid"]),
             {:ok, %{"merge_base_commit" => %{"sha" => sha}}} <-
               rest(ctx, "compare/#{base}...#{head}?per_page=1") do
          trimmed(sha)
        else
          _ -> nil
        end

      {:ok,
       %{
         "viewer" => viewer,
         "viewerId" => trimmed(get_in(data, ["viewer", "id"])),
         "author" => author,
         "isCrossRepository" => pr["isCrossRepository"] == true,
         "headOwner" => trimmed(get_in(pr, ["headRepositoryOwner", "login"])),
         "headOwnerId" => trimmed(get_in(pr, ["headRepositoryOwner", "id"])),
         "headOwnerType" => trimmed(get_in(pr, ["headRepositoryOwner", "__typename"])),
         "headSha" => trimmed(pr["headRefOid"]),
         "baseRef" => trimmed(pr["baseRefName"]),
         "baseSha" => trimmed(get_in(pr, ["baseRef", "target", "oid"])),
         "mergeBase" => merge_base,
         "committers" => committers,
         "committersComplete" => complete,
         "committersInferred" => inferred,
         "pusher" => pusher,
         "comments" => trust_comments(get_in(pr, ["comments", "nodes"]) || []),
         "labeled" => event_actors(ctx, labeled, author),
         "requested" => event_actors(ctx, requested, author)
       }}
    else
      {:error, _} = error -> error
      _ -> not_found(ctx)
    end
  end

  defp trust_comments(nodes) do
    for c <- nodes, is_map(c), actor = trust_actor(c["author"], c["authorAssociation"]) do
      Map.merge(actor, %{"body" => c["body"] || "", "createdAt" => c["createdAt"]})
    end
  end

  defp trust_actor(raw, association) do
    with %{"login" => login} = actor <- actor(raw) do
      %{
        "login" => login,
        "id" => trimmed(raw["id"]),
        "type" => trimmed(raw["__typename"]),
        "isBot" => actor["isBot"] == true,
        "isUser" => raw["__typename"] == "User",
        "association" => up(association),
        "role" => nil
      }
    end
  end

  # The author with their role, where their association leaves it open: `OWNER` says it,
  # and no other association is one of the repository's own people.
  defp trust_author(ctx, %{"association" => association} = author)
       when association in ~w(MEMBER COLLABORATOR),
       do: with_role(author, ctx)

  defp trust_author(_ctx, author), do: author

  # How many distinct suppliers of a head have their permission read: each is a call
  # of its own, and one past them keeps no role, which only keeps it untrusted.
  @committer_roles 10

  # The distinct accounts that supplied the head's commits (`supplier/2`), each with
  # its standing in the repository, whether every commit was read, and whether any was
  # put down to a fork's owner without a signature. No `commits` at all reads as none
  # read.
  defp trust_committers(ctx, %{"nodes" => nodes} = commits, author, pr) when is_list(nodes) do
    supplied =
      nodes |> Enum.filter(&is_map/1) |> Enum.map(&supplier(get_in(&1, ["commit"]) || %{}))

    pushers = pushers(pr)

    suppliers =
      supplied
      |> Enum.map(&if(&1 == :pushers, do: pushers, else: &1))
      |> Enum.reject(&(&1 == :writers))
      |> Enum.uniq_by(&supplier_key/1)

    committers =
      suppliers
      |> Enum.with_index()
      |> Enum.map(fn
        {:unlinked, _index} ->
          %{"login" => nil}

        {{:account, raw}, index} ->
          case trust_actor(raw, nil) do
            nil -> %{"login" => nil}
            actor -> if index < @committer_roles, do: standing(actor, ctx, author), else: actor
          end
      end)

    {committers, get_in(commits, ["pageInfo", "hasNextPage"]) != true,
     :pushers in supplied and pushers != :writers}
  end

  defp trust_committers(_ctx, _commits, _author, _pr), do: {[], false, true}

  # Who supplied one commit of a pull request's head. Never an account linked solely by the
  # commit's self-reported email, which anyone can forge:
  # - signed with a user's key GitHub verified (`signature.signer`), that signer;
  # - anything else, one GitHub signed itself included (`signature.wasSignedByGitHub`,
  #   signer `web-flow`: an edit on its site, a merge, a bot's commit), whoever can
  #   push to the head repository. GitHub's signature does not vouch for the author:
  #   a squash merge names whoever opened the pull request, whoever merged it and
  #   whatever was pushed to it. On a branch of the repository itself only its writers
  #   can push, so `:writers`, which adds no supplier; on a fork its owner, or
  #   `:unlinked` when the fork or its owner is gone.
  defp supplier(commit) do
    sig = commit["signature"]
    signer = is_map(sig) && sig["signer"]

    if match?(%{"isValid" => true}, sig) and sig["wasSignedByGitHub"] != true and
         is_map(signer) and not same_login?(signer["login"], "web-flow"),
       do: {:account, signer},
       else: :pushers
  end

  # Whoever can push to `pr`'s head repository, for a commit no signature vouches for.
  defp pushers(%{"isCrossRepository" => false}), do: :writers

  defp pushers(pr) do
    case pr["headRepositoryOwner"] do
      %{"login" => login} = owner when is_binary(login) -> {:account, owner}
      _ -> :unlinked
    end
  end

  defp supplier_key(:unlinked), do: :unlinked
  defp supplier_key({:account, raw}), do: {:account, account_key(raw)}

  # One account, told apart from another that shares its login: its kind and its
  # immutable id where GitHub gave one, else its login.
  defp account_key(raw), do: {raw["__typename"], raw["id"] || String.downcase(raw["login"] || "")}

  # The same account as `author`, by id where both have one, else by kind and login.
  defp same_account?(%{"id" => id}, %{"id" => other}) when is_binary(id) and is_binary(other),
    do: id == other

  defp same_account?(actor, author),
    do:
      is_map(author) and actor["type"] == author["type"] and
        same_login?(actor["login"], author["login"])

  # `actor` with its standing in the repository: the author's own when it is the author,
  # else its permission.
  defp standing(actor, ctx, author) do
    if same_account?(actor, author) and match?(%{"isUser" => true}, actor),
      do: Map.merge(actor, Map.take(author, ~w(association role))),
      else: with_role(actor, ctx)
  end

  # `actor` with its permission, read by login. Only a user's is read, and a
  # user goes by no other account's: a bot, a mannequin of an import or any other
  # kind of account may share its login with a user it is not. The permission is
  # read by login, so it is the actor's only when GitHub says it is of the account
  # with the actor's id: the login may have changed hands since the actor was read.
  defp with_role(%{"isUser" => true, "id" => own} = actor, ctx) do
    case rest(ctx, "collaborators/#{encode(actor["login"])}/permission") do
      {:ok, %{"user" => %{"node_id" => ^own}} = answer} when is_binary(own) ->
        Map.put(actor, "role", collaborator_role(answer))

      _ ->
        actor
    end
  end

  defp with_role(actor, _ctx), do: actor

  @doc """
  What `actors` can do in the repository, as `{:ok, %{id => role}}`: people who said
  something on the pull request, as `activity/1` names a comment's author. Only a member's
  or collaborator's is read, as `trust/2` reads its author's, and of the first ten alone:
  each is a request of its own. One not read, or that GitHub would not say, is left out.
  """
  def roles(ctx, actors) do
    asked =
      actors
      |> Enum.filter(&(&1["association"] in ~w(MEMBER COLLABORATOR)))
      |> Enum.take(@committer_roles)

    {:ok,
     for(
       actor <- asked,
       %{"id" => id, "role" => role} when is_binary(role) <- [with_role(actor, ctx)],
       into: %{},
       do: {id, role}
     )}
  end

  @doc """
  The account holding `login` on the pull request's host now, as
  `{:ok, %{"login", "id", "type"}}` with its immutable node id and kind, `{:ok, nil}`
  when no account holds it, or an error when it could not be read. For binding a
  trusted login to the account that holds it (`trust/2`'s actors carry the same id).
  """
  def account(ctx, login) do
    case gh_json(ctx.cwd, ["api", "--hostname", ctx.host, "users/#{encode(login)}"]) do
      {:ok, %{"login" => name} = user} when is_binary(name) ->
        {:ok,
         %{"login" => name, "id" => trimmed(user["node_id"]), "type" => trimmed(user["type"])}}

      {:ok, _} ->
        {:error, {:failed, "GitHub answered in an unexpected shape."}}

      {:error, {:not_found, _}} ->
        {:ok, nil}

      error ->
        error
    end
  end

  # The latest of the matching events, last in timeline order, and the others GitHub
  # gives the same time: within one second its order cannot be relied on, so whoever
  # made any of them may be the one who made the latest. `{nil, []}` when none match.
  # At `cut`, the earliest time of a page with older events left out, some of those
  # may be at the same time too: one unseen, with no actor, is among the tied.
  defp last_event(events, cut, type, match?) do
    matching =
      Enum.filter(events, &(is_map(&1) and &1["__typename"] == type and match?.(&1)))

    case matching do
      [] ->
        {nil, []}

      _ ->
        latest = matching |> Enum.map(&event_at/1) |> Enum.max()
        [last | tied] = matching |> Enum.filter(&(event_at(&1) == latest)) |> Enum.reverse()
        unseen = if cut != nil and latest <= cut, do: [%{"actor" => nil}], else: []
        {last, tied ++ unseen}
    end
  end

  defp event_at(event), do: HalC2.Projection.JS.epoch_ms(event["createdAt"]) || 0

  # The latest event's actor, with `tied` holding the actors of the others at its time
  # who are someone else; the trigger counts only if all of them are trusted.
  defp event_actors(_ctx, {nil, _tied}, _author), do: nil

  defp event_actors(ctx, {event, tied}, author) do
    with %{} = actor <- event_actor(ctx, event, author) do
      # Someone else is another account: a login and its kind, as a bot or a mannequin
      # may have a user's login.
      account =
        &{get_in(&1, ["actor", "__typename"]),
         String.downcase(get_in(&1, ["actor", "login"]) || "")}

      others =
        tied
        |> Enum.reject(&(account.(&1) == account.(event)))
        |> Enum.uniq_by(account)
        |> Enum.map(&(event_actor(ctx, &1, author) || %{"login" => nil}))

      if others == [], do: actor, else: Map.put(actor, "tied", others)
    end
  end

  # The event's actor with their standing on the repository (`standing/3`): GitHub
  # gives events no association. Unreadable, nil.
  defp event_actor(ctx, event, author) do
    case trust_actor(event["actor"], nil) do
      nil -> nil
      actor -> actor |> standing(ctx, author) |> Map.put("createdAt", event["createdAt"])
    end
  end

  # A collaborator's role on the repository: one of GitHub's own, or for a custom
  # role the base permission it extends, which is all a reader of it can go by.
  # Neither known, nil.
  @standard_roles ~w(admin maintain write triage read none)
  defp collaborator_role(answer) do
    role = trimmed(answer["role_name"])
    if role in @standard_roles, do: role, else: trimmed(answer["permission"])
  end

  defp same_login?(a, b) when is_binary(a) and is_binary(b),
    do: String.downcase(a) == String.downcase(b)

  defp same_login?(_a, _b), do: false

  @doc """
  Who a review may be asked of, whoever is already asked first; never the author. With a
  `query`, GitHub searches everyone by name and login, past the first page.
  """
  def reviewer_candidates(ctx, query \\ nil) do
    query = trimmed(query)
    variables = put_present(vars(ctx), "query", query)

    with {:ok, data} <- graphql(ctx, @reviewer_candidates_query, variables),
         %{} = repo <- data["repository"] do
      author = trimmed(get_in(repo, ["pullRequest", "author", "login"]))

      requested =
        for r <-
              nodes(repo["pullRequest"] || %{}, ["reviewRequests", "nodes"], "requestedReviewer"),
            r,
            id = trimmed(r["slug"]) || trimmed(r["login"]),
            query == nil or named?([id, r["name"]], query) do
          candidate(r, id, if(trimmed(r["slug"]), do: "team", else: "user"), true)
        end

      assignable =
        for u <- get_in(repo, ["assignableUsers", "nodes"]) || [],
            u,
            login = trimmed(u["login"]),
            login != author,
            not Enum.any?(requested, &(&1["kind"] == "user" and &1["id"] == login)) do
          candidate(u, login, "user", false)
        end

      {:ok,
       %{
         "candidates" => requested ++ assignable,
         "truncated" => get_in(repo, ["assignableUsers", "pageInfo", "hasNextPage"]) == true
       }}
    else
      {:error, _} = error -> error
      _ -> not_found(ctx)
    end
  end

  defp named?(names, query),
    do: Enum.any?(names, &String.contains?(String.downcase(&1 || ""), String.downcase(query)))

  defp candidate(raw, id, kind, requested?),
    do: %{
      "id" => id,
      "kind" => kind,
      "login" => id,
      "name" => trimmed(raw["name"]),
      "avatarUrl" => trimmed(raw["avatarUrl"]),
      "isRequested" => requested?
    }

  def request_reviewers(ctx, reviewers, requested) do
    body = %{
      "reviewers" => for(%{"kind" => "user", "id" => id} <- reviewers, do: id),
      "team_reviewers" => for(%{"kind" => "team", "id" => id} <- reviewers, do: id)
    }

    method = if requested, do: "POST", else: "DELETE"

    done(
      rest(ctx, "pulls/#{ctx.number}/requested_reviewers",
        method: method,
        input: JSON.encode!(body)
      )
    )
  end

  @doc """
  The issues and pull requests a comment may name for the `query` typed after `#`: the one
  of exactly that number, then numbers that start with it, then titles, the last updated
  first within each. No query answers the last updated.
  """
  def reference_candidates(ctx, query) do
    query = trimmed(query) || ""

    number =
      case Integer.parse(query) do
        {number, ""} when number in 1..2_147_483_647 -> number
        _ -> nil
      end

    # Quoted, so what was typed adds no qualifier of its own to the search.
    phrase = String.replace(query, ["\"", "\\"], " ")

    variables =
      Map.merge(vars(ctx), %{
        "number" => number || 1,
        "exact" => number != nil,
        "typed" => trimmed(phrase) != nil,
        "titled" => ~s(repo:#{ctx.repository} in:title "#{phrase}" sort:updated-desc),
        "recent" => "repo:#{ctx.repository} sort:updated-desc"
      })

    with {:ok, data} <- graphql(ctx, @references_query, variables) do
      found = &(get_in(data, [&1, "nodes"]) || [])

      by_number =
        [get_in(data, ["repository", "issueOrPullRequest"]) | found.("recent")]
        |> Enum.filter(&(is_map(&1) and String.starts_with?("#{&1["number"]}", query)))

      {:ok,
       %{
         "candidates" =>
           for(
             %{"number" => n} = item when is_integer(n) <- by_number ++ found.("titled"),
             do: reference(item)
           )
           |> Enum.uniq_by(& &1["number"])
           |> Enum.sort_by(&reference_rank(Integer.to_string(&1["number"]), query))
       }}
    end
  end

  defp reference(item),
    do: %{
      "reference" => "##{item["number"]}",
      "kind" => if(item["__typename"] == "PullRequest", do: "change-request", else: "issue"),
      "number" => item["number"],
      "title" => item["title"] || "",
      "state" => String.downcase(item["state"] || "open")
    }

  defp reference_rank(number, number), do: 0
  defp reference_rank(number, query), do: if(String.starts_with?(number, query), do: 1, else: 2)

  @doc "The repository's labels, with the applied ones marked; an applied one it no longer defines leads."
  def label_candidates(ctx) do
    with {:ok, data} <- graphql(ctx, @label_candidates_query, vars(ctx)),
         %{} = repo <- data["repository"] do
      applied =
        for l <- get_in(repo, ["pullRequest", "labels", "nodes"]) || [],
            l,
            name = trimmed(l["name"]),
            do: name

      defined =
        for l <- get_in(repo, ["labels", "nodes"]) || [], l, name = trimmed(l["name"]) do
          %{
            "name" => name,
            "color" => trimmed(l["color"]),
            "description" => trimmed(l["description"]),
            "isApplied" => name in applied
          }
        end

      missing =
        for name <- applied,
            not Enum.any?(defined, &(&1["name"] == name)),
            do: %{"name" => name, "color" => nil, "description" => nil, "isApplied" => true}

      {:ok,
       %{
         "candidates" => missing ++ defined,
         "truncated" => get_in(repo, ["labels", "pageInfo", "hasNextPage"]) == true
       }}
    else
      {:error, _} = error -> error
      _ -> not_found(ctx)
    end
  end

  @worn_labels_query """
  query($owner: String!, $name: String!, $number: Int!) {
    repository(owner: $owner, name: $name) {
      pullRequest(number: $number) { id labels(first: #{@page}) { pageInfo { hasNextPage } nodes { id name } } }
    }
  }
  """
  @remove_labels_mutation """
  mutation($labelableId: ID!, $labelIds: [ID!]!) {
    removeLabelsFromLabelable(input: { labelableId: $labelableId, labelIds: $labelIds }) {
      clientMutationId
    }
  }
  """

  @doc """
  Puts `labels` on the pull request, or takes them off, leaving every other label as it
  is. A pull request is an issue to the labels API. Taking off goes by label id: REST
  names the label in the path, where one called `.` would mean every label. One already
  gone is nothing to do.
  """
  def set_labels(ctx, labels, true),
    do:
      done(
        rest(ctx, "issues/#{ctx.number}/labels",
          method: "POST",
          input: JSON.encode!(%{"labels" => labels})
        )
      )

  def set_labels(ctx, labels, false) do
    named = MapSet.new(labels, &String.downcase/1)

    with {:ok, data} <- graphql(ctx, @worn_labels_query, vars(ctx)),
         %{"id" => id} = pr <- get_in(data, ["repository", "pullRequest"]) do
      worn = for l <- get_in(pr, ["labels", "nodes"]) || [], do: l
      found = Enum.filter(worn, &(String.downcase(&1["name"]) in named))
      more? = get_in(pr, ["labels", "pageInfo", "hasNextPage"]) == true

      cond do
        more? and length(found) < MapSet.size(named) ->
          {:error,
           {:failed,
            "This pull request has more labels than can be read here. Take the label off on GitHub."}}

        found == [] ->
          :ok

        true ->
          ids = for l <- found, do: l["id"]
          done(graphql(ctx, @remove_labels_mutation, %{"labelableId" => id, "labelIds" => ids}))
      end
    else
      {:error, _} = error -> error
      _ -> not_found(ctx)
    end
  end

  defp node_id(ctx) do
    case graphql(ctx, @node_id_query, vars(ctx)) do
      {:ok, %{"repository" => %{"pullRequest" => %{"id" => id}}}} -> {:ok, id}
      {:ok, _} -> not_found(ctx)
      error -> error
    end
  end

  # A client-given node id can name a remark on any pull request on the host, so it
  # is checked against the one the request names before anything is written.
  defp own_subject(ctx, subject) do
    case graphql(ctx, @subject_query, Map.put(vars(ctx), "subjectId", subject)) do
      {:ok, data} ->
        own = get_in(data, ["repository", "pullRequest", "id"])
        node = data["node"]
        actual = node && (get_in(node, ["pullRequest", "id"]) || node["id"])
        if own != nil and own == actual, do: :ok, else: out_of_scope()

      error ->
        error
    end
  end

  defp done({:ok, _}), do: :ok
  defp done(error), do: error

  defp not_found(ctx), do: {:error, {:not_found, "Pull request ##{ctx.number} was not found."}}

  defp out_of_scope,
    do: {:error, {:failed, "The named subject did not belong to the named pull request."}}

  # --- JSON ----------------------------------------------------------------------------

  # A requested reviewer as an actor: a person by their login, a team by the
  # `organisation/slug` it is asked as, each with the name and picture the host
  # gave. A team is its own reviewer, never the member whose login is its slug.
  defp reviewer_actor(raw) do
    slug = raw && trimmed(raw["slug"])
    login = raw && trimmed(raw["login"])

    cond do
      slug ->
        org = trimmed(get_in(raw, ["organization", "login"]))

        [
          %{
            "login" => if(org, do: "#{org}/#{slug}", else: slug),
            "name" => trimmed(raw["name"]),
            "avatarUrl" => trimmed(raw["avatarUrl"])
          }
        ]

      login ->
        [
          %{
            "login" => login,
            "name" => trimmed(raw["name"]),
            "avatarUrl" => trimmed(raw["avatarUrl"])
          }
        ]

      true ->
        []
    end
  end

  @doc "A `PullRequestActor`, or nil for anyone with no login."
  def actor(nil), do: nil

  def actor(raw) do
    with login when is_binary(login) <- trimmed(raw["login"]) do
      %{
        "login" => login,
        "name" => trimmed(raw["name"]),
        "avatarUrl" => trimmed(raw["avatarUrl"])
      }
      |> put_present("isBot", if(raw["__typename"] == "Bot" or raw["is_bot"] == true, do: true))
    end
  end

  @doc """
  An actor with a face: the one GitHub reported, else the one every install serves at
  `/<login>.png`. Apps post as `name[bot]`, which names no picture.
  """
  def with_avatar(actor, host, avatars \\ %{}, bots \\ MapSet.new())
  def with_avatar(nil, _host, _avatars, _bots), do: nil

  def with_avatar(actor, host, avatars, bots) do
    actor =
      if MapSet.member?(bots, actor["login"]), do: Map.put(actor, "isBot", true), else: actor

    fallback =
      if Regex.match?(~r/^[a-z0-9][a-z0-9-]{0,38}$/i, actor["login"]),
        do: "https://#{host}/#{actor["login"]}.png?size=80"

    %{actor | "avatarUrl" => actor["avatarUrl"] || avatars[actor["login"]] || fallback}
  end

  def state(raw) do
    cond do
      trimmed(raw["mergedAt"]) -> "merged"
      up(raw["state"]) == "MERGED" -> "merged"
      up(raw["state"]) == "CLOSED" -> "closed"
      true -> "open"
    end
  end

  defp mergeability(value) do
    case up(value) do
      "MERGEABLE" -> "mergeable"
      "CONFLICTING" -> "conflicting"
      _ -> "unknown"
    end
  end

  # Whether the pull request is in the merge queue now, and where; nil when it is not.
  defp merge_queue(%{"state" => state, "position" => position})
       when is_binary(state) and is_integer(position),
       do: %{
         "state" => state |> String.downcase() |> String.replace("_", "-"),
         "position" => position
       }

  defp merge_queue(_), do: nil

  # The latest time the pull request left the merge queue, and why; nil when it never has.
  defp merge_queue_removal(%{"nodes" => [%{"createdAt" => at} = node | _]}) when is_binary(at),
    do: %{"at" => at, "reason" => trimmed(node["reason"])}

  defp merge_queue_removal(_), do: nil

  defp merge_method(value) do
    case up(value) do
      method when method in ~w(MERGE SQUASH REBASE) -> String.downcase(method)
      _ -> nil
    end
  end

  # GitHub's own decision counts only reviews that satisfy branch rules, so where
  # it has one it wins: an approving review does not approve a pull request GitHub
  # still marks review-required. When it has none, the latest review per reviewer
  # decides, changes requested first.
  defp review_decision(value, latest) do
    summarized =
      case up(value) do
        "APPROVED" -> "approved"
        "CHANGES_REQUESTED" -> "changes-requested"
        "REVIEW_REQUIRED" -> "review-required"
        _ -> nil
      end

    reviews = if is_map(latest), do: latest["nodes"] || [], else: latest || []
    states = MapSet.new(shown(reviews), &up(&1 && &1["state"]))

    cond do
      summarized != nil -> summarized
      "CHANGES_REQUESTED" in states -> "changes-requested"
      "APPROVED" in states -> "approved"
      true -> nil
    end
  end

  defp labels(raw),
    do:
      for(
        l <- raw || [],
        name = trimmed(l["name"]),
        do: %{"name" => name, "color" => trimmed(l["color"])}
      )

  defp check_status(check) do
    status = up(check["status"])

    if status not in [nil, "", "COMPLETED"] do
      "pending"
    else
      case up(check["conclusion"] || check["state"]) do
        "SUCCESS" -> "success"
        "ACTION_REQUIRED" -> "action-required"
        s when s in ~w(FAILURE ERROR TIMED_OUT STARTUP_FAILURE) -> "failure"
        "CANCELLED" -> "cancelled"
        "SKIPPED" -> "skipped"
        s when s in ~w(PENDING EXPECTED) -> "pending"
        _ -> "neutral"
      end
    end
  end

  @doc """
  `PullRequestCheck`s, one per check rather than per run of it: the newest run of each
  workflow and name, in the order each first appeared; names shared across workflows
  read `workflow / name`.
  """
  def checks(raw) do
    entries =
      for c <- raw || [], name = trimmed(c["name"]) || trimmed(c["context"]) do
        check = %{
          "name" => name,
          "status" => check_status(c),
          "description" => trimmed(c["description"]),
          "url" => trimmed(c["detailsUrl"]) || trimmed(c["targetUrl"])
        }

        {check, trimmed(c["workflowName"]),
         timestamp(c["completedAt"]) || timestamp(c["startedAt"])}
      end

    {order, newest} =
      Enum.reduce(entries, {[], %{}}, fn entry, {order, newest} ->
        {check, workflow, _at} = entry
        key = {workflow, check["name"]}

        case newest do
          %{^key => kept} ->
            if better?(entry, kept),
              do: {order, Map.put(newest, key, entry)},
              else: {order, newest}

          _ ->
            {[key | order], Map.put(newest, key, entry)}
        end
      end)

    survivors = order |> Enum.reverse() |> Enum.map(&newest[&1])
    counts = Enum.frequencies_by(survivors, fn {check, _, _} -> check["name"] end)

    for {check, workflow, _} <- survivors do
      if workflow && counts[check["name"]] > 1,
        do: %{check | "name" => "#{workflow} / #{check["name"]}"},
        else: check
    end
  end

  # One run of a check still going means the check is pending, however an
  # earlier finished run of it ended: a workflow run on both push and
  # pull_request leaves a passing run beside the one still running, and
  # calling that passing wakes readers with news that is not true yet.
  defp better?({check, _workflow, at}, {kept, _kept_workflow, kept_at}) do
    cond do
      check["status"] == "pending" and kept["status"] != "pending" -> true
      kept["status"] == "pending" and check["status"] != "pending" -> false
      true -> newer?(at, kept_at)
    end
  end

  defp newer?(nil, kept), do: kept == nil
  defp newer?(at, kept), do: kept == nil or at >= kept

  # An instant, however the host spelled it: "12:00:00.500Z" is after
  # "12:00:00Z", which comparing the spellings would miss.
  defp timestamp(value) do
    case trimmed(value) do
      "0001-01-01T00:00:00Z" ->
        nil

      at when is_binary(at) ->
        case DateTime.from_iso8601(at) do
          {:ok, instant, _offset} -> DateTime.to_unix(instant, :microsecond)
          _ -> nil
        end

      _ ->
        nil
    end
  end

  # The one word a row has room for; a failure outranks anything still running.
  defp rollup(raw) do
    statuses =
      Enum.map(checks(raw), & &1["status"]) ++
        for c <- raw || [],
            trimmed(c["name"]) == nil and trimmed(c["context"]) == nil,
            do: check_status(c)

    cond do
      Enum.any?(statuses, &(&1 in ["failure", "cancelled"])) -> "failing"
      Enum.any?(statuses, &(&1 in ["pending", "action-required"])) -> "pending"
      "success" in statuses -> "passing"
      true -> nil
    end
  end

  # The viewer's own login is left out of `actors`; `count` still counts them.
  defp reactions(groups, viewer) do
    me = viewer && String.downcase(viewer)

    for g <- groups || [], content = @reactions[up(g["content"])] do
      logins =
        for n <- get_in(g, ["reactors", "nodes"]) || [],
            login = n && trimmed(n["login"]),
            do: login

      count = max(get_in(g, ["reactors", "totalCount"]) || length(logins), length(logins))

      %{
        "content" => content,
        "count" => count,
        "actors" => Enum.reject(logins, &(String.downcase(&1) == me)),
        "viewerHasReacted" => g["viewerHasReacted"] == true
      }
    end
    |> Enum.filter(&(&1["count"] > 0))
  end

  defp next_cursor(%{"hasNextPage" => true} = page_info), do: trimmed(page_info["endCursor"])
  defp next_cursor(_), do: nil

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp trimmed(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp trimmed(_), do: nil

  defp up(value) when is_binary(value), do: value |> String.trim() |> String.upcase()
  defp up(_), do: nil
end
