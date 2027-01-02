defmodule HalC2.CodeReviewFlowTest do
  @moduledoc """
  Tests for the `code-review` plugin's shipped flow (`flows/review.json`) and
  `code-review.review` node type:

  - Lifecycle: enabling registers `code-review.review` and ships
    `plugin:code-review:review` (disabled by default); disabling removes the
    node type and holds the flow (`pluginOff`); user edits, node/flow reset,
    and duplication work as for any shipped plugin flow.
  - End-to-end execution: `trigger.github` (`["opened", "pushed"]`) -> `lock`
    (`code-review:{{repository}}\#{{number}}`) -> `code-review.review` runs a
    trusted PR review and ignores non-PR GitHub issues.
  - Security & domain invariants: untrusted/fork PRs are gated until approved
    for the exact commit/base/merge-base, drafts/ignored authors/oversized PRs
    are skipped, rate limits apply to flow triggers, sandboxing remains the
    default, duplicate runs and closed PRs are handled cleanly, and
    `reviewNewPushes` governs pushes after a review.
  """
  use ExUnit.Case, async: false

  @compile {:no_warn_undefined, HalC2Plugins.CodeReview}

  alias HalC2.{Flows, ScheduledTasks, StreamState, Streams}
  alias HalC2.Flows.{GitHubPoll, NodeTypes, Shipped}
  alias HalC2.Test.Wait

  @moduletag :tmp_dir
  @moduletag capture_log: true

  @id "code-review"
  @flow_id "plugin:code-review:review"
  @node_type "code-review.review"
  @server HalC2Plugins.CodeReview
  @key "acme/api#1"
  @repo "acme/api"
  @joined 1_767_225_600
  @package Path.expand("../../../../plugins/code-review", __DIR__)
  @support Path.expand("../support", __DIR__)
  @git_config ~w(GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_KEY_1
                 GIT_CONFIG_VALUE_1 GIT_CONFIG_KEY_2 GIT_CONFIG_VALUE_2 GIT_CONFIG_PARAMETERS
                 GIT_CONFIG_GLOBAL)

  setup_all do
    Application.put_env(:hal_c2, :plugin_compile_cache, true)

    fixture =
      Path.join(System.tmp_dir!(), "code-review-flow-#{System.unique_integer([:positive])}")

    shas = remote!(fixture)

    on_exit(fn ->
      Application.delete_env(:hal_c2, :plugin_compile_cache)
      File.rm_rf!(fixture)
    end)

    %{fixture: %{dir: fixture, shas: shas}}
  end

  setup %{tmp_dir: dir, fixture: fixture} do
    restore = [
      env(~w(PATH FAKE_GH_RULES FAKE_GH_LOG GIT_SSH_COMMAND FAKE_CODEX_GATE) ++ @git_config),
      app(~w(home gh_command codex_command settings_check_ms flow_github_api flow_github_clock
             flow_github_poll_ms)a)
    ]

    on_exit(fn ->
      File.write(Path.join(dir, "gate/answer"), "")
      Enum.each(restore, & &1.())
    end)

    for copy <- ["remotes", "seed"],
        do: File.cp_r!(Path.join(fixture.dir, copy), Path.join(dir, copy))

    shas = fixture.shas
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    File.ln_s!(Path.join(@support, "fake_gh.py"), Path.join(bin, "gh"))
    ssh = Path.join(dir, "fake-ssh")

    File.write!(ssh, """
    #!/bin/sh
    for last; do :; done
    dir=${0%/*}
    cd "$dir/remotes" && exec sh -c "$last"
    """)

    File.chmod!(ssh, 0o755)
    File.mkdir_p!(Path.join(dir, "gate"))
    System.put_env("PATH", bin <> ":" <> System.get_env("PATH"))
    System.put_env("FAKE_GH_RULES", Path.join(dir, "rules.json"))
    System.put_env("FAKE_GH_LOG", Path.join(dir, "gh.log"))
    System.put_env("GIT_SSH_COMMAND", sh(ssh))

    System.put_env(%{
      "GIT_CONFIG_COUNT" => "1",
      "GIT_CONFIG_KEY_0" => "url.git@github.com:.insteadOf",
      "GIT_CONFIG_VALUE_0" => "https://github.com/"
    })

    System.put_env("FAKE_CODEX_GATE", Path.join(dir, "gate"))
    Application.put_env(:hal_c2, :home, Path.join(dir, "home"))
    Application.put_env(:hal_c2, :gh_command, "gh")

    Application.put_env(:hal_c2, :codex_command, [
      "python3",
      "-u",
      Path.join(@support, "fake_codex.py")
    ])

    Application.put_env(:hal_c2, :settings_check_ms, nil)
    Application.put_env(:hal_c2, :flow_github_poll_ms, 3_600_000)

    {:ok, clock} = Agent.start_link(fn -> @joined end)

    Application.put_env(:hal_c2, :flow_github_clock, fn ->
      DateTime.from_unix!(Agent.get(clock, & &1))
    end)

    {:ok, github} = Agent.start_link(fn -> %{issues: [], pulls: %{}} end)

    Application.put_env(:hal_c2, :flow_github_api, fn repo, endpoint, _etag ->
      if repo["owner"] <> "/" <> repo["name"] != @repo do
        {:ok, []}
      else
        answer_github(Agent.get(github, & &1), endpoint)
      end
    end)

    context = %{dir: dir, shas: shas, github: github, clock: clock}
    rules!(context, head: 1)

    for child <- [
          {HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")},
          HalC2.Settings,
          HalC2.Streams,
          HalC2.Shell,
          HalC2.Orchestration.TurnWatch,
          {Registry, keys: :unique, name: HalC2.Codex.Registry},
          Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Claude.Registry},
            id: :claude_registry
          ),
          Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Acp.Registry},
            id: :acp_registry
          ),
          Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Pi.Registry},
            id: :pi_registry
          ),
          {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
          HalC2.Mcp,
          Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Vcs.Registry},
            id: :vcs_registry
          ),
          {DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one},
          HalC2.PullRequests.Refreshes,
          ScheduledTasks,
          Flows.Supervisor,
          HalC2.ReviewSandbox,
          HalC2.Plugins
        ],
        do: start_supervised!(child)

    root = Path.join(dir, "api")
    git!(dir, ["clone", "-q", Path.join(dir, "remotes/acme/api.git"), root])
    git!(root, ["remote", "set-url", "origin", "git@github.com:acme/api.git"])
    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "api",
        "title" => "api",
        "workspaceRoot" => root
      })

    :ok = HalC2.Streams.flush_shell("api")
    assert_receive {:hal_c2_shell, {:rows, _, [{"api", _}]}}, Wait.ms()
    {:ok, nil} = HalC2.PullRequests.invalidate(%{})

    plugins = Path.join(HalC2.Paths.data_dir(), "plugins")
    File.mkdir_p!(plugins)
    File.cp_r!(@package, Path.join(plugins, @id))
    {:ok, _} = HalC2.Plugins.handle("rescan", %{})
    {:ok, %{"plugins" => listed}} = HalC2.Plugins.handle("list", %{})
    permissions = Enum.find(listed, &(&1["id"] == @id))["permissions"] |> Enum.map(& &1["id"])
    {:ok, _} = HalC2.Plugins.handle("enable", %{"id" => @id, "acceptPermissions" => permissions})

    save_settings!(%{
      "provider" => "codex",
      "model" => "fake/one",
      "prompt" => "Review \#{{pr.number}} in {{repository}}. answer from gate",
      "pollMinutes" => 60,
      "repositories" => ["acme/api"],
      "activation" => "selective",
      "publishing" => "draft",
      "reviewNewPushes" => false,
      "readReviewMd" => false,
      "reviewTrustedOnThisMachine" => true
    })

    settle()
    Map.put(context, :permissions, permissions)
  end

  # --- lifecycle -------------------------------------------------------------------------

  test "enabling code-review registers its node type and ships its flow, disabling holds it",
       %{permissions: permissions} do
    # Node type registered with exact declared permissions.
    spec = NodeTypes.spec(@node_type)
    assert spec["type"] == @node_type
    assert Enum.sort(spec["permissions"]) == Enum.sort(permissions)

    # Shipped flow exists, owned by code-review, disabled by default, valid, unheld.
    flow = Flows.get(@flow_id)
    assert flow["id"] == @flow_id
    assert flow["name"] == "Pull request review"
    assert flow["enabled"] == false
    assert flow["held"] == nil
    assert flow["owner"]["type"] == "plugin"
    assert flow["owner"]["pluginId"] == @id
    assert flow["owner"]["flowId"] == "review"

    nodes = flow_nodes(@flow_id)

    assert Enum.sort(Enum.map(nodes, &{&1["id"], &1["type"]})) == [
             {"lock", "lock"},
             {"review", @node_type},
             {"trigger", "trigger.github"}
           ]

    trigger = Enum.find(nodes, &(&1["id"] == "trigger"))
    assert trigger["config"]["events"] == ["opened", "pushed"]
    lock = Enum.find(nodes, &(&1["id"] == "lock"))
    assert lock["config"]["key"] == "code-review:{{repository}}\#{{number}}"

    # User customizes the repository on the shipped flow, duplicates it, and resets the node.
    {:ok, _} =
      Flows.update_node(%{
        "flowId" => @flow_id,
        "nodeId" => "trigger",
        "config" => Map.put(trigger["config"], "repository", @repo)
      })

    assert Enum.find(flow_nodes(@flow_id), &(&1["id"] == "trigger"))["config"]["repository"] ==
             @repo

    {:ok, %{"flowId" => copy_id}} =
      Shipped.duplicate(%{"flowId" => @flow_id, "name" => "My Review"})

    copy = Flows.get(copy_id)
    assert copy["owner"] == %{"type" => "user"}
    assert copy["id"] != @flow_id

    {:ok, _} = Shipped.reset_nodes(%{"flowId" => @flow_id, "nodeIds" => ["trigger"]})

    assert Enum.find(flow_nodes(@flow_id), &(&1["id"] == "trigger"))["config"]["repository"] == ""

    # Disabling the plugin removes the node type and holds the shipped flow.
    {:ok, _} = HalC2.Plugins.handle("disable", %{"id" => @id})
    assert NodeTypes.spec(@node_type) == nil
    assert Flows.get(@flow_id)["held"]["code"] == "pluginOff"

    # Re-enabling restores both.
    {:ok, _} = HalC2.Plugins.handle("enable", %{"id" => @id, "acceptPermissions" => permissions})
    assert NodeTypes.spec(@node_type) != nil
    assert Flows.get(@flow_id)["held"] == nil
  end

  # --- end-to-end flow run ---------------------------------------------------------------

  test "shipped flow reviews an opened PR and ignores a non-PR issue", context do
    arm_shipped_flow!()

    # First, a GitHub issue arrives: the flow completes with review status "ignored".
    set_github(context.github, %{issues: [issue_row(2, 60)]})
    :ok = GitHubPoll.poll_now()
    issue_run = await_run(@flow_id, 1)
    assert issue_run["status"] == "completed"
    assert run_output(@flow_id, issue_run, "review", "status") == "ignored"
    assert reviews() == %{}

    # Next, PR #1 opens: trigger.github -> lock -> code-review.review starts the review.
    set_github(context.github, %{
      issues: [issue_row(2, 60), pr_row(1, 90, 90)],
      pulls: %{1 => pull_row(1, context.shas[1], 90)}
    })

    advance_clock(context, 300)
    :ok = GitHubPoll.poll_now()
    pr_run = await_run(@flow_id, 2)
    assert pr_run["status"] == "completed"
    assert run_output(@flow_id, pr_run, "lock", "key") == "code-review:acme/api#1"
    assert run_output(@flow_id, pr_run, "review", "key") == @key
    assert run_output(@flow_id, pr_run, "review", "status") in ~w(queued running)
    assert run_output(@flow_id, pr_run, "review", "review")["trigger"] == "flow"

    # Finish the running review via code_review_report.
    review = finish_review!(@key)
    assert review["reviewedSha"] == context.shas[1]
    assert review["trigger"] == "flow"
  end

  # --- security & domain invariants ------------------------------------------------------

  test "untrusted fork PR is gated until approved for that exact commit, and a new push re-gates it",
       context do
    # Running, as on every MC, with no OpenShell installed.
    start_supervised!(HalC2.OpenShell.Review)
    rules!(context, head: 1, cross: true, association: "NONE")
    arm_shipped_flow!()

    # PR #1 opens from an untrusted fork -> gated, no agent started.
    set_github(context.github, %{
      issues: [pr_row(1, 60, 60)],
      pulls: %{1 => pull_row(1, context.shas[1], 60)}
    })

    :ok = GitHubPoll.poll_now()
    run1 = await_run(@flow_id, 1)
    assert run1["status"] == "completed"
    assert run_output(@flow_id, run1, "review", "status") == "gated"
    assert run_output(@flow_id, run1, "review", "review")["gated"] != nil
    assert reviews()[@key]["status"] == "ready"
    assert reviews()[@key]["threadId"] == nil

    # User approves PR #1 on the Reviews page -> its run claims sha1 in a sandbox, even
    # with reviewTrustedOnThisMachine on. Its default sandbox is OpenShell, which this MC
    # has none of, so the run fails there rather than running the fork's code on this
    # machine. Its agent never starts, so nothing can report: waiting on "running" would race that failure (#2945).
    {:ok, _} =
      call("approve", %{"key" => @key, "headSha" => context.shas[1], "baseBranch" => "main"})

    review1 = await_review_status(@key, "failed", context.shas[1])
    assert review1["sandboxed"] == true
    assert review1["unboxed"] == true
    assert review1["error"] =~ "OpenShell is not installed on this MC"

    # A new commit (sha2) is pushed -> previous approval is invalidated and the flow gates it again.
    push_remote!(context, 2)
    rules!(context, head: 2, cross: true, association: "NONE")
    save_settings!(%{"reviewNewPushes" => true})

    set_github(context.github, %{
      issues: [pr_row(1, 60, 120)],
      pulls: %{1 => pull_row(1, context.shas[2], 120)}
    })

    advance_clock(context, 300)
    :ok = GitHubPoll.poll_now()
    run2 = await_run(@flow_id, 2)
    assert run2["status"] == "completed"
    assert run_output(@flow_id, run2, "review", "status") == "gated"
    # The approval was for sha1 only, and no new run started.
    review2 = reviews()[@key]
    assert review2["approved"] == nil
    assert review2["status"] == "failed"
    assert review2["reviewedSha"] == context.shas[1]
    assert review2["threadId"] == review1["threadId"]
  end

  test "a flow trigger read before a run claimed a newer head leaves the running review at it",
       context do
    # Trigger A reads PR #1 at sha1, and its read is held before it reaches the plugin.
    hold = Path.join(context.dir, "detail.hold")
    File.write!(hold, "")
    rules!(context, head: 1, hold: hold)

    stale =
      Task.async(fn ->
        run_review_node(%{
          "repository" => @repo,
          "number" => 1,
          "kind" => "opened",
          "item" => %{"kind" => "pullRequest"}
        })
      end)

    wait_until(fn -> File.exists?(hold <> ".reached") || nil end)

    # Meanwhile sha2 is pushed and trigger B starts its review, which claims sha2.
    push_remote!(context, 2)
    rules!(context, head: 2)

    assert {:ok, fresh} =
             run_review_node(%{
               "repository" => @repo,
               "number" => 1,
               "kind" => "pushed",
               "headSha" => context.shas[2],
               "item" => %{"kind" => "pullRequest"}
             })

    assert fresh["status"] in ~w(queued running)

    sha2 = context.shas[2]

    running =
      wait_until(fn ->
        case reviews()[@key] do
          %{"status" => "running", "reviewedSha" => ^sha2} = r -> r
          _ -> nil
        end
      end)

    # A's read lands after the claim: it says nothing new of the review, which stays
    # at the head its run checked out.
    File.rm!(hold)
    assert {:ok, out} = Task.await(stale, Wait.ms())
    assert out["status"] == "running"

    review = reviews()[@key]
    assert review["headSha"] == context.shas[2]
    assert review["threadId"] == running["threadId"]
  end

  test "draft PRs, ignored authors, and oversized PRs are skipped cleanly", context do
    # Draft PR
    rules!(context, head: 1, draft: true)

    assert {:ok, out} =
             run_review_node(%{
               "repository" => @repo,
               "number" => 1,
               "kind" => "opened",
               "item" => %{"kind" => "pullRequest"}
             })

    assert out["status"] == "skipped"
    assert out["review"]["skipped"] =~ "Draft"
    assert reviews()[@key]["threadId"] == nil

    # Ignored author
    rules!(context, head: 1, draft: false)
    save_settings!(%{"ignoredAuthors" => ["octocat"]})

    assert {:ok, out} =
             run_review_node(%{
               "repository" => @repo,
               "number" => 1,
               "kind" => "opened",
               "item" => %{"kind" => "pullRequest"}
             })

    assert out["status"] == "skipped"
    assert out["review"]["skipped"] =~ "octocat"

    # Oversized PR
    save_settings!(%{"ignoredAuthors" => [], "maxChangedLines" => 10})
    rules!(context, head: 1, additions: 50, deletions: 10)

    assert {:ok, out} =
             run_review_node(%{
               "repository" => @repo,
               "number" => 1,
               "kind" => "opened",
               "item" => %{"kind" => "pullRequest"}
             })

    assert out["status"] == "skipped"
    assert out["review"]["skipped"] =~ "60 lines changed"
  end

  test "flow-triggered reviews enforce daily author rate limits", context do
    # Set author limit to 1/day and complete one review via flow.
    save_settings!(%{"reviewsPerAuthorPerDay" => 1, "reviewNewPushes" => true})

    assert {:ok, first} =
             run_review_node(%{
               "repository" => @repo,
               "number" => 1,
               "kind" => "opened",
               "item" => %{"kind" => "pullRequest"}
             })

    assert first["status"] in ~w(queued running)
    finish_review!(@key)

    # Pushing commit 2 hits the 1/day author limit because trigger is "flow" (not "user"/"retry").
    push_remote!(context, 2)
    rules!(context, head: 2)

    assert {:ok, second} =
             run_review_node(%{
               "repository" => @repo,
               "number" => 1,
               "kind" => "pushed",
               "headSha" => context.shas[2],
               "item" => %{"kind" => "pullRequest"}
             })

    assert second["status"] in ~w(queued running limited ready)
    # The budget check holds the review back before any checkout or agent starts.
    row =
      wait_until(fn ->
        case reviews()[@key] do
          %{"limited" => limited} = r when limited != nil -> r
          _ -> nil
        end
      end)

    assert row["status"] != "running"
    assert row["reviewedSha"] == context.shas[1]
    assert row["limited"]["reason"] =~ "octocat"
  end

  describe "a flow handing in a comment" do
    defp comment(login, association, body, at \\ "2026-09-02T00:00:00Z"),
      do: %{
        "author" => %{"__typename" => "User", "login" => login, "id" => "id-" <> login},
        "authorAssociation" => association,
        "body" => body,
        "createdAt" => at
      }

    defp commented(comment) do
      {:ok, out} =
        run_review_node(%{
          "repository" => @repo,
          "number" => 1,
          "kind" => "commented",
          "item" => %{"kind" => "pullRequest"},
          "comment" => %{
            "author" => comment["author"]["login"],
            "body" => comment["body"],
            "createdAt" => comment["createdAt"]
          }
        })

      out
    end

    test "starts nothing for someone who is not trusted", context do
      asked = comment("maintainer", "MEMBER", "/review", "2026-09-01T00:00:00Z")

      for body <- ["please review", "/review"] do
        said = comment("stranger", "NONE", body)
        rules!(context, head: 1, comments: [asked, said])
        out = commented(said)
        assert out["status"] == "gated"
        assert out["review"]["reason"] =~ "not written by someone trusted"
      end

      # Nor for a comment the pull request does not have.
      assert commented(comment("maintainer", "MEMBER", "/review"))["status"] == "gated"

      review = reviews()[@key]
      assert review["status"] == "ready"
      assert review["threadId"] == nil
      refute review["following"]
    end

    test "is the review command only when it starts with it", context do
      said = comment("maintainer", "MEMBER", "/review the limits please")
      rules!(context, head: 1, comments: [said])
      assert commented(said)["review"]["trigger"] == "command"
      assert finish_review!(@key)["following"] == true
    end

    test "with other text of someone trusted asks for one review", context do
      said = comment("maintainer", "MEMBER", "please review")
      rules!(context, head: 1, comments: [said])
      assert commented(said)["review"]["trigger"] == "flow"
      assert finish_review!(@key)["following"] == false
    end
  end

  test "sandboxing remains the default when reviewTrustedOnThisMachine is false" do
    save_settings!(%{"reviewTrustedOnThisMachine" => false})
    # No sandbox binary is configured, so the review will report sandboxed: true and fail
    # rather than ever running unsandboxed on this machine.
    assert {:ok, out} =
             run_review_node(%{
               "repository" => @repo,
               "number" => 1,
               "kind" => "opened",
               "item" => %{"kind" => "pullRequest"}
             })

    assert out["review"]["sandboxed"] == true
  end

  test "deduplicates already-reviewed commits, honors reviewNewPushes, and handles closed PRs",
       context do
    arm_shipped_flow!()

    set_github(context.github, %{
      issues: [pr_row(1, 60, 60)],
      pulls: %{1 => pull_row(1, context.shas[1], 60)}
    })

    :ok = GitHubPoll.poll_now()
    _ = await_run(@flow_id, 1)
    finish_review!(@key)

    # Re-running the review node for the same commit returns already_reviewed.
    assert {:ok, dup} =
             run_review_node(%{
               "repository" => @repo,
               "number" => 1,
               "kind" => "pushed",
               "headSha" => context.shas[1],
               "item" => %{"kind" => "pullRequest"}
             })

    assert dup["status"] == "already_reviewed"

    # Pushing commit 2 with reviewNewPushes: false skips and marks changed: true.
    push_remote!(context, 2)
    rules!(context, head: 2)

    set_github(context.github, %{
      issues: [pr_row(1, 60, 120)],
      pulls: %{1 => pull_row(1, context.shas[2], 120)}
    })

    advance_clock(context, 300)
    :ok = GitHubPoll.poll_now()
    run2 = await_run(@flow_id, 2)
    assert run2["status"] == "completed"
    assert run_output(@flow_id, run2, "review", "status") == "skipped"
    assert reviews()[@key]["changed"] == true
    assert reviews()[@key]["reviewedSha"] == context.shas[1]

    # Enabling reviewNewPushes: true lets a pushed event review commit 2.
    save_settings!(%{"reviewNewPushes" => true})

    assert {:ok, pushed} =
             run_review_node(%{
               "repository" => @repo,
               "number" => 1,
               "kind" => "pushed",
               "headSha" => context.shas[2],
               "item" => %{"kind" => "pullRequest"}
             })

    assert pushed["status"] in ~w(queued running)
    review2 = finish_review!(@key, context.shas[2])
    assert review2["reviewedSha"] == context.shas[2]

    # Closed PR returns not_open cleanly without failing.
    rules!(context, head: 2, state: "CLOSED")

    assert {:ok, closed} =
             run_review_node(%{
               "repository" => @repo,
               "number" => 1,
               "kind" => "pushed",
               "item" => %{"kind" => "pullRequest"}
             })

    assert closed["status"] == "not_open"
  end

  # #3954: the poll sees a pushed commit more than once, and the watch's own events do
  # not bring back what the user stopped at it.
  test "a review the user stopped is skipped at that commit by the events of the watch, not by a comment",
       context do
    save_settings!(%{"reviewNewPushes" => true})

    event = %{
      "repository" => @repo,
      "number" => 1,
      "kind" => "pushed",
      "headSha" => context.shas[1],
      "item" => %{"kind" => "pullRequest"}
    }

    assert {:ok, _} = run_review_node(event)
    finish_review!(@key)
    push_remote!(context, 2)
    rules!(context, head: 2)
    event = %{event | "headSha" => context.shas[2]}
    assert {:ok, %{"status" => status}} = run_review_node(event)
    assert status in ~w(queued running)
    {:ok, _} = call("stop", %{"key" => @key})

    for kind <- ~w(pushed opened) do
      assert {:ok, out} = run_review_node(%{event | "kind" => kind})
      assert out["status"] == "skipped"
      assert out["review"]["reason"] =~ "stopped at this commit"
      assert %{"status" => "failed", "stopped" => true} = reviews()[@key]
    end

    comment = %{
      "author" => %{"__typename" => "User", "login" => "maintainer", "id" => "id-maintainer"},
      "authorAssociation" => "MEMBER",
      "body" => "please review",
      "createdAt" => "2026-09-02T00:00:00Z"
    }

    rules!(context, head: 2, comments: [comment])

    asked =
      Map.merge(event, %{
        "kind" => "commented",
        "comment" => %{
          "author" => "maintainer",
          "body" => comment["body"],
          "createdAt" => comment["createdAt"]
        }
      })

    assert {:ok, %{"status" => status}} = run_review_node(asked)
    assert status in ~w(queued running)
    assert finish_review!(@key, context.shas[2])["reviewedSha"] == context.shas[2]
  end

  # --- helpers ---------------------------------------------------------------------------

  defp flow_nodes(flow_id) do
    Flows.graph(Streams.state(Flows.stream_id(flow_id))).nodes |> Map.values()
  end

  defp arm_shipped_flow! do
    trigger = Enum.find(flow_nodes(@flow_id), &(&1["id"] == "trigger"))

    {:ok, _} =
      Flows.update_node(%{
        "flowId" => @flow_id,
        "nodeId" => "trigger",
        "config" => Map.put(trigger["config"], "repository", @repo)
      })

    {:ok, _} = Flows.set_enabled(@flow_id, true)
    :ok = GitHubPoll.poll_now()
  end

  defp run_review_node(event, config \\ %{}) do
    NodeTypes.run(@node_type, %{"event" => event}, config, %{})
  end

  defp save_settings!(overrides) do
    {:ok, %{"plugins" => listed}} = HalC2.Plugins.handle("list", %{})
    current = Enum.find(listed, &(&1["id"] == @id))["settings"] || %{}

    {:ok, _} =
      HalC2.Plugins.handle("saveSettings", %{
        "id" => @id,
        "settings" => Map.merge(current, overrides)
      })

    settle()
  end

  defp finish_review!(key, expected_sha \\ nil) do
    running =
      wait_until(fn ->
        case reviews()[key] do
          %{"status" => "running", "threadId" => tid, "reviewedSha" => sha} = r
          when is_binary(tid) and (expected_sha == nil or sha == expected_sha) ->
            r

          _ ->
            nil
        end
      end)

    {:ok, _} =
      HalC2.Plugins.call_tool(
        "code_review_report",
        %{"verdict" => "comment", "summary" => "Looks good.", "comments" => []},
        running["threadId"]
      )

    await_review_status(key, "waiting", expected_sha)
  end

  defp call(method, input) do
    HalC2.Plugins.handle("call", %{"id" => @id, "method" => method, "input" => input})
  end

  defp reviews do
    :sys.get_state(@server, Wait.ms()).reviews
  end

  defp run_output(flow_id, run, node_id, port) do
    HalC2.Flows.State.output(flow_id, run["id"], node_id, port)["value"]
  end

  defp advance_clock(context, seconds), do: Agent.update(context.clock, &(&1 + seconds))

  defp await_review_status(key, status, expected_sha) do
    wait_until(fn ->
      case reviews()[key] do
        %{"status" => ^status, "reviewedSha" => sha} = r
        when expected_sha == nil or sha == expected_sha ->
          r

        _ ->
          nil
      end
    end)
  end

  defp await_run(flow_id, count) do
    wait_until(fn ->
      runs =
        StreamState.list(Streams.state(Flows.stream_id(flow_id)), "flowRun")
        |> Enum.sort_by(& &1["startedAt"])

      case Enum.at(runs, count - 1) do
        %{"status" => status} = run when status in ~w(completed failed cancelled) -> run
        _ -> nil
      end
    end)
  end

  defp wait_until(fun), do: wait_until(fun, System.monotonic_time(:millisecond) + Wait.ms())

  defp wait_until(fun, deadline) do
    case fun.() do
      nil ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("condition not met within #{Wait.ms()}ms")
        else
          Process.sleep(25)
          wait_until(fun, deadline)
        end

      value ->
        value
    end
  end

  defp set_github(github, world), do: Agent.update(github, &Map.merge(&1, world))

  defp answer_github(world, endpoint) do
    [path | query] = String.split(endpoint, "?", parts: 2)
    query = URI.decode_query(List.first(query) || "")

    cond do
      Regex.match?(~r{^repos/[^/]+/[^/]+$}, path) ->
        {:ok, %{"full_name" => @repo}}

      String.ends_with?(path, "/issues") ->
        since =
          case query["since"] do
            nil -> -1_000_000_000
            text -> DateTime.from_iso8601(text) |> elem(1) |> DateTime.to_unix()
          end

        rows =
          world.issues
          |> Enum.filter(fn row ->
            DateTime.from_iso8601(row["updated_at"]) |> elem(1) |> DateTime.to_unix() > since
          end)
          |> Enum.sort_by(&{&1["updated_at"], &1["number"]})

        {:ok, rows, "\"#{:erlang.phash2(rows)}\""}

      String.ends_with?(path, "/issues/comments") ->
        {:ok, [], "\"empty\""}

      match = Regex.run(~r{/pulls/(\d+)$}, path) ->
        number = String.to_integer(List.last(match))

        case Map.get(world.pulls, number) do
          nil -> {:error, "Not Found"}
          pr -> {:ok, pr}
        end

      true ->
        {:ok, []}
    end
  end

  defp at(seconds), do: DateTime.from_unix!(@joined + seconds) |> DateTime.to_iso8601()

  defp issue_row(number, created) do
    %{
      "number" => number,
      "title" => "Issue #{number}",
      "html_url" => "https://github.com/#{@repo}/issues/#{number}",
      "state" => "open",
      "labels" => [],
      "user" => %{"login" => "octocat"},
      "created_at" => at(created),
      "updated_at" => at(created)
    }
  end

  defp pr_row(number, created, updated) do
    %{
      "number" => number,
      "title" => "Fix limits",
      "html_url" => "https://github.com/#{@repo}/pull/#{number}",
      "state" => "open",
      "labels" => [],
      "user" => %{"login" => "octocat"},
      "created_at" => at(created),
      "updated_at" => at(updated),
      "pull_request" => %{}
    }
  end

  defp pull_row(number, sha, updated) do
    %{
      "number" => number,
      "title" => "Fix limits",
      "html_url" => "https://github.com/#{@repo}/pull/#{number}",
      "state" => "open",
      "labels" => [],
      "user" => %{"login" => "octocat"},
      "created_at" => at(60),
      "updated_at" => at(updated),
      "head" => %{"sha" => sha}
    }
  end

  defp push_remote!(context, head) do
    bare = Path.join(context.dir, "remotes/acme/api.git")
    git!(bare, ["update-ref", "refs/pull/1/head", context.shas[head]])
  end

  defp settle, do: _ = :sys.get_state(@server)

  defp rules!(context, opts) do
    bare = Path.join(context.dir, "remotes/acme/api.git")
    base_sha = git!(bare, ["rev-parse", "main"])
    head_sha = context.shas[opts[:head]]
    merge_base = git!(bare, ["merge-base", base_sha, head_sha])

    pr = %{
      "number" => 1,
      "title" => "Fix limits",
      "url" => "https://github.com/acme/api/pull/1",
      "state" => opts[:state] || "OPEN",
      "isDraft" => opts[:draft] == true,
      "headRefName" => "fix-limits",
      "headRefOid" => head_sha,
      "baseRefName" => "main",
      "additions" => opts[:additions] || 1,
      "deletions" => opts[:deletions] || 0,
      "createdAt" => "2026-09-01T00:00:00Z",
      "updatedAt" => "2026-09-01T00:00:00Z",
      "author" => %{"login" => "octocat"}
    }

    author = %{"__typename" => "User", "login" => "octocat", "id" => "id-octocat"}

    rules = [
      %{
        "args" => ["compare/", "...#{head_sha}"],
        "stdout" => %{"merge_base_commit" => %{"sha" => merge_base}}
      },
      %{"args" => ["api user"], "stdout" => %{"id" => 7, "login" => "monalisa"}},
      %{
        "args" => ["collaborators/octocat/permission"],
        "stdout" => %{
          "permission" => "write",
          "role_name" => "write",
          "user" => %{"node_id" => author["id"]}
        }
      },
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestTrust"],
        "stdout" => %{
          "data" => %{
            "viewer" => %{"login" => "monalisa", "id" => "id-monalisa"},
            "repository" => %{
              "pullRequest" => %{
                "author" => author,
                "authorAssociation" => opts[:association] || "MEMBER",
                "isCrossRepository" => opts[:cross] == true,
                "headRefOid" => head_sha,
                "baseRefName" => "main",
                "baseRef" => %{"target" => %{"oid" => base_sha}},
                "headRepositoryOwner" =>
                  if(opts[:cross] == true,
                    do: %{"__typename" => "User", "login" => "stranger", "id" => "id-stranger"},
                    else: %{"__typename" => "Organization", "login" => "acme", "id" => "id-acme"}
                  ),
                "commits" => %{
                  "pageInfo" => %{"hasNextPage" => false},
                  "nodes" => [
                    %{
                      "commit" => %{
                        "committer" => %{"user" => author},
                        "signature" => %{
                          "isValid" => true,
                          "wasSignedByGitHub" => false,
                          "signer" => author
                        }
                      }
                    }
                  ]
                },
                "comments" => %{"nodes" => opts[:comments] || []},
                "timelineItems" => %{"nodes" => []}
              }
            }
          }
        }
      },
      %{
        "args" => ["pr view", "author,comments,reviews,commits"],
        "stdout" => %{
          "author" => %{"login" => "octocat"},
          "comments" => [],
          "reviews" => [],
          "commits" => []
        }
      },
      %{"args" => ["--method POST", "pulls/1/reviews"], "stdout" => "{}"},
      %{
        "args" => ["api graphql"],
        "stdin" => ["viewerCanUpdateBranch"],
        "stdout" => %{
          "data" => %{
            "repository" => %{
              "viewerPermission" => "WRITE",
              "pullRequest" =>
                Map.merge(pr, %{
                  "body" => "",
                  "changedFiles" => 1,
                  "isCrossRepository" => opts[:cross] == true,
                  "baseRef" => %{"compare" => %{"behindBy" => 0}},
                  "labels" => %{"nodes" => []},
                  "reviewRequests" => %{"nodes" => []},
                  "commits" => %{"nodes" => []}
                })
            }
          }
        }
      },
      %{
        "args" => ["api graphql"],
        "stdin" => ["viewerCanUpdate viewerDidAuthor }"],
        "stdout" => %{
          "data" => %{
            "repository" => %{
              "mergeCommitAllowed" => true,
              "squashMergeAllowed" => true,
              "rebaseMergeAllowed" => true,
              "viewerPermission" => "WRITE",
              "pullRequest" => %{"viewerCanUpdate" => true, "viewerDidAuthor" => false}
            }
          }
        }
      },
      %{"args" => ["api graphql"], "repository" => "acme/api", "pulls" => [pr]}
    ]

    # `hold:` a path: the pull request's detail read touches `<hold>.reached`, then
    # answers (with this head) only once the path is gone.
    rules =
      case opts[:hold] do
        nil ->
          rules

        hold ->
          wait =
            "touch #{sh(hold <> ".reached")}; while [ -e #{sh(hold)} ]; do sleep 0.05; done"

          Enum.map(rules, fn
            %{"stdin" => ["viewerCanUpdateBranch"]} = rule -> Map.put(rule, "run", wait)
            rule -> rule
          end)
      end

    File.write!(Path.join(context.dir, "rules.json"), JSON.encode!(rules))
  end

  defp remote!(dir) do
    bare = Path.join(dir, "remotes/acme/api.git")
    File.mkdir_p!(Path.dirname(bare))
    git!(dir, ["init", "-q", "--bare", "-b", "main", bare])
    seed = Path.join(dir, "seed")
    git!(dir, ["init", "-q", "-b", "main", seed])
    File.write!(Path.join(seed, "README.md"), "# api\n")
    git!(seed, ["add", "README.md"])
    git!(seed, ["commit", "-q", "-m", "Start"])
    git!(seed, ["push", "-q", bare, "main:main"])

    shas =
      Map.new(1..2, fn i ->
        File.mkdir_p!(Path.join(seed, "src"))
        File.write!(Path.join(seed, "src/limits.ts"), "export const limit = #{i};\n")
        git!(seed, ["add", "src/limits.ts"])
        git!(seed, ["commit", "-q", "-m", "Limit #{i}"])
        {i, git!(seed, ["rev-parse", "HEAD"])}
      end)

    git!(seed, ["push", "-q", bare, "#{shas[2]}:refs/fixtures/2", "#{shas[1]}:refs/pull/1/head"])
    shas
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    String.trim(out)
  end

  defp sh(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"

  defp env(names) do
    saved = Map.new(names, &{&1, System.get_env(&1)})

    fn ->
      for {name, value} <- saved do
        if value == nil, do: System.delete_env(name), else: System.put_env(name, value)
      end
    end
  end

  defp app(keys) do
    saved = Map.new(keys, &{&1, Application.get_env(:hal_c2, &1, :__unset__)})

    fn ->
      for {key, value} <- saved do
        if value == :__unset__,
          do: Application.delete_env(:hal_c2, key),
          else: Application.put_env(:hal_c2, key, value)
      end
    end
  end
end
