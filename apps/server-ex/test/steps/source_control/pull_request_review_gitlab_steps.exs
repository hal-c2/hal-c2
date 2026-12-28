defmodule HalC2.Steps.SourceControl.PullRequestReviewGitLab do
  @moduledoc """
  The steps of `features/source-control/pull-request-review.feature` about reviewing a
  GitLab merge request. A review is sent to a GitLab that keeps what it is sent
  (`HalC2.Test.FakeGitLab`), so a step reads back what the merge request then holds; what
  the merge request already says is answered by the fake `glab` (`World.cli_rules/2`).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.{FakeGitLab, Mc}
  alias HalC2.Test.Mc.World

  @repository "acme/shop"
  @web "https://gitlab.com/#{@repository}/-/merge_requests"
  @missing "glab: 404 Not Found (HTTP 404)\n"
  @refs %{"base_sha" => "base-1", "start_sha" => "start-1", "head_sha" => "head-2"}

  # --- sending a review -----------------------------------------------------------------

  step "the user wrote 3 line comments and a summary for a GitLab merge request", context do
    context |> keeping() |> written("Nearly there.")
  end

  step "the user wrote 3 line comments for a GitLab merge request on a server older than GitLab 18.9",
       context do
    context |> keeping(version: "18.8.0-ee") |> written("")
  end

  step "GitLab refuses the second line comment", context do
    :ok = FakeGitLab.fail([:ok, :refused])
    context
  end

  step "the line comments are posted first, then the summary, then the approval", context do
    assert {:ok, _} = context.reply
    held = FakeGitLab.state()
    assert Enum.map(held.notes, & &1.body) == remarks(context) ++ [context.summary]

    assert Enum.map(held.writes, &elem(&1, 0)) ==
             ~w(mr/discussions mr/discussions mr/discussions mr/notes mr/approve)

    # The approval names the commit the user read.
    assert held.approved == "head-1"
    context
  end

  step "the user is told the review failed", context do
    assert {:error, _, _} = context.reply
    assert told(context) =~ "GitLab did not take the comment on src/cart.ts line 12: "
    assert told(context) =~ "1 of the review's 4 comments are posted"
    context
  end

  step "the first line comment stays posted", context do
    assert Enum.map(FakeGitLab.state().notes, & &1.body) == Enum.take(remarks(context), 1)
    context
  end

  step "the merge request is not approved", context do
    held = FakeGitLab.state()
    assert held.approved == nil
    refute Enum.any?(held.writes, &match?({"mr/approve", _}, &1))
    context
  end

  step "the user is added as a reviewer and requests changes, before the comments and summary are posted",
       context do
    assert {:ok, _} = context.reply
    held = FakeGitLab.state()

    assert [{"graphql", asked} | posted] = held.writes
    assert asked["query"] =~ "mergeRequestSetReviewers"
    assert asked["query"] =~ "mergeRequestRequestChanges"

    assert asked["variables"] == %{
             "projectPath" => @repository,
             "iid" => "7",
             "viewer" => [FakeGitLab.user()]
           }

    assert Enum.map(posted, &elem(&1, 0)) ==
             ~w(mr/discussions mr/discussions mr/discussions mr/notes)

    assert %{changes_requested: 1, approved: nil} = held
    context
  end

  step "GitLab takes one reviewer, and somebody else is it", context do
    :ok = FakeGitLab.take_seat()
    context
  end

  step "changes are requested once, and the comments and summary are posted", context do
    assert {:ok, _} = context.reply
    held = FakeGitLab.state()
    assert %{changes_requested: 1, standing: "REQUESTED_CHANGES"} = held
    assert Enum.map(held.notes, & &1.body) == remarks(context) ++ [context.summary]
    context
  end

  step "the merge request reads {string}", %{args: [words]} = context do
    assert decision(context) == decision_named(words)
    context
  end

  step "the user is told GitLab's reason", context do
    assert {:error, _, _} = context.reply
    assert told(context) =~ "Field 'mergeRequestRequestChanges' doesn't exist on type 'Mutation'"
    context
  end

  step "none of the line comments is posted", context do
    assert FakeGitLab.state().notes == []
    context
  end

  step "a GitLab merge request that reports no diff revisions", context do
    keeping(context, refs: false)
  end

  step "the user submits a review with a line comment on it", context do
    submit(context, "comment", "Nearly there.", [remark(12)])
  end

  step "nothing is posted", context do
    assert %{notes: [], writes: []} = FakeGitLab.state()
    context
  end

  step "the user drafted a review comment on lines {int} to {int} of {string} in merge request {int}",
       %{args: [first, last, path, number]} = context do
    draft =
      last
      |> remark()
      |> Map.merge(%{
        "path" => path,
        "startPosition" => %{"kind" => "added", "newLine" => first},
        "position" => %{"kind" => "context", "oldLine" => 13, "newLine" => last}
      })

    context |> keeping(number: number) |> Map.merge(%{line_comments: [draft], summary: ""})
  end

  step "the user submits the review", context do
    submit(context, "comment", context.summary, context.line_comments)
  end

  # GitLab draws a range from its ends' line codes, `<SHA-1 of the file>_<old>_<new>`, an
  # added line's old counter being where the diff has got to.
  step "GitLab shows the comment on lines {int} to {int}", %{args: [first, last]} = context do
    assert {:ok, _} = context.reply
    assert [%{position: %{"line_range" => range} = position}] = FakeGitLab.state().notes
    file = :crypto.hash(:sha, "src/cart.ts") |> Base.encode16(case: :lower)
    assert FakeGitLab.hunks() =~ "@@ -10,4 +10,6 @@"

    assert %{"new_line" => ^last, "old_line" => 13} = position

    assert range == %{
             "start" => %{
               "line_code" => "#{file}_12_#{first}",
               "type" => "new",
               "new_line" => first
             },
             "end" => %{
               "line_code" => "#{file}_13_#{last}",
               "type" => nil,
               "old_line" => 13,
               "new_line" => last
             }
           }

    context
  end

  # --- its threads ------------------------------------------------------------------------

  step "a GitLab merge request has a thread on a line that a later push changed", context do
    context
    |> merge_request(%{"diff_refs" => @refs})
    |> discussions([
      thread("T1", 1, %{"new_line" => 12}),
      thread("T2", 2, %{"new_line" => 20, "head_sha" => "head-1"})
    ])
  end

  step "a thread whose position matches the latest diff is current", context do
    assert %{"isOutdated" => false, "line" => 12} = listed(context, "T1")
    context
  end

  step "the detail of a GitLab merge request cannot be read", context do
    context
    |> merge_request(%{"diff_refs" => @refs})
    |> discussions([
      thread("T1", 1, %{"new_line" => 12}),
      thread("T2", 2, %{"new_line" => 20, "head_sha" => "head-1"})
    ])
    |> refuse_detail()
  end

  step "the user reads its review threads", context do
    read(context)
  end

  step "no thread is listed as outdated", context do
    assert [_, _] = context.activity["reviewThreads"]
    refute Enum.any?(context.activity["reviewThreads"], & &1["isOutdated"])
    context
  end

  step ~r/^a GitLab merge request has an unresolved comment on (?<target>a whole file|an image) of "(?<path>[^"]+)"$/,
       %{args: [target, path]} = context do
    at =
      if target == "an image",
        do: %{"position_type" => "image", "x" => 10, "y" => 20, "width" => 64, "height" => 64},
        else: %{"position_type" => "file"}

    context
    |> merge_request(%{"diff_refs" => @refs})
    |> discussions([thread("T1", 1, Map.merge(at, %{"new_path" => path, "old_path" => path}))])
  end

  step "the user reads the merge request", context do
    read(context)
  end

  step "the comment is listed apart as a conversation on {string} that can be replied to and resolved",
       %{args: [path]} = context do
    assert %{"path" => ^path, "line" => nil, "comments" => [_]} = listed(context, "T1")
    assert [%{"kind" => "review-comment", "path" => ^path}] = context.activity["comments"]
    assert %{"reply" => true, "resolve" => true} = detail(context)["capabilities"]["review"]

    context = call(context, "pullRequests.replyToThread", %{"threadId" => "T1", "body" => "Done"})
    assert {:ok, _} = context.reply
    assert [reply] = World.cli_calls(context, "/discussions/T1/notes --method POST")
    assert JSON.decode!(reply["stdin"]) == %{"body" => "Done"}

    context =
      call(context, "pullRequests.setThreadResolution", %{"threadId" => "T1", "resolved" => true})

    assert {:ok, _} = context.reply
    assert [_] = World.cli_calls(context, "/discussions/T1 --method PUT")
    context
  end

  step "it counts as an unresolved finding", context do
    assert [%{"isResolved" => false, "isOutdated" => false}] = context.activity["reviewThreads"]
    context
  end

  step "merge request {int} has an unresolved thread on no file or line",
       %{args: [7]} = context do
    context
    |> merge_request(%{"diff_refs" => @refs})
    |> discussions([thread("T1", 1, nil), plain("C1", 2)])
    |> Map.put(:thread_id, "T1")
  end

  step "the thread is listed as on the overview", context do
    assert [%{"id" => "T1", "path" => nil, "line" => nil, "isResolved" => false}] =
             context.activity["overviewThreads"]

    # On no file, so a client that reads only those does not meet it there.
    assert context.activity["reviewThreads"] == []
    context
  end

  # Beside a remark that opens no thread, which is no finding.
  step "a GitLab merge request has an unresolved thread started on the merge request itself",
       context do
    [opener] = thread("T1", 1, nil)["notes"]
    reply = Map.merge(opener, %{"id" => 2, "body" => "Will do."})

    context
    |> merge_request(%{"diff_refs" => @refs})
    |> discussions([%{thread("T1", 1, nil) | "notes" => [opener, reply]}, plain("C1", 3)])
  end

  # The MC's part: a client hands over what the conversation says is a review's remark.
  step "the user chooses to fix the findings of its review", context do
    read(context)
  end

  step "that thread is among the findings handed over", context do
    assert [%{"id" => "T1", "isResolved" => false}] = context.activity["overviewThreads"]
    assert "Remark 1." in findings(context)
    context
  end

  step "its replies are not listed as findings of their own", context do
    assert findings(context) == ["Remark 1."]
    # They are still in the thread and in the conversation.
    assert [%{"comments" => [_, %{"body" => "Will do."}]}] = context.activity["overviewThreads"]
    assert "Will do." in Enum.map(context.activity["comments"], & &1["body"])
    context
  end

  @token_bot "project_278964_bot_89f97e2c"

  # Only GitLab's GraphQL says that an account is a bot.
  step "a GitLab merge request has comments by a person and by a project access token bot",
       context do
    by = &Map.put(note(&1), "author", %{"username" => &2, "name" => &2})
    remark = &%{plain("C#{&1}", &1) | "notes" => [by.(&1, &2)]}
    awards = %{"nodes" => [], "pageInfo" => %{"hasNextPage" => false}}

    marked = fn id, name ->
      %{
        "id" => "gid://gitlab/Note/#{id}",
        "author" => %{"username" => name, "bot" => name == @token_bot},
        "awardEmoji" => awards
      }
    end

    context
    |> merge_request(%{})
    |> discussions([remark.(1, "abbot"), remark.(2, @token_bot)])
    |> World.cli_rules(
      graphql("author { username bot }", %{
        "awardEmoji" => awards,
        "notes" => %{
          "nodes" => [marked.(1, "abbot"), marked.(2, @token_bot)],
          "pageInfo" => %{"hasNextPage" => false}
        }
      })
    )
  end

  # A client's filter, which leaves out whoever the MC says is a bot.
  step "bot comments are hidden", context do
    Map.put(context, :hidden?, &(&1["author"]["isBot"] == true))
  end

  step "the user opens the merge request", context do
    read(context)
  end

  step "only the person's comment is listed", context do
    assert [_, _] = context.activity["comments"]
    assert [%{"body" => "Remark 1."}] = Enum.reject(context.activity["comments"], context.hidden?)
    context
  end

  step "a person whose name ends in \"bot\" is not taken for a bot", context do
    assert [person] =
             for(%{"author" => %{"login" => "abbot"} = a} <- context.activity["comments"], do: a)

    refute Map.has_key?(person, "isBot")
    context
  end

  # --- reading it -------------------------------------------------------------------------

  step "GitLab merge request {int} adds {int} lines and removes {int} across {int} files",
       %{args: [number, added, removed, 3]} = context do
    files = [
      file("src/cart.ts", hunk(3, 8)),
      file("src/tax.ts", hunk(1, 2)),
      # GitLab withholds a large file's hunks, and says its counts elsewhere.
      Map.merge(file("src/rates.json", ""), %{"too_large" => true})
    ]

    counts = [{"src/cart.ts", 8, 3}, {"src/tax.ts", 2, 1}, {"src/rates.json", 2, 0}]

    assert {added, removed} ==
             {Enum.sum_by(counts, &elem(&1, 1)), Enum.sum_by(counts, &elem(&1, 2))}

    context
    |> merge_request(%{"iid" => number, "changes_count" => "3"})
    |> World.cli_rules([
      graphql("diffStats { path", %{
        "diffStats" =>
          for(
            {path, plus, minus} <- counts,
            do: %{"path" => path, "additions" => plus, "deletions" => minus}
          )
      }),
      graphql("diffStatsSummary", %{
        "diffStatsSummary" => %{"additions" => added, "deletions" => removed}
      }),
      %{
        "cmd" => "glab",
        "args" => ["/merge_requests/#{number}/diffs?", "&page=1"],
        "stdout" => files
      }
    ])
    |> Map.put(:file_counts, Map.new(counts, fn {path, plus, minus} -> {path, {plus, minus}} end))
  end

  step "the user opens merge request {int}", %{args: [number]} = context do
    assert number == context.pr_number
    Map.put(context, :detail, detail(context))
  end

  step "it shows {int} added and {int} removed lines", %{args: [added, removed]} = context do
    assert %{"additions" => ^added, "deletions" => ^removed, "changedFiles" => 3} = context.detail
    context
  end

  step "each of the {int} files shows its own added and removed lines",
       %{args: [count]} = context do
    {200, code} = World.http_post(context, "/api/pull-requests/diff", Shared.pr_ref(context))

    in_patch =
      for section <- String.split(code["patch"], ~r/^diff --git /m, trim: true),
          [_, path] = Regex.run(~r/^a\/(\S+)/, section),
          section =~ "\n@@ ",
          into: %{} do
        [_header | lines] =
          section |> String.split("\n@@ ", parts: 2) |> List.last() |> String.split("\n")

        {path,
         {Enum.count(lines, &String.starts_with?(&1, "+")),
          Enum.count(lines, &String.starts_with?(&1, "-"))}}
      end

    said =
      for file <- code["omittedFileStats"] || [],
          into: %{},
          do: {file["path"], {file["additions"], file["deletions"]}}

    assert Map.merge(in_patch, said) == context.file_counts
    assert map_size(context.file_counts) == count
    context
  end

  step "a GitLab server older than 15.7", context do
    context
    |> merge_request(%{})
    |> World.cli_rules([
      %{
        "cmd" => "glab",
        "args" => ["/merge_requests/7/changes?access_raw_diffs=true"],
        "stdout" => %{
          "iid" => 7,
          "changes" => [file("src/cart.ts", hunk(1, 2))],
          "overflow" => false
        }
      },
      %{"cmd" => "glab", "args" => ["/merge_requests/7/diffs"], "exit" => 1, "stderr" => @missing}
    ])
  end

  step "the user opens a merge request's code", context do
    Map.put(context, :code, code(context))
  end

  step "its changes are shown", context do
    assert %{"truncated" => false} = context.code
    refute context.code["nextCursor"]
    assert context.code["patch"] =~ "diff --git a/src/cart.ts b/src/cart.ts\n"
    assert context.code["patch"] =~ hunk(1, 2)
    context
  end

  step "a merge request too large to list in full is shown as partial", context do
    context =
      World.cli_rules(context, %{
        "cmd" => "glab",
        "args" => ["/merge_requests/7/changes?access_raw_diffs=true"],
        "stdout" => %{
          "iid" => 7,
          "changes" => [file("src/cart.ts", hunk(1, 2))],
          "overflow" => true
        }
      })

    HalC2.PullRequests.invalidate(%{})
    code = code(context)
    assert code["patch"] =~ "diff --git a/src/cart.ts b/src/cart.ts\n"
    assert code["truncated"] == true
    refute code["nextCursor"]
    context
  end

  step "a GitLab merge request whose discussion is locked", context do
    context
    |> merge_request(%{})
    |> rows([%{"iid" => 7, "state" => "locked", "discussion_locked" => true}])
  end

  step "the user lists it", context do
    Map.put(context, :entries, entries(context))
  end

  step "it is listed as open", context do
    assert [%{"number" => 7, "state" => "open"}] = context.entries
    context
  end

  step "a GitLab merge request approved by {string} on which {string} requested changes",
       %{args: [approver, other]} = context do
    context
    |> merge_request(%{})
    |> rows([%{"iid" => 7, "state" => "opened"}])
    |> World.cli_rules(%{
      "cmd" => "glab",
      "args" => ["api graphql", "mergeRequests(iids"],
      "stdout" =>
        in_project(%{
          "mergeRequests" => %{
            "nodes" => [
              %{
                "iid" => "7",
                "approved" => true,
                "approvalsRequired" => 0,
                "approvalsLeft" => 0,
                "approvedBy" => %{"nodes" => [%{"username" => approver}]},
                "reviewers" => %{
                  "nodes" => [
                    %{
                      "username" => approver,
                      "mergeRequestInteraction" => %{"reviewState" => "APPROVED"}
                    },
                    %{
                      "username" => other,
                      "mergeRequestInteraction" => %{"reviewState" => "REQUESTED_CHANGES"}
                    }
                  ]
                }
              }
            ]
          }
        })
    })
  end

  step "the user reads its review state", context do
    Map.put(context, :decision, decision(context))
  end

  step "it is \"changes requested\"", context do
    assert context.decision == "changes-requested"
    context
  end

  @checks %{
    "it can be merged" => %{"merge_status" => "can_be_merged"},
    "it cannot be merged" => %{"merge_status" => "cannot_be_merged"},
    "it has conflicts, even if it can be merged" => %{
      "merge_status" => "can_be_merged",
      "has_conflicts" => true
    },
    "it has not been checked yet" => %{"merge_status" => "unchecked"},
    "it is being checked" => %{"merge_status" => "checking"}
  }

  step ~r/^a GitLab pull request whose host says (?<answer>.+)$/, %{args: [answer]} = context do
    merge_request(context, Map.fetch!(@checks, answer))
  end

  step "the user opens it", context do
    Map.put(context, :detail, detail(context))
  end

  step "its mergeability is {string}", %{args: [mergeability]} = context do
    assert context.detail["mergeability"] == mergeability
    context
  end

  # A self-hosted GitLab, whose web address carries a port its SSH remote does not: every
  # link the MC reports has to come from what that server itself says, not from gitlab.com
  # and not from the remote.
  step "a merge request on the GitLab at {string}", %{args: [origin]} = context do
    web = "#{origin}/#{@repository}/-/merge_requests/7"
    context = World.create_project(context, @repository)
    root = World.project(context, @repository).root
    World.git!(root, ["remote", "add", "origin", "#{origin}/#{@repository}.git"])

    context
    # The project is this step's own, so `merge_request/2` only brings the fake `glab`.
    |> Map.merge(%{pr_repository: @repository, pr_number: 7, gitlab_web: web, gitlab_tools: []})
    |> merge_request(%{"web_url" => web, "author" => person("mona", "Mona", origin)})
    |> World.cli_rules(bot_notes([{11, "mona", false}, {12, "pipeline-bot", true}]))
    |> discussions([
      remark(11, person("mona", "Mona", origin)),
      remark(12, person("pipeline-bot", "Pipeline", origin))
    ])
  end

  step "the user reads it", context do
    read(context)
  end

  step "each author's name, a bot's included links to their profile on {string}",
       %{args: [origin]} = context do
    assert context.activity["author"]["url"] == "#{origin}/mona"

    assert [{"mona", nil}, {"pipeline-bot", true}] =
             for(
               comment <- context.activity["comments"],
               do: {comment["author"]["login"], comment["author"]["isBot"]}
             )

    assert ["#{origin}/mona", "#{origin}/pipeline-bot"] ==
             for(comment <- context.activity["comments"], do: comment["author"]["url"])

    context
  end

  step "each comment's time links to that comment on the merge request's own page", context do
    web = context.gitlab_web

    assert ["#{web}#note_11", "#{web}#note_12"] ==
             for(comment <- context.activity["comments"], do: comment["url"])

    context
  end

  # --- watching it ------------------------------------------------------------------------

  step "the user is watching a GitLab merge request", context do
    Mc.ensure({HalC2.PullRequests.Sync, interval: nil})

    context =
      context
      |> merge_request(%{"sha" => "head-1"})
      |> World.named_thread("t1", @repository)

    context =
      World.command(context, %{
        "type" => "thread.pull-request.link",
        "threadId" => World.thread_id(context, "t1"),
        "host" => "gitlab.com",
        "repository" => @repository,
        "number" => 7,
        "url" => "#{@web}/7",
        "source" => "manual"
      })

    assert {:ok, _} = context.reply
    sweep(context)
    assert watched(context)["headSha"] == "head-1"
    context
  end

  step "a new commit is pushed to its source branch", context do
    context = merge_request(context, %{"sha" => "head-2"})
    sweep(context)
    context
  end

  step "the watch reports that the merge request's head moved", context do
    assert watched(context)["headSha"] == "head-2"
    context
  end

  # The second sweep takes the read the first one asked for.
  defp sweep(context) do
    flush(context)
    HalC2.PullRequests.Sync.request(%{"repository" => @repository, "number" => 7})
    :ok = HalC2.PullRequests.Sync.sweep()
    :ok = HalC2.PullRequests.Sync.sweep()
    flush(context)
  end

  defp flush(context) do
    :ok = HalC2.Streams.flush_shell(World.thread_id(context, "t1"))
    :ok = GenServer.call(HalC2.Shell, :sync)
  end

  defp watched(context) do
    assert [link] = HalC2.Projection.PullRequests.of(World.thread(context, "t1"))
    link["snapshot"]
  end

  # --- reactions --------------------------------------------------------------------------

  step "the user's heart on a comment of a GitLab merge request was already removed elsewhere",
       context do
    context
    |> merge_request(%{})
    |> discussions([plain("d1", 12)])
    |> awards(12, [[]])
    |> World.cli_rules(given_awards(12, []))
  end

  step "the user takes the heart back", context do
    take_heart_back(context)
  end

  step "nothing fails", context do
    assert {:ok, _} = context.reply
    context
  end

  step "the comment shows no heart from the user", context do
    context = read(context)
    assert [%{"body" => "Remark 12.", "reactions" => []}] = context.activity["comments"]
    # There was no award of the viewer's left on the host, so none was deleted.
    assert World.cli_calls(context, "--method DELETE") == []
    context
  end

  step "a GitLab merge request or note has more than one page of award emojis and the viewer's reaction is on a later page",
       context do
    others = for id <- 1..100, do: award(id, "heart", "bo")
    own = [award(900, "thumbsup", "tanuki"), award(901, "heart", "tanuki")]

    context
    |> merge_request(%{})
    |> discussions([plain("d1", 12)])
    |> awards(12, [others, own])
    |> World.cli_rules(%{
      "cmd" => "glab",
      "args" => ["/notes/12/award_emoji/901", "--method", "DELETE"],
      "stdout" => ""
    })
  end

  step "the user removes that reaction", context do
    take_heart_back(context)
  end

  step "the MC pages through the award list until it locates and deletes the viewer's award",
       context do
    assert {:ok, _} = context.reply

    assert ["page=1", "page=2"] =
             for(
               call <- World.cli_calls(context, "/notes/12/award_emoji?per_page=100"),
               [_, page] = Regex.run(~r/&(page=\d+)/, Enum.join(call["args"], " ")),
               do: page
             )

    assert [%{"args" => deleted}] = World.cli_calls(context, "--method DELETE")
    assert Enum.join(deleted, " ") =~ "/notes/12/award_emoji/901"
    context
  end

  step "a GitLab merge request with one comment", context do
    context
    |> merge_request(%{})
    |> discussions([plain("d1", 12)])
    |> World.cli_rules([
      %{
        "cmd" => "glab",
        "args" => ["/merge_requests/7/notes/12/award_emoji", "--method", "POST"],
        "stdout" => %{"id" => 901, "name" => "heart"}
      },
      %{
        "cmd" => "glab",
        "args" => ["/merge_requests/7/award_emoji", "--method", "POST"],
        "stdout" => %{"id" => 902, "name" => "heart"}
      }
    ])
  end

  step "the user gives that comment a heart", context do
    give_heart(context, "12")
  end

  step "the user gives the merge request a heart", context do
    give_heart(context, nil)
  end

  step "GitLab is asked to award {string} on that note", %{args: [name]} = context do
    awarded(context, name, "/merge_requests/7/notes/12/award_emoji")
  end

  step "GitLab is asked to award {string} on the merge request", %{args: [name]} = context do
    awarded(context, name, "/merge_requests/7/award_emoji")
  end

  step "the user's heart on a comment of a GitLab merge request is deleted between the read and the delete",
       context do
    context
    |> merge_request(%{})
    |> discussions([plain("d1", 12)])
    |> awards(12, [[award(901, "heart", "tanuki")]])
    # The award is listed, and gone from the host by the time the MC deletes it by id.
    |> World.cli_rules(%{
      "cmd" => "glab",
      "args" => ["/notes/12/award_emoji/901", "--method", "DELETE"],
      "exit" => 1,
      "stderr" => @missing
    })
    |> World.cli_rules(given_awards(12, []))
  end

  step "the MC asked GitLab to delete that award", context do
    assert [%{"args" => deleted}] = World.cli_calls(context, "--method DELETE")
    assert Enum.join(deleted, " ") =~ "/notes/12/award_emoji/901"
    context
  end

  step "a GitLab note has more award emojis than the MC reads and the viewer's is past them",
       context do
    others = for id <- 1..100, do: award(id, "heart", "bo")

    context
    |> merge_request(%{})
    |> discussions([plain("d1", 12)])
    # Ten full pages, the bound `pages/2` stops at, and the viewer's award on none of them.
    |> awards(12, List.duplicate(others, 10))
  end

  step "taking it back fails with {string}", %{args: [reason]} = context do
    assert {:error, _, _} = context.reply
    assert told(context) =~ reason
    context
  end

  step "no award is deleted", context do
    assert World.cli_calls(context, "--method DELETE") == []
    context
  end

  # --- the merge request ------------------------------------------------------------------

  # A project on gitlab.com with merge request 7, or `number`, on a GitLab that keeps what
  # it is sent.
  defp keeping(context, opts \\ []) do
    {number, opts} = Keyword.pop(opts, :number, 7)
    context = project(context, number)
    ExUnit.Callbacks.start_supervised!({FakeGitLab, opts})
    World.put_app_env(:glab_command, FakeGitLab.write_cli(Mc.tmp_dir(context.mc, "gitlab")))
    context
  end

  # The same merge request as the fake `glab` answers it: `fields` beside what every one
  # has, and no server version, line counts, pipeline, discussions or commits until a
  # step gives them.
  defp merge_request(context, fields) do
    number = fields["iid"] || 7
    context = if context[:gitlab_tools], do: context, else: project(context, number)

    mr =
      Map.merge(
        %{
          "iid" => number,
          "title" => "Cart totals",
          "description" => "Totals the cart.",
          "web_url" => "#{@web}/#{number}",
          "state" => "opened",
          "sha" => "head-2",
          "author" => %{"username" => "mona", "name" => "Mona"},
          "source_branch" => "feature/cart",
          "target_branch" => "main",
          "created_at" => "2026-12-01T00:00:00Z",
          "updated_at" => "2026-12-02T00:00:00Z"
        },
        fields
      )

    context
    |> World.fake_cli(["glab"] -- (context[:gitlab_tools] || []))
    |> Map.put(:gitlab_tools, ["glab"])
    |> World.cli_rules([
      %{"cmd" => "glab", "args" => ["api user"], "stdout" => %{"username" => "tanuki"}},
      %{"cmd" => "glab", "args" => ["--method P"], "stdout" => %{"id" => 900}},
      %{"cmd" => "glab", "args" => ["/merge_requests/#{number}/commits"], "stdout" => []},
      %{"cmd" => "glab", "args" => ["/merge_requests/#{number}/discussions"], "stdout" => []},
      %{"cmd" => "glab", "args" => ["api projects/", "/merge_requests/#{number}"], "stdout" => mr}
    ])
  end

  defp project(context, number) do
    context = World.create_project(context, @repository)
    root = World.project(context, @repository).root
    World.git!(root, ["remote", "add", "origin", "git@gitlab.com:#{@repository}.git"])
    Map.merge(context, %{pr_repository: @repository, pr_number: number})
  end

  defp discussions(context, threads) do
    World.cli_rules(context, %{
      "cmd" => "glab",
      "args" => ["/merge_requests/7/discussions?"],
      "stdout" => threads
    })
  end

  # Only the merge request's own read: the reads below its path have rules of their own.
  defp refuse_detail(context) do
    rules =
      for rule <- context.cli.rules |> File.read!() |> JSON.decode!() do
        if rule["args"] == ["api projects/", "/merge_requests/7"],
          do: rule |> Map.delete("stdout") |> Map.merge(%{"exit" => 1, "stderr" => "HTTP 502\n"}),
          else: rule
      end

    File.write!(context.cli.rules, JSON.encode!(rules))
    context
  end

  # A discussion that can be resolved, at `position` of the diff `@refs` name, or on the
  # merge request itself (nil).
  defp thread(id, note, position) do
    position =
      position &&
        Map.merge(
          Map.merge(@refs, %{
            "position_type" => "text",
            "new_path" => "src/cart.ts",
            "old_path" => "src/cart.ts",
            "new_line" => nil,
            "old_line" => nil
          }),
          position
        )

    %{
      "id" => id,
      "individual_note" => false,
      "notes" => [
        note |> note() |> Map.merge(%{"position" => position, "resolvable" => true})
      ]
    }
  end

  defp plain(id, note), do: %{"id" => id, "individual_note" => true, "notes" => [note(note)]}

  defp note(id),
    do: %{
      "id" => id,
      "body" => "Remark #{id}.",
      "author" => %{"username" => "mona", "name" => "Mona"},
      "created_at" => "2026-12-01T00:0#{id}:00Z",
      "system" => false,
      "resolvable" => false,
      "resolved" => false
    }

  defp rows(context, rows) do
    rows =
      for row <- rows do
        Map.merge(
          %{
            "title" => "Cart totals",
            "web_url" => "#{@web}/#{row["iid"]}",
            "source_branch" => "feature/cart",
            "target_branch" => "main",
            "author" => %{"username" => "mona"},
            "created_at" => "2026-12-01T00:00:00Z",
            "updated_at" => "2026-12-02T00:00:00Z"
          },
          row
        )
      end

    World.cli_rules(context, %{
      "cmd" => "glab",
      "args" => ["api projects/", "/merge_requests?"],
      "stdout" => rows
    })
  end

  defp graphql(asked, merge_request),
    do: %{
      "cmd" => "glab",
      "args" => ["api graphql", asked],
      "stdout" => in_project(%{"mergeRequest" => merge_request})
    }

  defp in_project(answer),
    do: %{"data" => %{"metadata" => %{"version" => "18.9.0-ee"}, "project" => answer}}

  defp file(path, diff),
    do: %{
      "old_path" => path,
      "new_path" => path,
      "a_mode" => "100644",
      "b_mode" => "100644",
      "new_file" => false,
      "renamed_file" => false,
      "deleted_file" => false,
      "diff" => diff
    }

  # A hunk that takes `removed` lines out and puts `added` in.
  defp hunk(removed, added) do
    lines = List.duplicate("-old\n", removed) ++ List.duplicate("+new\n", added)
    "@@ -1,#{removed} +1,#{added} @@\n" <> Enum.join(lines)
  end

  # An account as GitLab's REST API gives one: `web_url` is its page on that server.
  defp person(login, name, origin),
    do: %{"username" => login, "name" => name, "web_url" => "#{origin}/#{login}"}

  # A discussion of one note, written by `author`.
  defp remark(id, author),
    do: %{
      "id" => "d#{id}",
      "individual_note" => true,
      "notes" => [%{note(id) | "author" => author}]
    }

  # What a conversation read is told of the notes: `{id, login, bot?}` each.
  defp bot_notes(notes) do
    whole = %{"pageInfo" => %{"hasNextPage" => false}, "nodes" => []}

    %{
      "cmd" => "glab",
      "args" => ["api graphql", "awardEmoji"],
      "stdout" => %{
        "data" => %{
          "currentUser" => %{"username" => "tanuki"},
          "project" => %{
            "mergeRequest" => %{
              "awardEmoji" => whole,
              "notes" => %{
                "nodes" =>
                  for {id, login, bot?} <- notes do
                    %{
                      "id" => "gid://gitlab/DiffNote/#{id}",
                      "author" => %{"username" => login, "bot" => bot?},
                      "awardEmoji" => whole
                    }
                  end,
                "pageInfo" => %{"hasNextPage" => false, "endCursor" => nil}
              }
            }
          }
        }
      }
    }
  end

  # --- what the user does and reads -------------------------------------------------------

  # The award list of note `id` as GitLab answers each page of it, a page per element.
  defp awards(context, id, pages) do
    World.cli_rules(
      context,
      for {rows, page} <- Enum.with_index(pages, 1) do
        %{
          "cmd" => "glab",
          "args" => ["/notes/#{id}/award_emoji?per_page=100&page=#{page}"],
          "stdout" => rows
        }
      end
    )
  end

  defp award(id, name, by), do: %{"id" => id, "name" => name, "user" => %{"username" => by}}

  # What a conversation read is told of the awards on note `id`: `names` are the viewer's.
  defp given_awards(id, names) do
    whole = %{"pageInfo" => %{"hasNextPage" => false}}
    mine = for name <- names, do: %{"name" => name, "user" => %{"username" => "tanuki"}}

    %{
      "cmd" => "glab",
      "args" => ["api graphql", "awardEmoji"],
      "stdout" => %{
        "data" => %{
          "currentUser" => %{"username" => "tanuki"},
          "project" => %{
            "mergeRequest" => %{
              "awardEmoji" => Map.put(whole, "nodes", []),
              "notes" => %{
                "nodes" => [
                  %{
                    "id" => "gid://gitlab/DiffNote/#{id}",
                    "author" => %{"username" => "mona", "bot" => false},
                    "awardEmoji" => Map.put(whole, "nodes", mine)
                  }
                ],
                "pageInfo" => %{"hasNextPage" => false, "endCursor" => nil}
              }
            }
          }
        }
      }
    }
  end

  defp give_heart(context, subject) do
    call(context, "pullRequests.setReaction", %{
      "subjectId" => subject,
      "content" => "heart",
      "reacted" => true
    })
  end

  # The one POST the MC made for an award: the path it went to, and GitLab's own name for
  # the emoji on its stdin, which is all the body carries.
  defp awarded(context, name, path) do
    assert {:ok, _} = context.reply
    assert [call] = World.cli_calls(context, "--method POST")
    assert Enum.at(call["args"], 1) == "projects/acme%2Fshop#{path}"
    assert JSON.decode!(call["stdin"]) == %{"name" => name}
    context
  end

  defp take_heart_back(context) do
    call(context, "pullRequests.setReaction", %{
      "subjectId" => "12",
      "content" => "heart",
      "reacted" => false
    })
  end

  defp written(context, summary),
    do: Map.merge(context, %{line_comments: Enum.map([11, 12, 14], &remark/1), summary: summary})

  defp remark(line),
    do: %{
      "path" => "src/cart.ts",
      "body" => "Remark on line #{line}.",
      "position" => %{"kind" => "added", "newLine" => line}
    }

  defp remarks(context), do: Enum.map(context.line_comments, & &1["body"])

  defp submit(context, verdict, body, comments),
    do:
      call(context, "pullRequests.submitReview", %{
        "verdict" => verdict,
        "body" => body,
        "comments" => comments
      })

  defp call(context, method, payload) do
    {reply, context} = World.call(context, method, Map.merge(Shared.pr_ref(context), payload))
    Map.put(context, :reply, reply)
  end

  defp told(%{reply: {:error, _, detail}}), do: inspect(detail, printable_limit: :infinity)

  defp read(context) do
    context = call(context, "pullRequests.activity", %{})
    assert {:ok, activity} = context.reply
    Map.put(context, :activity, activity)
  end

  defp findings(context),
    do: for(%{"kind" => "review-comment"} = c <- context.activity["comments"], do: c["body"])

  defp listed(context, id), do: Enum.find(context.activity["reviewThreads"], &(&1["id"] == id))

  defp detail(context), do: Shared.pr_detail!(context)

  defp code(context) do
    {200, code} = World.http_post(context, "/api/pull-requests/diff", Shared.pr_ref(context))
    code
  end

  defp entries(context) do
    {reply, _} =
      World.call(context, "pullRequests.list", %{
        "projectId" => World.project(context, @repository).id
      })

    assert {:ok, %{"entries" => entries}} = reply
    entries
  end

  defp decision(context) do
    assert [%{"number" => 7} = entry] = entries(context)
    entry["reviewDecision"]
  end

  defp decision_named("Changes requested"), do: "changes-requested"
end
