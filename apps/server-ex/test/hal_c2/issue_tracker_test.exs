for file <- ~w(triage issue_tracker flow_nodes),
    do: Code.require_file("../../../../plugins/issue-tracker/mc/#{file}.ex", __DIR__)

defmodule HalC2.IssueTrackerTest do
  @moduledoc """
  The issue tracker plugin's rules (`plugins/issue-tracker/mc`): what shape a
  triage agent's report must have, and what applying its proposal asks GitHub
  for. These are plain functions; the plugin process, its runs and GitHub are
  covered by `HalC2.IssueTrackerFlowNodesTest` and
  `features/source-control/issue-tracker.feature`.
  """
  use ExUnit.Case, async: false

  alias HalC2Plugins.IssueTracker
  alias HalC2Plugins.IssueTracker.{ApplyNode, Triage, TriageNode}

  @valid_flow_categories ~w(trigger read transform ai human effect control)

  test "the package reads, and its own defaults are settings it accepts" do
    dir = Path.expand("../../../../plugins/issue-tracker", __DIR__)
    assert {:ok, manifest, sources, _hash} = HalC2.Plugins.Package.read(dir)
    assert manifest.id == "issue-tracker"

    assert Enum.map(sources, &Path.basename/1) == [
             "flow_nodes.ex",
             "issue_tracker.ex",
             "triage.ex"
           ]

    assert [%{"id" => "triage", "path" => "flows/triage.json"}] =
             manifest.package["contributes"]["flows"]

    assert {:ok, %{nodes: nodes, edges: edges}} =
             HalC2.Plugins.Package.read_flow(dir, "flows/triage.json")

    assert map_size(nodes) == 6
    assert map_size(edges) == 5

    assert Enum.map(manifest.package["contributes"]["nodeTypes"], & &1["type"]) == [
             "triage",
             "apply"
           ]

    defaults = Map.new(manifest.settings, &{&1.key, &1.default})
    assert :ok = IssueTracker.validate_settings(defaults)

    assert {:error, "repositories: give each as owner/name."} =
             IssueTracker.validate_settings(%{defaults | "repositories" => ["acme"]})

    assert {:error, "prioritising: name the agent that runs it."} =
             IssueTracker.validate_settings(%{defaults | "prioritising" => %{"provider" => ""}})

    assert {:error, "followUpPrompt: the prompt cannot be empty."} =
             IssueTracker.validate_settings(%{defaults | "followUpPrompt" => "  "})

    assert {:error, "pollMinutes: look at most once a minute."} =
             IssueTracker.validate_settings(%{defaults | "pollMinutes" => 0})
  end

  defp item(number, extra \\ %{}),
    do: Map.merge(%{"repository" => "acme/api", "number" => number}, extra)

  describe "a prioritising report" do
    test "keeps the agent's order, priorities and reasons" do
      assert {:ok, report} =
               Triage.report(
                 %{
                   "summary" => "  #9 blocks the release. ",
                   "items" => [
                     item(9, %{"priority" => "high", "reason" => "blocks Beta"}),
                     item(7, %{"priority" => "low"})
                   ]
                 },
                 "prioritise",
                 %{"repository" => "acme/api"}
               )

      assert report["summary"] == "#9 blocks the release."
      assert Enum.map(report["items"], & &1["number"]) == [9, 7]
      assert hd(report["items"])["priority"] == "high"
    end

    test "must rank something, in its own repository, each issue once" do
      target = %{"repository" => "acme/api"}

      assert {:error, "A prioritising report ranks at least one issue."} =
               Triage.report(%{"summary" => "None.", "items" => []}, "prioritise", target)

      assert {:error, "Rank only the issues of acme/api."} =
               Triage.report(
                 %{"summary" => "x", "items" => [%{"repository" => "acme/web", "number" => 1}]},
                 "prioritise",
                 target
               )

      assert {:error, "Each issue is reported once."} =
               Triage.report(
                 %{"summary" => "x", "items" => [item(9), item(9)]},
                 "prioritise",
                 target
               )
    end

    test "refuses priorities it does not know" do
      assert {:error, message} =
               Triage.report(
                 %{"summary" => "x", "items" => [item(9, %{"priority" => "urgent"})]},
                 "prioritise",
                 %{"repository" => "acme/api"}
               )

      assert message =~ "critical, high, medium, low"
    end
  end

  describe "a per-issue report" do
    test "is sent back when it names another issue" do
      assert {:error, "Report on acme/api#7 and nothing else."} =
               Triage.report(
                 %{"summary" => "x", "items" => [item(9, %{"comment" => "hi"})]},
                 "followUp",
                 %{"repository" => "acme/api", "number" => 7}
               )
    end

    test "a follow-up with no comment proposes nothing to apply" do
      assert {:ok, report} =
               Triage.report(
                 %{"summary" => "#7 is ready to work on.", "items" => [item(7)]},
                 "followUp",
                 %{"repository" => "acme/api", "number" => 7}
               )

      refute Triage.applicable?(report)
    end

    test "a summary names its duplicates, never itself" do
      assert {:ok, report} =
               Triage.report(
                 %{
                   "summary" => "Same as #11.",
                   "items" => [
                     item(7, %{"comment" => "The short of it.", "duplicates" => [11, 7, 11]})
                   ]
                 },
                 "summarise",
                 %{"repository" => "acme/api", "number" => 7}
               )

      assert hd(report["items"])["duplicates"] == [11]
      assert Triage.applicable?(report)
    end
  end

  describe "applying" do
    test "a priority replaces the old priority label and keeps the rest" do
      {:ok, report} =
        Triage.report(
          %{
            "summary" => "Ranked.",
            "items" => [
              item(9, %{"priority" => "high"}),
              item(7, %{"priority" => "low", "labels" => ["needs-design"]})
            ]
          },
          "prioritise",
          %{"repository" => "acme/api"}
        )

      current = %{"acme/api#9" => ["priority: low", "backend"], "acme/api#7" => []}

      assert Triage.operations(report, current) == [
               {:labels, "acme/api", 9, ["backend", "priority: high"]},
               {:labels, "acme/api", 7, ["needs-design", "priority: low"]}
             ]
    end

    test "a suggested priority label does not land beside the priority set" do
      # Found by prop/hal_c2/issue_tracker_prop_test.exs.
      {:ok, report} =
        Triage.report(
          %{
            "summary" => "Ranked.",
            "items" => [item(9, %{"priority" => "high", "labels" => ["priority: low", "bug"]})]
          },
          "prioritise",
          %{"repository" => "acme/api"}
        )

      assert Triage.operations(report, %{"acme/api#9" => ["priority: medium"]}) ==
               [{:labels, "acme/api", 9, ["bug", "priority: high"]}]
    end

    test "a comment is one operation on its issue" do
      {:ok, report} =
        Triage.report(
          %{"summary" => "Asked.", "items" => [item(7, %{"comment" => "Which limits?"})]},
          "followUp",
          %{"repository" => "acme/api", "number" => 7}
        )

      assert Triage.operations(report, %{}) == [{:comment, "acme/api", 7, "Which limits?"}]
    end

    test "proposal_text renders the summary and each proposed change" do
      {:ok, report} =
        Triage.report(
          %{
            "summary" => "Missing stack trace.",
            "items" => [
              item(7, %{"priority" => "high", "comment" => "Which version did this happen on?"})
            ]
          },
          "followUp",
          %{"repository" => "acme/api", "number" => 7}
        )

      text = Triage.proposal_text(report)
      assert text =~ "Missing stack trace."
      assert text =~ "- Label acme/api#7: priority: high"
      assert text =~ "- Comment on acme/api#7: Which version did this happen on?"

      {:ok, empty} =
        Triage.report(
          %{"summary" => "Nothing missing.", "items" => [item(7)]},
          "followUp",
          %{"repository" => "acme/api", "number" => 7}
        )

      assert Triage.proposal_text(empty) == "Nothing missing."
    end
  end

  describe "flow nodes" do
    test "expose triage and apply specs matching the extension" do
      assert IssueTracker.node_types() == [TriageNode, ApplyNode]

      for mod <- IssueTracker.node_types() do
        spec = mod.spec()
        assert spec["category"] in @valid_flow_categories
      end

      triage_spec = TriageNode.spec()
      assert triage_spec["type"] == "triage"
      assert triage_spec["category"] == "ai"
      assert Enum.map(triage_spec["inputs"], & &1["id"]) == ["issue"]

      assert Enum.map(triage_spec["outputs"], & &1["id"]) == [
               "proposal",
               "report",
               "summary",
               "applicable"
             ]

      apply_spec = ApplyNode.spec()
      assert apply_spec["type"] == "apply"
      assert apply_spec["category"] == "effect"
      assert Enum.map(apply_spec["inputs"], & &1["id"]) == ["proposal"]

      assert Enum.map(apply_spec["outputs"], & &1["id"]) == [
               "applied",
               "runId",
               "operations",
               "summary"
             ]
    end

    test "fail cleanly when the issue-tracker plugin is not running" do
      assert {:error, "The issue-tracker plugin is not running."} =
               TriageNode.run(
                 %{"issue" => %{"repository" => "acme/api", "number" => 7}},
                 %{},
                 %{}
               )

      assert {:error, "The issue-tracker plugin is not running."} =
               ApplyNode.run(%{"proposal" => %{"runId" => "r1"}}, %{}, %{})
    end
  end

  describe "for the page and the prompts" do
    test "slim leaves the body out and keys the issue" do
      issue = %{
        "repository" => "acme/api",
        "number" => 7,
        "title" => "Add limits",
        "body" => "long",
        "state" => "open",
        "url" => "https://github.com/acme/api/issues/7",
        "author" => "dana",
        "assignees" => [],
        "labels" => ["backend"],
        "milestone" => %{"title" => "Beta"},
        "blockedBy" => [%{"repository" => "acme/api", "number" => 5, "url" => "x"}],
        "subIssuesSummary" => %{"total" => 2, "completed" => 1}
      }

      slim = Triage.slim(issue)
      assert slim["key"] == "acme/api#7"
      refute Map.has_key?(slim, "body")
      assert slim["milestone"] == "Beta"
      assert slim["blockedBy"] == [%{"repository" => "acme/api", "number" => 5}]
      assert Triage.issue_line(slim) =~ "blocked by acme/api#5"
    end

    test "a branch that is taken gets the next free suffix" do
      assert Triage.free_branch("issue-7-add-limits", []) == "issue-7-add-limits"

      assert Triage.free_branch("issue-7-add-limits", ["issue-7-add-limits"]) ==
               "issue-7-add-limits-2"

      assert Triage.free_branch("issue-7-add-limits", [
               "issue-7-add-limits",
               "issue-7-add-limits-2"
             ]) ==
               "issue-7-add-limits-3"
    end

    test "fill leaves an unknown name as written, and branches are named for their issue" do
      assert Triage.fill("Do {{number}} of {{repository}}", %{"number" => "7"}) ==
               "Do 7 of {{repository}}"

      assert Triage.branch(7, "Add Limits, please!") == "issue-7-add-limits-please"
      assert Triage.branch(7, nil) == "issue-7"
      assert Triage.branch(7, "Leiðrétta innskráningu") == "issue-7-leiretta-innskraningu"
      assert Triage.branch(7, "Résumé für Zoë") == "issue-7-resume-fur-zoe"
    end
  end
