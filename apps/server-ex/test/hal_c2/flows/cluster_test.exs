defmodule HalC2.Flows.ClusterTest do
  # Multi-node `:peer` tests for cluster-wide flow locks, cross-MC deadlock
  # detection, disconnect release, trigger claim deduplication, and GitHubPoll
  # deterministic leader election + failover.
  use ExUnit.Case, async: false

  alias HalC2.Flows.{Coordinator, GitHubPoll}
  alias HalC2.Flows.Nodes.Lock
  alias HalC2.Test.{FlowClusterHelper, PeerEnv}

  @moduletag :tmp_dir
  @moduletag :cluster
  @moduletag capture_log: true

  @joined 1_767_225_600

  setup %{tmp_dir: dir} do
    unless Node.alive?() do
      {_, 0} = System.cmd("epmd", ["-daemon"])

      {:ok, _} =
        Node.start(:"hal_c2_flows#{System.unique_integer([:positive])}@127.0.0.1", :longnames)
    end

    Application.put_env(:hal_c2, :home, Path.join(dir, "a"))
    Application.put_env(:hal_c2, :flow_github_poll_ms, 3_600_000)
    Application.put_env(:hal_c2, :auto_actions, true)

    on_exit(fn ->
      for key <- [:flow_github_api, :flow_github_clock, :flow_github_poll_ms, :auto_actions],
          do: Application.delete_env(:hal_c2, key)
    end)

    start_supervised!({HalC2.Store, path: Path.join([dir, "a", "hal-c2.sqlite"])})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.ScheduledTasks)
    start_supervised!(HalC2.Flows.Supervisor)

    {peer, b} = start_peer!(dir, "b")

    on_exit(fn -> stop_peer_safe(peer) end)

    %{peer: peer, b: b, dir: dir}
  end

  defp start_peer!(dir, label) do
    {:ok, peer, node_name} =
      :peer.start_link(%{
        name: :"hal_c2_flows_#{label}_#{System.unique_integer([:positive])}",
        host: ~c"127.0.0.1",
        longnames: true,
        args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      })

    PeerEnv.start_mc(&:erpc.call(node_name, &1, &2, &3),
      start_mc: true,
      home: Path.join(dir, label),
      port: 0,
      flow_github_poll_ms: 3_600_000,
      auto_actions: true
    )

    assert node_name in Node.list()
    {peer, node_name}
  end

  defp stop_peer_safe(peer) do
    if Process.alive?(peer) do
      try do
        :peer.stop(peer)
      catch
        _, _ -> :ok
      end
    end
  end

  defp wait_until(timeout_ms \\ 5_000, fun) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    case fun.() do
      value when value not in [false, nil] ->
        value

      _ ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(20)
          do_wait_until(fun, deadline)
        else
          flunk("condition not met within timeout")
        end
    end
  end

  describe "cluster-wide HalC2.Flows.Nodes.Lock" do
    test "serializes lock acquisition across two MCs and hands off on release", %{b: b} do
      key = "cluster-lock-#{System.unique_integer([:positive])}"
      parent = self()

      holder = FlowClusterHelper.spawn_holder(key, parent, :mc1)
      assert_receive {:held, :mc1, ^holder}, 5_000

      assert Lock.holder(key) == holder
      assert :erpc.call(b, Lock, :holder, [key]) == holder

      # Remote MC2 attempts to acquire the same key and blocks waiting.
      waiter = :erpc.call(b, FlowClusterHelper, :spawn_waiter, [key, parent, :mc2])
      assert_receive {:waiting, :mc2, ^waiter}, 5_000
      refute_receive {:acquired, :mc2, ^waiter, _}, 150

      # Releasing on MC1 wakes MC2's waiter via distributed monitor and transfers ownership.
      send(holder, :release)
      assert_receive {:acquired, :mc2, ^waiter, :ok}, 5_000

      assert Lock.holder(key) == waiter
      assert :erpc.call(b, Lock, :holder, [key]) == waiter

      send(waiter, :release)
      wait_until(fn -> Lock.holder(key) == nil end)
    end

    test "parks a flow run on MC2 while MC1 holds the lock and resumes once released", %{b: b} do
      key = "issue-#{System.unique_integer([:positive])}"
      parent = self()

      holder = FlowClusterHelper.spawn_holder(key, parent, :mc1)
      assert_receive {:held, :mc1, ^holder}, 5_000

      {flow_id, trigger_id, lock_id} =
        :erpc.call(b, FlowClusterHelper, :create_lock_flow, ["Remote Lock Flow", key])

      run_id = :erpc.call(b, FlowClusterHelper, :start_manual_run, [flow_id, trigger_id])

      # The run on MC2 parks in "waiting" while MC1 holds the key.
      wait_until(fn ->
        run = :erpc.call(b, FlowClusterHelper, :get_run, [flow_id, run_id])
        run && get_in(run, ["nodes", lock_id, "status"]) == "waiting"
      end)

      # Release the lock on MC1 -> MC2's parked run wakes and completes.
      send(holder, :release)

      wait_until(fn ->
        run = :erpc.call(b, FlowClusterHelper, :get_run, [flow_id, run_id])
        run && run["status"] == "completed"
      end)
    end

    test "detects a cross-MC deadlock cycle and fails the closing waiter cleanly", %{b: b} do
      k1 = "deadlock-a-#{System.unique_integer([:positive])}"
      k2 = "deadlock-b-#{System.unique_integer([:positive])}"
      parent = self()

      p1 = FlowClusterHelper.spawn_two_lock_worker(k1, k2, parent, :mc1)
      p2 = :erpc.call(b, FlowClusterHelper, :spawn_two_lock_worker, [k2, k1, parent, :mc2])

      assert_receive {:ready, :mc1, ^p1}, 5_000
      assert_receive {:ready, :mc2, ^p2}, 5_000

      # MC1 waits for k2 (held on MC2).
      send(p1, :acquire_second)
      assert_receive {:waiting, :mc1, ^p1}, 5_000

      # MC2 now tries to take k1 (held on MC1), closing the cross-MC cycle.
      send(p2, :acquire_second)
      assert_receive {:second_result, :mc2, ^p2, {:error, message}}, 5_000
      assert message =~ "Waiting for #{k1} would never end"
      assert message =~ k2

      # Once MC2's failed worker releases k2, MC1 acquires k2 and succeeds.
      send(p2, :release)
      assert_receive {:second_result, :mc1, ^p1, :ok}, 5_000
      send(p1, :release)
    end

    test "detects a 3-MC deadlock ring across three connected MCs", %{b: b, dir: dir} do
      {peer_c, c} = start_peer!(dir, "c")
      on_exit(fn -> stop_peer_safe(peer_c) end)

      # Ensure full mesh between b and c as well.
      assert :erpc.call(b, Node, :connect, [c]) == true

      k1 = "ring-1-#{System.unique_integer([:positive])}"
      k2 = "ring-2-#{System.unique_integer([:positive])}"
      k3 = "ring-3-#{System.unique_integer([:positive])}"
      parent = self()

      p1 = FlowClusterHelper.spawn_two_lock_worker(k1, k2, parent, :mc1)
      p2 = :erpc.call(b, FlowClusterHelper, :spawn_two_lock_worker, [k2, k3, parent, :mc2])
      p3 = :erpc.call(c, FlowClusterHelper, :spawn_two_lock_worker, [k3, k1, parent, :mc3])

      assert_receive {:ready, :mc1, ^p1}, 5_000
      assert_receive {:ready, :mc2, ^p2}, 5_000
      assert_receive {:ready, :mc3, ^p3}, 5_000

      send(p1, :acquire_second)
      assert_receive {:waiting, :mc1, ^p1}, 5_000

      send(p2, :acquire_second)
      assert_receive {:waiting, :mc2, ^p2}, 5_000

      # MC3 closes the 3-node cycle k3 -> k1 -> k2 -> k3.
      send(p3, :acquire_second)
      assert_receive {:second_result, :mc3, ^p3, {:error, message}}, 5_000
      assert message =~ "Waiting for #{k1} would never end"
      assert message =~ k2
      assert message =~ k3

      # Releasing MC3 unblocks MC2, and releasing MC2 unblocks MC1.
      send(p3, :release)
      assert_receive {:second_result, :mc2, ^p2, :ok}, 5_000
      send(p2, :release)
      assert_receive {:second_result, :mc1, ^p1, :ok}, 5_000
      send(p1, :release)
    end

    test "serializes simultaneous cross-MC deadlock races so exactly one fails", %{b: b} do
      k1 = "race-a-#{System.unique_integer([:positive])}"
      k2 = "race-b-#{System.unique_integer([:positive])}"
      parent = self()

      p1 = FlowClusterHelper.spawn_two_lock_worker(k1, k2, parent, :mc1)
      p2 = :erpc.call(b, FlowClusterHelper, :spawn_two_lock_worker, [k2, k1, parent, :mc2])

      assert_receive {:ready, :mc1, ^p1}, 5_000
      assert_receive {:ready, :mc2, ^p2}, 5_000

      # Both try to close the cycle at the exact same moment.
      send(p1, :acquire_second)
      send(p2, :acquire_second)

      assert_receive {:second_result, loser_tag, loser_pid, {:error, message}}, 5_000
      assert message =~ "would never end"

      # Releasing the failed holder unblocks the other side.
      send(loser_pid, :release)

      winner_tag = if loser_tag == :mc1, do: :mc2, else: :mc1
      winner_pid = if loser_tag == :mc1, do: p2, else: p1
      assert_receive {:second_result, ^winner_tag, ^winner_pid, :ok}, 5_000
      send(winner_pid, :release)
    end

    test "automatically releases remote locks and wakes waiters when a peer disconnects", %{
      peer: peer,
      b: b
    } do
      key = "disconnect-lock-#{System.unique_integer([:positive])}"
      parent = self()

      remote_holder = :erpc.call(b, FlowClusterHelper, :spawn_holder, [key, parent, :mc2])
      assert_receive {:held, :mc2, ^remote_holder}, 5_000
      assert Lock.holder(key) == remote_holder

      local_waiter = FlowClusterHelper.spawn_waiter(key, parent, :mc1)
      assert_receive {:waiting, :mc1, ^local_waiter}, 5_000
      refute_receive {:acquired, :mc1, ^local_waiter, _}, 150

      # Disconnect peer MC abruptly: distributed monitor fires :noconnection and local acquires.
      :peer.stop(peer)

      assert_receive {:acquired, :mc1, ^local_waiter, :ok}, 5_000
      assert Lock.holder(key) == local_waiter

      send(local_waiter, :release)
      wait_until(fn -> Lock.holder(key) == nil end)
    end
  end

  describe "cluster-wide HalC2.Flows.Coordinator claims" do
    test "deduplicates claims across MCs and supports release", %{b: b} do
      key = "trigger:evt:#{System.unique_integer([:positive])}"

      refute Coordinator.claimed?(key)
      refute :erpc.call(b, Coordinator, :claimed?, [key])

      assert :ok = Coordinator.claim(key, %{origin: :mc1})

      assert Coordinator.claimed?(key)
      assert :erpc.call(b, Coordinator, :claimed?, [key])

      assert {:error, {:already_claimed, %{node: owner, meta: %{origin: :mc1}}}} =
               :erpc.call(b, Coordinator, :claim, [key, %{origin: :mc2}])

      assert owner == node()

      assert :ok = Coordinator.release(key)
      refute :erpc.call(b, Coordinator, :claimed?, [key])

      assert :ok = :erpc.call(b, Coordinator, :claim, [key, %{origin: :mc2}])
      assert Coordinator.claimed?(key)
    end

    test "allows exactly one winner in a cross-MC concurrent claim race", %{b: b} do
      key = "trigger:race:#{System.unique_integer([:positive])}"

      local_task = Task.async(fn -> FlowClusterHelper.race_claims(key, 10) end)

      remote_task =
        Task.async(fn -> :erpc.call(b, FlowClusterHelper, :race_claims, [key, 10]) end)

      all = Task.await(local_task, 15_000) ++ Task.await(remote_task, 15_000)

      assert Enum.count(all, &(&1 == :ok)) == 1
      assert Enum.count(all, &match?({:error, {:already_claimed, _}}, &1)) == 19
    end
  end

  describe "cluster-wide HalC2.Flows.GitHubPoll leader election, fan-out, and failover" do
    test "polls once per repo, fans out to distinct peer flows, dedupes shared flows, and replicates cursors across failover",
         %{
           peer: peer,
           b: b
         } do
      # Pick two repositories: one where peer `b` is elected leader and one where `node()` is.
      peer_repo_name = find_repo_for_leader(b, [node(), b])
      local_repo_name = find_repo_for_leader(node(), [node(), b])

      peer_repo = "acme/#{peer_repo_name}"
      local_repo = "acme/#{local_repo_name}"
      peer_key = "github.com/#{peer_repo}"
      local_key = "github.com/#{local_repo}"

      issue_at = DateTime.from_unix!(@joined + 60) |> DateTime.to_iso8601()

      peer_issue_101 = %{
        "number" => 101,
        "title" => "Peer repo issue",
        "state" => "open",
        "created_at" => issue_at,
        "updated_at" => issue_at,
        "user" => %{"login" => "alice"},
        "labels" => [],
        "html_url" => "https://github.com/#{peer_repo}/issues/101"
      }

      local_issue_202 = %{
        "number" => 202,
        "title" => "Local repo issue",
        "state" => "open",
        "created_at" => issue_at,
        "updated_at" => issue_at,
        "user" => %{"login" => "bob"},
        "labels" => [],
        "html_url" => "https://github.com/#{local_repo}/issues/202"
      }

      {:ok, issues_agent} =
        Agent.start_link(fn ->
          %{
            peer_key => [peer_issue_101],
            local_key => [local_issue_202]
          }
        end)

      parent = self()
      :ok = FlowClusterHelper.install_fake_github(parent, @joined, issues_agent)

      :ok =
        :erpc.call(b, FlowClusterHelper, :install_fake_github, [
          parent,
          @joined,
          issues_agent
        ])

      # Distinct flows on both MCs watching both repos.
      local_flow_for_peer_repo = FlowClusterHelper.arm_github_flow("Local peer-repo", peer_repo)
      local_flow_for_local_repo = FlowClusterHelper.arm_github_flow("Local own-repo", local_repo)

      peer_flow_for_peer_repo =
        :erpc.call(b, FlowClusterHelper, :arm_github_flow, ["Peer own-repo", peer_repo])

      peer_flow_for_local_repo =
        :erpc.call(b, FlowClusterHelper, :arm_github_flow, ["Peer local-repo", local_repo])

      # Shared-identity flow (same flow_id + node_id on both MCs) watching `peer_repo`.
      shared_flow_id = "shared-gh-#{System.unique_integer([:positive])}"
      shared_node_id = "shared-trig-1"

      FlowClusterHelper.arm_shared_github_flow(
        shared_flow_id,
        shared_node_id,
        "Shared peer-repo",
        peer_repo
      )

      :erpc.call(b, FlowClusterHelper, :arm_shared_github_flow, [
        shared_flow_id,
        shared_node_id,
        "Shared peer-repo",
        peer_repo
      ])

      # Both MCs agree on deterministic leadership.
      assert GitHubPoll.leader(peer_key) == b
      assert :erpc.call(b, FlowClusterHelper, :github_leader, [peer_key]) == b
      assert GitHubPoll.leader(local_key) == node()
      assert :erpc.call(b, FlowClusterHelper, :github_leader, [local_key]) == node()

      # Trigger poll_now on BOTH MCs.
      :ok = GitHubPoll.poll_now()
      :ok = :erpc.call(b, FlowClusterHelper, :github_poll_now, [])

      # Collect all GitHub API polls from the round.
      polls = drain_polls([])

      # Only peer `b` polled `peer_key`, and only `node()` polled `local_key`.
      assert Enum.any?(polls, fn {n, key, _} -> n == b and key == peer_key end)
      refute Enum.any?(polls, fn {n, key, _} -> n == node() and key == peer_key end)

      assert Enum.any?(polls, fn {n, key, _} -> n == node() and key == local_key end)
      refute Enum.any?(polls, fn {n, key, _} -> n == b and key == local_key end)

      # All distinct flows on BOTH leader and non-leader MCs fired via fan-out (no starvation).
      wait_until(fn ->
        length(FlowClusterHelper.runs(local_flow_for_local_repo)) == 1 and
          length(FlowClusterHelper.runs(local_flow_for_peer_repo)) == 1 and
          length(:erpc.call(b, FlowClusterHelper, :runs, [peer_flow_for_peer_repo])) == 1 and
          length(:erpc.call(b, FlowClusterHelper, :runs, [peer_flow_for_local_repo])) == 1
      end)

      # Shared-identity flow fired exactly ONCE across the cluster (on peer `b` leader only).
      wait_until(fn ->
        length(:erpc.call(b, FlowClusterHelper, :runs, [shared_flow_id])) == 1
      end)

      assert FlowClusterHelper.runs(shared_flow_id) == []

      # Disconnect peer `b`: local MC must automatically take over `peer_key` on `:nodedown`
      # WITHOUT calling `poll_now/0`, resume from the replicated cursor, and NOT replay #101.
      :peer.stop(peer)

      local_node = node()
      assert_receive {:github_poll, ^local_node, ^peer_key, _endpoint}, 5_000
      assert GitHubPoll.leader(peer_key) == local_node

      # Drain failover poll and ensure GitHubPoll finished processing failover.
      failover_polls = drain_polls([])
      refute Enum.any?(failover_polls, fn {_n, key, _} -> key == local_key end)
      _ = :sys.get_state(GitHubPoll)

      # Issue #101 was NOT replayed after failover on either distinct or shared flow!
      assert length(FlowClusterHelper.runs(local_flow_for_peer_repo)) == 1
      assert FlowClusterHelper.runs(shared_flow_id) == []

      # Now open a brand-new issue #102 after failover: local MC (the new leader) must fire it!
      issue_102_at = DateTime.from_unix!(@joined + 120) |> DateTime.to_iso8601()

      peer_issue_102 = %{
        "number" => 102,
        "title" => "Post-failover issue",
        "state" => "open",
        "created_at" => issue_102_at,
        "updated_at" => issue_102_at,
        "user" => %{"login" => "carol"},
        "labels" => [],
        "html_url" => "https://github.com/#{peer_repo}/issues/102"
      }

      Agent.update(issues_agent, fn map ->
        Map.put(map, peer_key, [peer_issue_101, peer_issue_102])
      end)

      :ok = GitHubPoll.poll_now()

      wait_until(fn ->
        length(FlowClusterHelper.runs(local_flow_for_peer_repo)) == 2 and
          length(FlowClusterHelper.runs(shared_flow_id)) == 1
      end)
    end

    test "leader fetches label events when only a non-leader peer listens for labelled", %{b: b} do
      peer_repo_name = find_repo_for_leader(b, [node(), b])
      peer_repo = "acme/#{peer_repo_name}"
      peer_key = "github.com/#{peer_repo}"

      issue_at = DateTime.from_unix!(@joined + 60) |> DateTime.to_iso8601()

      issues_by_repo = %{
        peer_key => [
          %{
            "number" => 301,
            "title" => "Labelled issue",
            "state" => "open",
            "created_at" => issue_at,
            "updated_at" => issue_at,
            "user" => %{"login" => "alice"},
            "labels" => [%{"name" => "bug"}],
            "html_url" => "https://github.com/#{peer_repo}/issues/301"
          }
        ]
      }

      events_by_issue = %{
        {peer_key, 301} => [
          %{
            "id" => 9001,
            "event" => "labeled",
            "created_at" => issue_at,
            "label" => %{"name" => "bug"}
          }
        ]
      }

      parent = self()

      :ok =
        FlowClusterHelper.install_fake_github(parent, @joined, issues_by_repo,
          events_by_issue: events_by_issue
        )

      :ok =
        :erpc.call(b, FlowClusterHelper, :install_fake_github, [
          parent,
          @joined,
          issues_by_repo,
          [events_by_issue: events_by_issue]
        ])

      # Peer leader only listens to "opened"; non-leader local MC listens to "labelled".
      _peer_opened =
        :erpc.call(b, FlowClusterHelper, :arm_github_flow, ["Peer opened", peer_repo, ["opened"]])

      local_labelled =
        FlowClusterHelper.arm_github_flow("Local labelled", peer_repo, ["labelled"])

      :ok = :erpc.call(b, FlowClusterHelper, :github_poll_now, [])

      wait_until(fn ->
        length(FlowClusterHelper.runs(local_labelled)) == 1
      end)

      polls = drain_polls([])

      assert Enum.any?(polls, fn {n, key, ep} ->
               n == b and key == peer_key and ep =~ "/events?"
             end)

      refute Enum.any?(polls, fn {n, key, _} -> n == node() and key == peer_key end)
    end

    test "clears triggerError immediately when leadership is ceded on :nodeup", %{b: b} do
      peer_repo_name = find_repo_for_leader(b, [node(), b])
      peer_repo = "acme/#{peer_repo_name}"
      peer_key = "github.com/#{peer_repo}"

      parent = self()

      :ok =
        FlowClusterHelper.install_fake_github(parent, @joined, %{}, error: "GitHub is down")

      :ok = :erpc.call(b, FlowClusterHelper, :install_fake_github, [parent, @joined, %{}])

      # Initially only local MC watches `peer_repo`, so local MC is leader and records an error.
      local_flow = FlowClusterHelper.arm_github_flow("Local error flow", peer_repo)
      assert GitHubPoll.leader(peer_key) == node()

      :ok = GitHubPoll.poll_now()
      assert FlowClusterHelper.flow_trigger_error(local_flow) =~ "GitHub is down"

      # Peer `b` now arms `peer_repo` and takes leadership. When `:nodeup` triggers
      # `refresh_leadership/1`, local MC must clear `triggerError` immediately without polling.
      _peer_flow =
        :erpc.call(b, FlowClusterHelper, :arm_github_flow, ["Peer takes over", peer_repo])

      assert GitHubPoll.leader(peer_key) == b

      send(Process.whereis(GitHubPoll), {:nodeup, b})
      _ = :sys.get_state(GitHubPoll)

      assert FlowClusterHelper.flow_trigger_error(local_flow) == nil
    end

    # Regression (Finding 1): if peer fan-out fails (e.g. peer returns :rearmed because a
    # peer flow's settings are being updated), leader must withhold cursor and ETag
    # advancement so the next quiet poll retries delivery instead of dropping the event.
    test "withholds cursor and ETag advancement on peer fan-out failure so the missed event is retried",
         %{b: b} do
      local_repo_name = find_repo_for_leader(node(), [node(), b])
      local_repo = "acme/#{local_repo_name}"
      local_key = "github.com/#{local_repo}"

      issues_agent = start_supervised!({Agent, fn -> %{} end})
      parent = self()

      :ok =
        FlowClusterHelper.install_fake_github(parent, @joined, issues_agent, etag: true)

      :ok =
        :erpc.call(b, FlowClusterHelper, :install_fake_github, [
          parent,
          @joined,
          issues_agent,
          [etag: true]
        ])

      local_flow = FlowClusterHelper.arm_github_flow("Leader opened", local_repo, ["opened"])

      peer_flow =
        :erpc.call(b, FlowClusterHelper, :arm_github_flow, [
          "Peer rearming",
          local_repo,
          ["commented"]
        ])

      peer_node_id = :erpc.call(b, FlowClusterHelper, :github_trigger_node, [peer_flow])

      # Initial quiet poll establishes baseline cursor and ETag.
      :ok = GitHubPoll.poll_now()
      baseline_watch = FlowClusterHelper.github_watch(local_key)
      assert baseline_watch != nil

      # Hold peer's Live mid-rearm while its committed config switches to ["opened"].
      _holder =
        :erpc.call(b, FlowClusterHelper, :hold_rearm, [
          peer_flow,
          peer_node_id,
          %{"repository" => local_repo, "events" => ["opened"]},
          parent
        ])

      assert_receive {:rearm_held, holder}, 5_000

      opened_at = DateTime.from_unix!(@joined + 60) |> DateTime.to_iso8601()

      issue = %{
        "number" => 401,
        "title" => "Retried across peer failure",
        "body" => "",
        "html_url" => "https://github.com/#{local_repo}/issues/401",
        "state" => "open",
        "labels" => [],
        "user" => %{"login" => "octocat"},
        "created_at" => opened_at,
        "updated_at" => opened_at
      }

      Agent.update(issues_agent, &Map.put(&1, local_key, [issue]))

      # Poll 1: leader delivers locally, peer returns :rearmed -> leader holds cursor & ETag.
      :ok = GitHubPoll.poll_now()

      wait_until(fn -> length(FlowClusterHelper.runs(local_flow)) == 1 end)
      assert :erpc.call(b, FlowClusterHelper, :runs, [peer_flow]) == []
      assert FlowClusterHelper.github_watch(local_key) == baseline_watch

      # Resume peer's Live so the rearm completes, without adding any new GitHub issues.
      send(holder, {:resume, parent})
      assert_receive :rearm_resumed, 5_000

      # Poll 2 (no new issues on GitHub): because cursor & ETag were held back, leader
      # re-reads #401, local receipt prevents a duplicate local run, and peer receives #401.
      :ok = GitHubPoll.poll_now()

      wait_until(fn ->
        length(:erpc.call(b, FlowClusterHelper, :runs, [peer_flow])) == 1
      end)

      assert length(FlowClusterHelper.runs(local_flow)) == 1
      assert FlowClusterHelper.github_watch(local_key)["issues"]["at"] == @joined + 60

      assert :erpc.call(b, FlowClusterHelper, :github_watch, [local_key])["issues"]["at"] ==
               @joined + 60
    end

    # Regression (Finding 3): a follower-only "labelled" pending event (constructed with a
    # bare item when its issue is outside the current issues window) must be enriched by
    # the leader before fan-out.
    test "enriches pending labelled events for follower-only labelled listeners before fan-out",
         %{b: b} do
      peer_repo_name = find_repo_for_leader(b, [node(), b])
      peer_repo = "acme/#{peer_repo_name}"
      peer_key = "github.com/#{peer_repo}"

      created_at = DateTime.from_unix!(@joined - 3600) |> DateTime.to_iso8601()
      labelled_at = DateTime.from_unix!(@joined + 60) |> DateTime.to_iso8601()

      issue = %{
        "number" => 302,
        "title" => "Pending enriched issue",
        "body" => "Needs full item details",
        "html_url" => "https://github.com/#{peer_repo}/issues/302",
        "state" => "open",
        "labels" => [%{"name" => "bug"}],
        "user" => %{"login" => "octocat"},
        "created_at" => created_at,
        "updated_at" => labelled_at
      }

      label_event = %{
        "id" => 9002,
        "event" => "labeled",
        "label" => %{"name" => "bug"},
        "created_at" => labelled_at
      }

      issues_agent = start_supervised!({Agent, fn -> %{peer_key => [issue]} end})

      events_agent =
        start_supervised!(
          {Agent, fn -> %{{peer_key, 302} => {:error, "transient events error"}} end},
          id: :pending_events_agent
        )

      parent = self()

      api_opts = [
        etag: true,
        events_by_issue: events_agent,
        issues_by_number: %{{peer_key, 302} => issue}
      ]

      :ok = FlowClusterHelper.install_fake_github(parent, @joined, issues_agent, api_opts)

      :ok =
        :erpc.call(b, FlowClusterHelper, :install_fake_github, [
          parent,
          @joined,
          issues_agent,
          api_opts
        ])

      _peer_opened =
        :erpc.call(b, FlowClusterHelper, :arm_github_flow, [
          "Leader opened",
          peer_repo,
          ["opened"]
        ])

      local_labelled =
        FlowClusterHelper.arm_github_flow("Follower labelled", peer_repo, ["labelled"])

      # Poll 1: leader sees #302 in /issues?, fails reading /issues/302/events, and keeps #302 pending.
      :ok = :erpc.call(b, FlowClusterHelper, :github_poll_now, [])
      assert FlowClusterHelper.runs(local_labelled) == []
      _ = drain_polls([])

      # Poll 2: #302 is no longer in the /issues? window (so labels/5 builds a bare item),
      # while /issues/302/events now returns the label event. Leader must enrich #302 via
      # /issues/302 before fanning out to the follower.
      Agent.update(issues_agent, &Map.put(&1, peer_key, []))
      Agent.update(events_agent, &Map.put(&1, {peer_key, 302}, [label_event]))
      :ok = :erpc.call(b, FlowClusterHelper, :github_poll_now, [])

      wait_until(fn ->
        match?(
          %{"last" => text} when is_binary(text),
          FlowClusterHelper.flow_state(local_labelled)
        )
      end)

      assert %{"last" => text} = FlowClusterHelper.flow_state(local_labelled)
      assert text =~ "Issue #302"
      assert text =~ "Pending enriched issue"

      polls = drain_polls([])

      assert Enum.any?(polls, fn {n, key, ep} ->
               n == b and key == peer_key and String.ends_with?(ep, "/issues/302")
             end)

      refute Enum.any?(polls, fn {n, key, _} -> n == node() and key == peer_key end)
    end

    # Regression (Finding 4): leader must honor the shortest polling interval across
    # itself and its followers so a follower with a shorter `everyMinutes` is not starved.
    test "leader polls at the shortest everyMinutes cadence across itself and its followers",
         %{b: b} do
      local_repo_name = find_repo_for_leader(node(), [node(), b])
      local_repo = "acme/#{local_repo_name}"
      local_key = "github.com/#{local_repo}"

      parent = self()
      :ok = FlowClusterHelper.install_fake_github(parent, @joined, %{})
      :ok = :erpc.call(b, FlowClusterHelper, :install_fake_github, [parent, @joined, %{}])

      _local_slow =
        FlowClusterHelper.arm_github_flow("Leader slow", local_repo, ["opened"],
          every_minutes: 60
        )

      peer_fast =
        :erpc.call(b, FlowClusterHelper, :arm_github_flow, [
          "Follower fast",
          local_repo,
          ["opened"],
          [every_minutes: 1]
        ])

      # First poll sets state.polled[local_key].
      :ok = GitHubPoll.poll_now()
      _ = drain_polls([])

      # 90s elapsed: past follower's 1-minute cadence, well below leader's 60-minute cadence.
      :ok = FlowClusterHelper.backdate_github_polled(local_key, 90_000)
      :ok = FlowClusterHelper.github_tick()

      polls = drain_polls([])
      assert Enum.any?(polls, fn {n, key, _} -> n == node() and key == local_key end)

      # Once the fast follower is disabled, 90s is no longer due under the leader's 60-minute cadence.
      :ok = :erpc.call(b, FlowClusterHelper, :disable_flow, [peer_fast])
      :ok = FlowClusterHelper.backdate_github_polled(local_key, 90_000)
      :ok = FlowClusterHelper.github_tick()

      polls_after = drain_polls([])
      refute Enum.any?(polls_after, fn {n, key, _} -> n == node() and key == local_key end)
    end
  end

  describe "cluster-wide HalC2.Flows.scheduled/2 deduplication" do
    test "deduplicates the same scheduled slot across MCs even with different local fire_key timestamps",
         %{b: b} do
      flow_id = "shared-sched-#{System.unique_integer([:positive])}"
      node_id = "sched-node-1"

      FlowClusterHelper.arm_schedule_flow(flow_id, node_id, "Shared schedule")
      :erpc.call(b, FlowClusterHelper, :arm_schedule_flow, [flow_id, node_id, "Shared schedule"])

      slot = "2026-12-17T09:00:00.000Z"

      task_a = %{
        "id" => "task-1",
        "flow" => %{"flowId" => flow_id, "nodeId" => node_id},
        "schedule" => %{"type" => "fixed_time", "timeOfDay" => "09:00", "weekdays" => []},
        "nextRunAt" => slot
      }

      # Equivalent slot formatted with timezone offset + different local firing ms in fire_key.
      task_b = Map.put(task_a, "nextRunAt", "2026-12-17T10:00:00+01:00")

      fire_key_a = "task-1:1765962000012:scheduled"
      fire_key_b = "task-1:1765962000089:scheduled"

      local_task = Task.async(fn -> FlowClusterHelper.fire_scheduled(task_a, fire_key_a) end)

      remote_task =
        Task.async(fn ->
          :erpc.call(b, FlowClusterHelper, :fire_scheduled, [task_b, fire_key_b])
        end)

      assert_one_ran(local_task, remote_task)

      local_runs = FlowClusterHelper.runs(flow_id)
      peer_runs = :erpc.call(b, FlowClusterHelper, :runs, [flow_id])

      assert length(local_runs) + length(peer_runs) == 1
    end

    test "deduplicates webhook runs only when an external webhookKey is present", %{b: b} do
      flow_id = "shared-hook-#{System.unique_integer([:positive])}"
      node_id = "hook-node-1"

      FlowClusterHelper.arm_schedule_flow(flow_id, node_id, "Shared webhook")
      :erpc.call(b, FlowClusterHelper, :arm_schedule_flow, [flow_id, node_id, "Shared webhook"])

      # 1. With an external webhookKey, only one MC executes the flow.
      deduped_task = %{
        "id" => "hook-1",
        "flow" => %{"flowId" => flow_id, "nodeId" => node_id},
        "schedule" => %{"type" => "webhook"},
        "webhookPrompt" => "Deploy build 42",
        "webhookKey" => "ext-delivery-42"
      }

      local_t =
        Task.async(fn ->
          FlowClusterHelper.fire_scheduled(deduped_task, "hook-1:1001:webhook:local-uuid-a")
        end)

      remote_t =
        Task.async(fn ->
          :erpc.call(b, FlowClusterHelper, :fire_scheduled, [
            deduped_task,
            "hook-1:1002:webhook:local-uuid-b"
          ])
        end)

      assert_one_ran(local_t, remote_t)

      assert length(FlowClusterHelper.runs(flow_id)) +
               length(:erpc.call(b, FlowClusterHelper, :runs, [flow_id])) == 1

      # 2. Without an external webhookKey (local UUID delivery only), cluster claiming is skipped.
      local_only_task = Map.delete(deduped_task, "webhookKey")

      assert {:ok, <<_::binary>>} =
               FlowClusterHelper.fire_scheduled(
                 local_only_task,
                 "hook-1:2001:webhook:local-uuid-c"
               )

      assert {:ok, <<_::binary>>} =
               :erpc.call(b, FlowClusterHelper, :fire_scheduled, [
                 local_only_task,
                 "hook-1:2002:webhook:local-uuid-d"
               ])

      assert length(FlowClusterHelper.runs(flow_id)) +
               length(:erpc.call(b, FlowClusterHelper, :runs, [flow_id])) == 3
    end

    # Regression (Finding 2): interval tasks store `everyMs` and each MC computes its own
    # millisecond `nextRunAt` from local `DateTime.utc_now/0`; both MCs must quantize into
    # the same interval bucket so only one MC runs per interval.
    test "deduplicates interval schedules across MCs with different millisecond nextRunAt values",
         %{b: b} do
      flow_id = "shared-interval-#{System.unique_integer([:positive])}"
      node_id = "interval-node-1"

      FlowClusterHelper.arm_schedule_flow(flow_id, node_id, "Shared interval")
      :erpc.call(b, FlowClusterHelper, :arm_schedule_flow, [flow_id, node_id, "Shared interval"])

      task_a = %{
        "id" => "interval-1",
        "flow" => %{"flowId" => flow_id, "nodeId" => node_id},
        "schedule" => %{"type" => "interval", "everyMs" => 900_000},
        "nextRunAt" => "2026-12-17T12:45:00.120Z"
      }

      task_b = Map.put(task_a, "nextRunAt", "2026-12-17T12:45:17.845Z")

      local_task =
        Task.async(fn ->
          FlowClusterHelper.fire_scheduled(task_a, "interval-1:1797511500120:scheduled")
        end)

      remote_task =
        Task.async(fn ->
          :erpc.call(b, FlowClusterHelper, :fire_scheduled, [
            task_b,
            "interval-1:1797511517845:scheduled"
          ])
        end)

      assert_one_ran(local_task, remote_task)

      local_runs = FlowClusterHelper.runs(flow_id)
      peer_runs = :erpc.call(b, FlowClusterHelper, :runs, [flow_id])

      assert length(local_runs) + length(peer_runs) == 1
    end
  end

  # Two MCs fired one schedule: one names the run it made, the other says it was claimed.
  defp assert_one_ran(local, remote) do
    answers = for task <- [local, remote], do: Task.await(task, 15_000)
    assert Enum.count(answers, &(&1 == {:ok, nil})) == 1
    assert [{:ok, <<_::binary>>}] = answers -- [{:ok, nil}]
  end

  defp find_repo_for_leader(wanted, candidates) do
    Enum.find_value(1..500, fn n ->
      name = "repo-#{n}"
      if Coordinator.leader("github.com/acme/#{name}", candidates) == wanted, do: name
    end) || flunk("could not find repo electing #{inspect(wanted)}")
  end

  defp drain_polls(acc) do
    receive do
      {:github_poll, n, key, endpoint} -> drain_polls([{n, key, endpoint} | acc])
    after
      100 -> Enum.reverse(acc)
    end
  end
end
