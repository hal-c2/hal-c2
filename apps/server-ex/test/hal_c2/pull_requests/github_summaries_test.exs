defmodule HalC2.PullRequests.GitHubSummariesTest do
  @moduledoc """
  `HalC2.PullRequests.GitHub.summaries/2` against the fake `gh`: the merge-queue
  fields ride the batched read, and a host whose schema has no merge queue (an
  older GitHub Enterprise) is read again without them instead of losing every
  summary on it; a read that fails is an error for each pull request it asked about,
  not an absent summary (#2582).
  """

  use ExUnit.Case, async: false

  alias HalC2.PullRequests.GitHub

  @moduletag :tmp_dir
  @fake_gh Path.expand("../../support/fake_gh.py", __DIR__)

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:hal_c2, :gh_command)
    Application.put_env(:hal_c2, :gh_command, @fake_gh)
    System.put_env("FAKE_GH_RULES", Path.join(dir, "rules.json"))
    System.put_env("FAKE_GH_LOG", Path.join(dir, "gh.log"))
    File.write!(Path.join(dir, "gh.log"), "")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :gh_command, previous),
        else: Application.delete_env(:hal_c2, :gh_command)

      System.delete_env("FAKE_GH_RULES")
      System.delete_env("FAKE_GH_LOG")
    end)

    %{dir: dir}
  end

  defp pr_node(extra \\ %{}) do
    Map.merge(
      %{
        "number" => 12,
        "title" => "PR 12",
        "url" => "https://ghes.test/acme/app/pull/12",
        "state" => "OPEN",
        "isDraft" => false,
        "mergeable" => "MERGEABLE",
        "headRefName" => "feature/12",
        "baseRefName" => "main",
        "updatedAt" => "2030-01-01T00:00:00Z",
        "mergedAt" => nil,
        "closedAt" => nil,
        "author" => %{"__typename" => "User", "login" => "monalisa"},
        "commits" => %{"nodes" => []},
        "comments" => %{"nodes" => []},
        "reviews" => %{"nodes" => []}
      },
      extra
    )
  end

  defp serve(dir, rules), do: File.write!(Path.join(dir, "rules.json"), JSON.encode!(rules))

  defp asked_with_queue(dir) do
    dir
    |> Path.join("gh.log")
    |> File.read!()
    |> String.split("mergeQueueEntry")
    |> length()
    |> Kernel.-(1)
  end

  test "the summary carries the queue entry and the latest removal", %{dir: dir} do
    host = "ghes-queue-#{System.unique_integer([:positive])}.test"

    serve(dir, [
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestSummaries"],
        "viewer" => "monalisa",
        "summaries" => %{
          "acme/app#12" =>
            pr_node(%{
              "mergeQueueEntry" => %{"state" => "AWAITING_CHECKS", "position" => 2},
              "mergeQueueRemoval" => %{
                "nodes" => [%{"createdAt" => "2030-01-01T00:00:10Z", "reason" => "failed_checks"}]
              }
            })
        }
      }
    ])

    ctx = %{cwd: dir, host: host}
    assert %{{"acme/app", 12} => summary} = GitHub.summaries(ctx, [{"acme/app", 12}])
    assert summary["mergeQueue"] == %{"state" => "awaiting-checks", "position" => 2}

    assert summary["mergeQueueRemoval"] == %{
             "at" => "2030-01-01T00:00:10Z",
             "reason" => "failed_checks"
           }
  end

  test "the summary names the checks that failed, from the same read", %{dir: dir} do
    host = "ghes-checks-#{System.unique_integer([:positive])}.test"

    serve(dir, [
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestSummaries"],
        "viewer" => "monalisa",
        "summaries" => %{
          "acme/app#12" =>
            pr_node(%{
              "commits" => %{
                "nodes" => [
                  %{
                    "commit" => %{
                      "statusCheckRollup" => %{
                        "state" => "FAILURE",
                        "contexts" => %{
                          "nodes" => [
                            %{
                              "__typename" => "CheckRun",
                              "name" => "ci/test",
                              "status" => "COMPLETED",
                              "conclusion" => "FAILURE",
                              "startedAt" => "2030-01-01T00:00:00Z",
                              "completedAt" => "2030-01-01T00:01:00Z",
                              "detailsUrl" => "https://ghes.test/acme/app/actions/runs/42",
                              "checkSuite" => %{"workflowRun" => nil}
                            },
                            %{
                              "__typename" => "CheckRun",
                              "name" => "ci/lint",
                              "status" => "COMPLETED",
                              "conclusion" => "SUCCESS",
                              "startedAt" => "2030-01-01T00:00:00Z",
                              "completedAt" => "2030-01-01T00:01:00Z",
                              "detailsUrl" => "https://ghes.test/acme/app/actions/runs/43",
                              "checkSuite" => %{"workflowRun" => nil}
                            }
                          ]
                        }
                      }
                    }
                  }
                ]
              }
            })
        }
      }
    ])

    ctx = %{cwd: dir, host: host}
    assert %{{"acme/app", 12} => summary} = GitHub.summaries(ctx, [{"acme/app", 12}])
    assert summary["checksState"] == "failing"

    assert summary["failedChecks"] == [
             %{"name" => "ci/test", "url" => "https://ghes.test/acme/app/actions/runs/42"}
           ]
  end

  # What a summary says of its checks when the head's rollup is `state` over `runs`, each
  # `{status, conclusion}`.
  # `suites` are its commit's check suites, each `{app, status, conclusion}` or `:refused`,
  # or `:unread`.
  defp checks_summary(dir, state, runs, suites \\ []) do
    host = "ghes-running-#{System.unique_integer([:positive])}.test"

    contexts =
      for {{status, conclusion}, index} <- Enum.with_index(runs) do
        %{
          "__typename" => "CheckRun",
          "name" => "ci/#{index}",
          "status" => status,
          "conclusion" => conclusion,
          "startedAt" => "2030-01-01T00:00:00Z",
          "completedAt" => if(conclusion, do: "2030-01-01T00:01:00Z"),
          "detailsUrl" => "https://ghes.test/acme/app/actions/runs/#{index}",
          "checkSuite" => %{"workflowRun" => nil}
        }
      end

    rollup = %{"state" => state, "contexts" => %{"nodes" => contexts}}

    {suites, errors} =
      if suites == :unread,
        do:
          {nil,
           [
             %{
               "type" => "INTERNAL",
               "message" => "Something went wrong while executing your query.",
               "path" => ["s0", "pullRequest", "commits", "nodes", 0, "commit", "checkSuites"]
             }
           ]},
        else:
          {%{
             "nodes" =>
               Enum.map(suites, fn
                 :refused ->
                   nil

                 {app, status, conclusion} ->
                   %{"app" => %{"slug" => app}, "status" => status, "conclusion" => conclusion}
               end)
           },
           for {:refused, index} <- Enum.with_index(suites) do
             %{
               "type" => "FORBIDDEN",
               "message" => "Resource not accessible by personal access token",
               "path" =>
                 ["s0", "pullRequest", "commits", "nodes", 0, "commit", "checkSuites"] ++
                   ["nodes", index]
             }
           end}

    commit = %{
      "statusCheckRollup" => if(state, do: rollup),
      "checkSuites" => suites
    }

    node =
      pr_node(%{"headRefOid" => "abc123", "commits" => %{"nodes" => [%{"commit" => commit}]}})

    serve(dir, [
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestSummaries"],
        "viewer" => "monalisa",
        "summaries" => %{"acme/app#12" => node},
        "errors" => errors
      }
    ])

    %{{"acme/app", 12} => summary} =
      GitHub.summaries(%{cwd: dir, host: host}, [{"acme/app", 12}])

    summary
  end

  # Its `checksState` and `checksRunning`.
  defp checks_read(dir, state, runs) do
    summary = checks_summary(dir, state, runs)
    {summary["checksState"], summary["checksRunning"]}
  end

  test "the summary says when a check still runs beside a failed one", %{dir: dir} do
    failed = {"COMPLETED", "FAILURE"}

    assert checks_read(dir, "FAILURE", [failed, {"IN_PROGRESS", nil}]) == {"failing", true}
    assert checks_read(dir, "FAILURE", [failed, {"COMPLETED", "SUCCESS"}]) == {"failing", nil}
  end

  test "a job held for a deployment's approval is not one still running", %{dir: dir} do
    held = {"WAITING", nil}

    assert checks_read(dir, "PENDING", [held, {"COMPLETED", "SUCCESS"}]) == {"pending", false}
    assert checks_read(dir, "PENDING", [held, {"QUEUED", nil}]) == {"pending", nil}
  end

  test "the summary counts the checks that passed, once they all did", %{dir: dir} do
    ok = {"COMPLETED", "SUCCESS"}
    passed = fn state, runs -> dir |> checks_summary(state, runs) |> Map.get("checksPassed") end

    # A skipped job passes nothing.
    assert passed.("SUCCESS", [ok, ok, {"COMPLETED", "SKIPPED"}]) == 2
    assert passed.("PENDING", [ok, {"IN_PROGRESS", nil}]) == nil
    assert passed.("FAILURE", [ok, {"COMPLETED", "FAILURE"}]) == nil
    # A read stops at a hundred checks, so from there on the count is not known.
    assert passed.("SUCCESS", List.duplicate(ok, 100)) == nil
  end

  # Upstream #34624: a workflow run still queued has no jobs, so the rollup leaves it out.
  test "a workflow run that made no check yet keeps the checks pending", %{dir: dir} do
    ok = [{"COMPLETED", "SUCCESS"}]
    read = fn state, runs, suites -> checks_summary(dir, state, runs, suites) end
    queued = [{"github-actions", "QUEUED", nil}]

    assert %{"checksState" => "pending"} = summary = read.("SUCCESS", ok, queued)
    refute Map.has_key?(summary, "checksPassed")
    refute Map.has_key?(summary, "checksAwaitingApproval")
    assert %{"checksState" => "pending"} = read.(nil, [], queued)
    assert %{"checksState" => "failing"} = read.("FAILURE", [{"COMPLETED", "FAILURE"}], queued)

    # GitHub makes every app a suite, which stays queued when the app has nothing to say.
    for suites <- [
          [{"other-app", "QUEUED", nil}],
          [{"github-actions", "COMPLETED", "SUCCESS"}],
          []
        ] do
      assert %{"checksState" => "passing", "checksPassed" => 1} = read.("SUCCESS", ok, suites)
    end
  end

  # Upstream #24599.
  test "workflows held for a maintainer's approval are named by their head", %{dir: dir} do
    held = [{"github-actions", "COMPLETED", "ACTION_REQUIRED"}]

    for {state, runs} <- [{nil, []}, {"SUCCESS", [{"COMPLETED", "SUCCESS"}]}] do
      assert %{"checksState" => "pending", "checksAwaitingApproval" => "abc123"} =
               checks_summary(dir, state, runs, held)
    end
  end

  test "checks whose workflow runs could not be read are not known to pass", %{dir: dir} do
    summary = checks_summary(dir, "SUCCESS", [{"COMPLETED", "SUCCESS"}], :unread)
    assert %{"checksState" => nil, "checksSeenHead" => "abc123"} = summary
    refute Map.has_key?(summary, "checksPassed")

    assert %{"checksState" => "failing"} =
             checks_summary(dir, "FAILURE", [{"COMPLETED", "FAILURE"}], :unread)
  end

  test "workflow runs GitHub refuses one by one are not known to have ended", %{dir: dir} do
    ok = [{"COMPLETED", "SUCCESS"}]
    ended = {"github-actions", "COMPLETED", "SUCCESS"}

    assert %{"checksState" => nil, "checksSeenHead" => "abc123"} =
             checks_summary(dir, "SUCCESS", ok, [ended, :refused])

    # One it does show still counts.
    held = {"github-actions", "COMPLETED", "ACTION_REQUIRED"}

    assert %{"checksState" => "pending", "checksAwaitingApproval" => "abc123"} =
             checks_summary(dir, "SUCCESS", ok, [:refused, held])
  end

  test "a host with no merge queue in its schema is read again without the queue fields",
       %{dir: dir} do
    host = "ghes-old-#{System.unique_integer([:positive])}.test"

    serve(dir, [
      %{
        "args" => ["api graphql"],
        "stdin" => ["mergeQueueEntry"],
        "stderr" => "gh: Field 'mergeQueueEntry' doesn't exist on type 'PullRequest'\n",
        "exit" => 1
      },
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestSummaries"],
        "viewer" => "monalisa",
        "summaries" => %{"acme/app#12" => pr_node()}
      }
    ])

    ctx = %{cwd: dir, host: host}
    assert %{{"acme/app", 12} => summary} = GitHub.summaries(ctx, [{"acme/app", 12}])
    assert summary["state"] == "open"
    assert summary["mergeQueue"] == nil
    assert summary["mergeQueueRemoval"] == nil

    # And the host is not asked for the queue fields again.
    assert %{{"acme/app", 12} => _} = GitHub.summaries(ctx, [{"acme/app", 12}])
    assert asked_with_queue(dir) == 1
  end

  test "a pull request GitHub refuses this account is refused, beside one it answers",
       %{dir: dir} do
    serve(dir, [
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestSummaries"],
        "viewer" => "monalisa",
        "summaries" => %{
          "acme/app#12" => pr_node(),
          "acme/app#13" => pr_node(%{"number" => 13, "accessRefused" => true})
        }
      }
    ])

    ctx = %{cwd: dir, host: "ghes-refused-#{System.unique_integer([:positive])}.test"}

    assert %{
             {"acme/app", 12} => %{"state" => "open"},
             {"acme/app", 13} => {:error, {:forbidden, "Resource not accessible by integration"}}
           } = GitHub.summaries(ctx, [{"acme/app", 12}, {"acme/app", 13}])
  end

  test "a failed read is an error, a pull request GitHub has nothing for is absent",
       %{dir: dir} do
    ctx = %{cwd: dir, host: "ghes-down-#{System.unique_integer([:positive])}.test"}

    serve(dir, [
      %{
        "args" => ["api graphql"],
        "stderr" => "error connecting to api.github.com\n",
        "exit" => 1
      }
    ])

    assert %{{"acme/app", 12} => {:error, _}, {"acme/app", 13} => {:error, _}} =
             GitHub.summaries(ctx, [{"acme/app", 12}, {"Acme/App", 13}])

    serve(dir, [
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestSummaries"],
        "viewer" => "monalisa",
        "summaries" => %{"acme/app#12" => pr_node()}
      }
    ])

    assert %{{"acme/app", 12} => %{"state" => "open"}} =
             found = GitHub.summaries(ctx, [{"acme/app", 12}, {"acme/app", 13}])

    refute Map.has_key?(found, {"acme/app", 13})
  end

  test "one pull request GitHub no longer has leaves the rest of its batch answered",
       %{dir: dir} do
    host = "ghes-gone-#{System.unique_integer([:positive])}.test"
    ctx = %{cwd: dir, host: host}

    serve(dir, [
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestSummaries"],
        "viewer" => "monalisa",
        "summaries" => %{"acme/app#12" => pr_node(), "acme/app#14" => pr_node(%{"number" => 14})},
        "errors" => [
          %{
            "type" => "NOT_FOUND",
            "path" => ["s1", "pullRequest"],
            "message" => "Could not resolve to a PullRequest with the number of 13."
          }
        ],
        "stderr" => "gh: Could not resolve to a PullRequest with the number of 13.\n",
        "exit" => 1
      }
    ])

    found = GitHub.summaries(ctx, [{"acme/app", 12}, {"acme/app", 13}, {"acme/app", 14}])

    assert %{{"acme/app", 12} => %{"state" => "open"}, {"acme/app", 14} => %{"number" => 14}} =
             found

    refute Map.has_key?(found, {"acme/app", 13})
  end

  test "an error that is not a missing pull request fails the batch", %{dir: dir} do
    host = "ghes-forbidden-#{System.unique_integer([:positive])}.test"

    serve(dir, [
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestSummaries"],
        "viewer" => "monalisa",
        "summaries" => %{"acme/app#12" => pr_node()},
        "errors" => [%{"type" => "FORBIDDEN", "message" => "Resource not accessible."}],
        "stderr" => "gh: Resource not accessible.\n",
        "exit" => 1
      }
    ])

    assert %{{"acme/app", 12} => {:error, _}} =
             GitHub.summaries(%{cwd: dir, host: host}, [{"acme/app", 12}])
  end

  # Upstream #33452: GitHub can fail one field of a summary, a pull request's comments,
  # and answer the rest; the checks still count.
  test "a failed read of one pull request's comments leaves its other news, and the batch, standing",
       %{dir: dir} do
    host = "ghes-comments-#{System.unique_integer([:positive])}.test"

    failing =
      pr_node(%{
        "commentsUnreadable" => true,
        "commits" => %{
          "nodes" => [%{"commit" => %{"statusCheckRollup" => %{"state" => "FAILURE"}}}]
        }
      })

    serve(dir, [
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestSummaries"],
        "viewer" => "monalisa",
        "summaries" => %{"acme/app#12" => failing, "acme/app#13" => pr_node(%{"number" => 13})}
      }
    ])

    found = GitHub.summaries(%{cwd: dir, host: host}, [{"acme/app", 12}, {"acme/app", 13}])

    assert %{"state" => "open", "checksState" => "failing"} = unread = found[{"acme/app", 12}]
    refute Enum.any?(~w(activity ownActivity activities ownActivities), &Map.has_key?(unread, &1))
    assert %{"activity" => nil, "activities" => []} = found[{"acme/app", 13}]
  end

  test "a read that keeps failing is warned of once, and again after it succeeded", %{dir: dir} do
    # The log-once table belongs to the rate limit gate.
    start_supervised!(HalC2.GitHub.Limits)
    host = "ghes-unread-#{System.unique_integer([:positive])}.test"
    ctx = %{cwd: dir, host: host}

    rules = fn node ->
      [
        %{
          "args" => ["api graphql"],
          "stdin" => ["PullRequestSummaries"],
          "viewer" => "monalisa",
          "summaries" => %{"acme/app#12" => node}
        }
      ]
    end

    sweep = fn node ->
      serve(dir, rules.(node))

      ExUnit.CaptureLog.capture_log(fn -> GitHub.summaries(ctx, [{"acme/app", 12}]) end)
    end

    first = sweep.(pr_node(%{"commentsUnreadable" => true}))
    assert first =~ "acme/app#12"
    assert first =~ "comments were not read (Something went wrong"

    assert sweep.(pr_node(%{"commentsUnreadable" => true})) == ""
    assert sweep.(pr_node()) == ""
    assert sweep.(pr_node(%{"commentsUnreadable" => true})) =~ "acme/app#12"
  end

  # Review bots write many KB, so the sweep reads no comment or review text; the
  # newest activities' text is read in one batch, and only when it is news.
  describe "the quote of the newest comment and review" do
    defp with_activity(number) do
      pr_node(%{
        "number" => number,
        "comments" => %{
          "nodes" => [
            %{
              "id" => "IC_#{number}",
              "createdAt" => "2030-01-01T00:00:01Z",
              "authorAssociation" => "MEMBER",
              "body" => "Rename this 🙂",
              "author" => %{"__typename" => "User", "login" => "ann"}
            }
          ]
        },
        "reviews" => %{
          "nodes" => [
            %{
              "id" => "PRR_#{number}",
              "state" => "APPROVED",
              "submittedAt" => "2030-01-01T00:00:02Z",
              "authorAssociation" => "MEMBER",
              "body" => "",
              "author" => %{"__typename" => "User", "login" => "bo"}
            }
          ]
        }
      })
    end

    defp serve_bodies(dir, body_rule) do
      prs = %{"acme/app#12" => with_activity(12), "acme/app#13" => with_activity(13)}

      serve(dir, [
        %{
          "args" => ["api graphql"],
          "stdin" => ["PullRequestSummaries"],
          "viewer" => "monalisa",
          "summaries" => prs
        },
        Map.merge(%{"args" => ["api graphql"], "stdin" => ["PullRequestBodies"]}, body_rule.(prs))
      ])
    end

    defp body_reads(dir) do
      dir
      |> Path.join("gh.log")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)
      |> Enum.filter(&(&1["stdin"] =~ "PullRequestBodies"))
      |> Enum.map(&(&1["stdin"] |> JSON.decode!() |> get_in(["variables", "ids"])))
    end

    test "new activity is read in one batch for the chunk, and the comment is quoted",
         %{dir: dir} do
      serve_bodies(dir, &%{"bodies" => &1})
      ctx = %{cwd: dir, host: "ghes-bodies-#{System.unique_integer([:positive])}.test"}

      found =
        GitHub.summaries(ctx, [{"acme/app", 12}, {"acme/app", 13}], %{
          {"acme/app", 12} => [],
          {"acme/app", 13} => []
        })

      assert [ids] = body_reads(dir)
      assert Enum.sort(ids) == ~w(IC_12 IC_13 PRR_12 PRR_13)

      for number <- [12, 13] do
        summary = found[{"acme/app", number}]

        assert [%{"kind" => "comment", "excerpt" => "Rename this 🙂"}, review] =
                 summary["activities"]

        # An approval without words has nothing to quote.
        assert %{"kind" => "review", "author" => "bo"} = review
        assert summary["activity"] == review
        refute Map.has_key?(review, "excerpt")
        refute inspect(summary) =~ "bodyId"
      end
    end

    test "activity the snapshot already holds is not read again", %{dir: dir} do
      serve_bodies(dir, &%{"bodies" => &1})
      ctx = %{cwd: dir, host: "ghes-bodies-#{System.unique_integer([:positive])}.test"}

      known = [
        %{
          "at" => "2030-01-01T00:00:01Z",
          "author" => "ann",
          "kind" => "comment",
          "state" => nil,
          "excerpt" => "Rename this 🙂"
        },
        %{
          "at" => "2030-01-01T00:00:02Z",
          "author" => "bo",
          "kind" => "review",
          "state" => "approved"
        }
      ]

      found = GitHub.summaries(ctx, [{"acme/app", 12}], %{{"acme/app", 12} => known})

      assert body_reads(dir) == []

      assert [%{"excerpt" => "Rename this 🙂"}] =
               Enum.filter(found[{"acme/app", 12}]["activities"], &(&1["kind"] == "comment"))
    end

    test "a failed read leaves the news unquoted, and the summary stands", %{dir: dir} do
      serve_bodies(dir, fn _ -> %{"stderr" => "gh: HTTP 502\n", "exit" => 1} end)
      ctx = %{cwd: dir, host: "ghes-bodies-#{System.unique_integer([:positive])}.test"}

      found = GitHub.summaries(ctx, [{"acme/app", 12}], %{{"acme/app", 12} => []})

      assert [_ids] = body_reads(dir)
      assert %{"state" => "open", "activities" => [_, _] = activities} = found[{"acme/app", 12}]
      refute Enum.any?(activities, &Map.has_key?(&1, "excerpt"))
    end

    test "a caller that asks for no quotes makes no read", %{dir: dir} do
      serve_bodies(dir, &%{"bodies" => &1})
      ctx = %{cwd: dir, host: "ghes-bodies-#{System.unique_integer([:positive])}.test"}

      assert %{{"acme/app", 12} => %{"activities" => [_, _]}} =
               GitHub.summaries(ctx, [{"acme/app", 12}])

      assert body_reads(dir) == []
    end
  end
end