end

defmodule HalC2.IssueTrackerFlowNodesTest do
  @moduledoc """
  Regression tests for the issue-tracker GenServer and flow nodes:
  bounded `flow_runs`, monitored waiters, `flow-prompt:<run>:<node>` message
  correlation on cancel and timeout, pre-call server monitoring across crashes,
  and detail fallback for bare trigger issue maps.
  """
  use ExUnit.Case, async: false

  alias HalC2.Flows.Nodes.AgentRun
  alias HalC2.{Plugins, StreamState}
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2Plugins.IssueTracker
  alias HalC2Plugins.IssueTracker.TriageNode

  @moduletag :tmp_dir
  @moduletag capture_log: true

  @package Path.expand("../../../../plugins/issue-tracker", __DIR__)
  @manifest @package |> Path.join("plugin.json") |> File.read!() |> JSON.decode!()
  @settings Map.new(@manifest["settings"], &{&1["key"], &1["default"]})
  @ended ~w(completed failed cancelled interrupted)

  describe "flow_runs retention and watcher monitoring" do
    setup %{tmp_dir: dir} do
      previous =
        Map.new(
          [:home, :bundled_plugins, :bundled_packages],
          &{&1, Application.fetch_env(:hal_c2, &1)}
        )

      on_exit(fn ->
        for {key, value} <- previous do
          case value do
            {:ok, value} -> Application.put_env(:hal_c2, key, value)
            :error -> Application.delete_env(:hal_c2, key)
          end
        end
      end)

      Application.put_env(:hal_c2, :home, dir)
      Application.put_env(:hal_c2, :bundled_plugins, [])
      Application.put_env(:hal_c2, :bundled_packages, [])
      start_supervised!(HalC2.Settings)
      start_supervised!(Plugins)
      start_supervised!(%{id: IssueTracker, start: {IssueTracker, :start_link, [@settings]}})
      %{dir: dir}
    end

    test "bounds flow_runs in memory and state.json even when many proposed or running runs accumulate" do
      report = %{
        "summary" => "Follow-up needed.",
        "items" => [%{"repository" => "acme/api", "number" => 7, "comment" => "More info?"}]
      }

      for i <- 1..125 do
        assert {:ok, _} =
                 GenServer.call(IssueTracker, {:ensure_flow_run, "prop-#{i}", "followUp", report})
      end

      state = :sys.get_state(IssueTracker)
      assert length(state.flow_runs) == 100
      ids = Enum.map(state.flow_runs, & &1["id"])
      assert "prop-125" in ids
      refute "prop-1" in ids

      saved =
        Path.join(HalC2.Plugins.Host.data_dir("issue-tracker"), "state.json")
        |> File.read!()
        |> JSON.decode!()

      assert length(saved["flowRuns"]) == 100

      for i <- 1..125 do
        run = %{
          "id" => "run-#{i}",
          "action" => "followUp",
          "repository" => "acme/api",
          "number" => i,
          "threadId" => "thread-#{i}",
          "status" => "running",
          "createdAt" => i,
          "summary" => nil,
          "report" => nil,
          "done" => [],
          "error" => nil
        }

        assert {:ok, _} = GenServer.call(IssueTracker, {:started_flow, run, nil})
      end

      state = :sys.get_state(IssueTracker)
      assert length(state.flow_runs) == 100
      ids = Enum.map(state.flow_runs, & &1["id"])
      assert "run-125" in ids
      refute "run-1" in ids
    end

    test "monitors flow watchers and cleans up waiters on watcher death, unwatch, and settlement" do
      tracker = Process.whereis(IssueTracker)

      watcher = spawn(fn -> Process.sleep(:infinity) end)

      run1 = flow_run("watch-1", "thread-watch-1")
      assert {:ok, _} = GenServer.call(IssueTracker, {:started_flow, run1, watcher})

      state = :sys.get_state(IssueTracker)
      assert state.waiters["watch-1"] == [watcher]
      assert map_size(state.waiter_monitors) == 1

      :erlang.trace(tracker, true, [:receive])
      Process.exit(watcher, :kill)
      assert_receive {:trace, ^tracker, :receive, {:DOWN, _, :process, ^watcher, _}}, 5_000
      :erlang.trace(tracker, false, [:receive])

      # Synchronize with the GenServer after its :DOWN message has been processed.
      _ = GenServer.call(IssueTracker, :snapshot)
      state = :sys.get_state(IssueTracker)
      assert state.waiters == %{}
      assert state.waiter_monitors == %{}

      # Unwatching removes the waiter and demonitors it.
      run2 = flow_run("watch-2", "thread-watch-2")
      assert {:ok, _} = GenServer.call(IssueTracker, {:started_flow, run2, self()})
      assert map_size(:sys.get_state(IssueTracker).waiter_monitors) == 1

      assert :ok = IssueTracker.unwatch_run("watch-2", self())
      state = :sys.get_state(IssueTracker)
      assert state.waiters == %{}
      assert state.waiter_monitors == %{}

      # Settling notifies the waiter and demonitors it.
      run3 = flow_run("watch-3", "thread-watch-3")
      assert {:ok, _} = GenServer.call(IssueTracker, {:started_flow, run3, self()})
      assert map_size(:sys.get_state(IssueTracker).waiter_monitors) == 1

      assert {:ok, _} =
               GenServer.call(
                 IssueTracker,
                 {:report, "thread-watch-3",
                  %{
                    "summary" => "Done.",
                    "items" => [%{"repository" => "acme/api", "number" => 7}]
                  }}
               )

      assert_receive {:issue_tracker_run_settled, "watch-3", %{"status" => "done"}}, 5_000
      state = :sys.get_state(IssueTracker)
      assert state.waiters == %{}
      assert state.waiter_monitors == %{}
    end
  end

  describe "TriageNode runtime behaviour" do
    test "sets flow-prompt messageId and stops the active triage turn on cancel and timeout",
         %{tmp_dir: dir} do
      _context = start_tracker_mc(dir)
      test = self()

      # 1. Cancellation path: initialMessage["messageId"] matches flow-prompt:<run>:<node>,
      #    so AgentRun.stop_turn/2 (used by Flows.Live.stop_turns/1) stops the running turn.
      ctx1 = %{
        run_id: "flow-run-cancel",
        node_id: "triage",
        thread: fn id -> send(test, {:thread1, id}) end,
        waiting: fn -> send(test, :waiting1) end,
        timeout_ms: 10_000
      }

      task =
        spawn(fn ->
          TriageNode.run(
            %{
              "issue" => %{
                "repository" => "acme/api",
                "number" => 7,
                "title" => "Slow query",
                "body" => "Needs trace"
              }
            },
            %{},
            ctx1
          )
        end)

      assert_receive {:thread1, thread_id1}, 10_000
      assert is_binary(thread_id1)
      assert_receive :waiting1, 10_000

      expected_msg1 = "flow-prompt:flow-run-cancel:triage"
      await_run_status(thread_id1, expected_msg1, &(&1 in ~w(starting running)))

      Process.exit(task, :kill)
      assert :ok = AgentRun.stop_turn(thread_id1, {"flow-run-cancel", "triage"})
      await_run_status(thread_id1, expected_msg1, &(&1 in @ended))

      # 2. Timeout path: TriageNode unwatch + interrupts the active triage turn.
      ctx2 = %{
        run_id: "flow-run-timeout",
        node_id: "triage",
        thread: fn id -> send(test, {:thread2, id}) end,
        waiting: fn -> send(test, :waiting2) end,
        timeout_ms: 250
      }

      result =
        TriageNode.run(
          %{
            "issue" => %{
              "repository" => "acme/api",
              "number" => 8,
              "title" => "Timeout issue",
              "body" => "Needs details"
            }
          },
          %{},
          ctx2
        )

      assert result == {:error, "The triage agent did not report in time."}
      assert_receive {:thread2, thread_id2}, 10_000
      assert_receive :waiting2, 10_000

      expected_msg2 = "flow-prompt:flow-run-timeout:triage"
      await_run_status(thread_id2, expected_msg2, &(&1 in @ended))
      assert :sys.get_state(IssueTracker).waiters == %{}
    end

    test "fails fast when IssueTracker dies and restarts before await begins", %{tmp_dir: dir} do
      _context = start_tracker_mc(dir)
      old_pid = GenServer.whereis(IssueTracker)
      assert is_pid(old_pid)

      test = self()

      # Kill IssueTracker from inside on_thread — after :started_flow registered the
      # run on old_pid, but BEFORE triage_for_flow returns and await/2 begins — and
      # wait for the supervisor to restart a brand-new IssueTracker process.
      ctx = %{
        run_id: "flow-run-crash",
        node_id: "triage",
        thread: fn
          nil ->
            :ok

          thread_id ->
            send(test, {:thread, thread_id})
            Process.exit(old_pid, :kill)
            await_restarted(old_pid)
        end,
        waiting: fn -> :ok end,
        timeout_ms: 60_000
      }

      assert {:error, "The issue-tracker plugin stopped while triaging."} =
               TriageNode.run(
                 %{
                   "issue" => %{
                     "repository" => "acme/api",
                     "number" => 9,
                     "title" => "Crash race",
                     "body" => "Details"
                   }
                 },
                 %{},
                 ctx
               )

      assert_receive {:thread, thread_id}, 5_000
      new_pid = GenServer.whereis(IssueTracker)
      assert is_pid(new_pid) and new_pid != old_pid
      await_run_status(thread_id, "flow-prompt:flow-run-crash:triage", &(&1 in @ended))
    end

    test "fetches full issue detail via Host.issues when given a bare issue map with empty title",
         %{tmp_dir: dir} do
      context = start_tracker_mc(dir)

      detail_response = %{
        "data" => %{
          "repository" => %{
            "issue" => %{
              "number" => 7,
              "title" => "Crash on empty config",
              "body" => "Stack trace attached.",
              "state" => "OPEN",
              "stateReason" => nil,
              "url" => "https://github.com/acme/api/issues/7",
              "createdAt" => "2026-10-01T00:00:00Z",
              "updatedAt" => "2026-10-02T00:00:00Z",
              "closedAt" => nil,
              "repository" => %{"nameWithOwner" => "acme/api"},
              "author" => %{"login" => "dana"},
              "assignees" => %{"nodes" => []},
              "labels" => %{"nodes" => [%{"name" => "bug"}]},
              "milestone" => nil,
              "issueType" => nil,
              "parent" => nil,
              "subIssues" => %{"nodes" => []},
              "subIssuesSummary" => %{"total" => 0, "completed" => 0},
              "blockedBy" => %{"nodes" => []},
              "blocking" => %{"nodes" => []},
              "closedByPullRequestsReferences" => %{"nodes" => []}
            }
          }
        }
      }

      context =
        World.cli_rules(context, [
          %{
            "args" => ["api graphql"],
            "stdin" => ["{ ...IssueFields", ~s("number":7)],
            "stdout" => JSON.encode!(detail_response)
          }
        ])

      assert {:ok, run} =
               IssueTracker.triage_for_flow(
                 "followUp",
                 "acme/api",
                 7,
                 issue: %{"repository" => "acme/api", "number" => 7, "title" => "", "body" => ""},
                 message_id: "flow-prompt:bare-1:triage"
               )

      detail_calls =
        context
        |> World.cli_calls("api graphql")
        |> Enum.filter(&(&1["stdin"] =~ "...IssueFields"))

      assert detail_calls != []

      prompt =
        World.await_stream(run["threadId"], fn state ->
          state
          |> StreamState.list("message")
          |> Enum.find_value(&(&1["role"] == "user" and &1["text"]))
        end)

      assert prompt =~ "Crash on empty config"
      assert prompt =~ "Stack trace attached."

      assert :ok = AgentRun.stop_turn(run["threadId"], {"bare-1", "triage"})
      await_run_status(run["threadId"], "flow-prompt:bare-1:triage", &(&1 in @ended))
    end
  end

  defp flow_run(id, thread_id) do
    %{
      "id" => id,
      "action" => "followUp",
      "repository" => "acme/api",
      "number" => 7,
      "threadId" => thread_id,
      "status" => "running",
      "createdAt" => System.system_time(:millisecond),
      "summary" => nil,
      "report" => nil,
      "done" => [],
      "error" => nil
    }
  end

  defp start_tracker_mc(dir) do
    mc = Mc.start(dir)

    context =
      %{mc: mc, clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("api")
      |> World.fake_providers()

    root = World.project(context, "api").root

    case System.cmd("git", ["-C", root, "remote", "get-url", "origin"], stderr_to_stdout: true) do
      {_, 0} ->
        {_, 0} =
          System.cmd("git", [
            "-C",
            root,
            "remote",
            "set-url",
            "origin",
            "https://github.com/acme/api.git"
          ])

      _ ->
        {_, 0} =
          System.cmd("git", [
            "-C",
            root,
            "remote",
            "add",
            "origin",
            "https://github.com/acme/api.git"
          ])
    end

    plugin_dir = Path.join([HalC2.Paths.data_dir(), "plugins", "issue-tracker"])
    File.mkdir_p!(Path.dirname(plugin_dir))
    File.cp_r!(@package, plugin_dir)

    Mc.ensure(HalC2.Settings)
    Mc.ensure(Plugins)
    {:ok, _} = Plugins.handle("rescan", %{})

    accepted = Enum.map(@manifest["permissions"], & &1["id"])

    {:ok, _} =
      Plugins.handle("enable", %{"id" => "issue-tracker", "acceptPermissions" => accepted})

    settings =
      Map.merge(@settings, %{
        "repositories" => ["acme/api"],
        "followUpPrompt" => "wait on {{repository}}\#{{number}} {{title}} {{body}}",
        "followingUp" => %{
          "provider" => "codex",
          "model" => "gpt-5.4",
          "modelOptions" => %{},
          "runtimeMode" => "approval-required"
        }
      })

    {:ok, _} = Plugins.handle("saveSettings", %{"id" => "issue-tracker", "settings" => settings})
    assert is_pid(GenServer.whereis(IssueTracker))
    context
  end

  defp await_run_status(thread_id, message_id, status_pred) do
    World.await_stream(
      thread_id,
      fn state ->
        Enum.find(StreamState.list(state, "run"), fn run ->
          run["userMessageId"] == message_id and status_pred.(run["status"])
        end)
      end,
      10_000
    )
  end

  defp await_restarted(old_pid, attempts \\ 200) do
    case GenServer.whereis(IssueTracker) do
      pid when is_pid(pid) and pid != old_pid ->
        pid

      _ when attempts > 0 ->
        Process.sleep(10)
        await_restarted(old_pid, attempts - 1)

      _ ->
        flunk("IssueTracker did not restart after crash")
    end
  end
end
