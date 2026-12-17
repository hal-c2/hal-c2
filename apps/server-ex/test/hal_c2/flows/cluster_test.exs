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

  describe "cluster-wide HalC2.Flows.GitHubPoll leader election and failover" do
    test "elects one MC per repository and fails over automatically on leader disconnect", %{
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

      issues_by_repo = %{
        peer_key => [
          %{
            "number" => 101,
            "title" => "Peer repo issue",
            "state" => "open",
            "created_at" => issue_at,
            "updated_at" => issue_at,
            "user" => %{"login" => "alice"},
            "labels" => [],
            "html_url" => "https://github.com/#{peer_repo}/issues/101"
          }
        ],
        local_key => [
          %{
            "number" => 202,
            "title" => "Local repo issue",
            "state" => "open",
            "created_at" => issue_at,
            "updated_at" => issue_at,
            "user" => %{"login" => "bob"},
            "labels" => [],
            "html_url" => "https://github.com/#{local_repo}/issues/202"
          }
        ]
      }

      parent = self()
      :ok = FlowClusterHelper.install_fake_github(parent, @joined, issues_by_repo)

      :ok =
        :erpc.call(b, FlowClusterHelper, :install_fake_github, [
          parent,
          @joined,
          issues_by_repo
        ])

      # Arm both repos on BOTH MCs.
      local_flow_for_peer_repo = FlowClusterHelper.arm_github_flow("Local peer-repo", peer_repo)
      local_flow_for_local_repo = FlowClusterHelper.arm_github_flow("Local own-repo", local_repo)

      peer_flow_for_peer_repo =
        :erpc.call(b, FlowClusterHelper, :arm_github_flow, ["Peer own-repo", peer_repo])

      peer_flow_for_local_repo =
        :erpc.call(b, FlowClusterHelper, :arm_github_flow, ["Peer local-repo", local_repo])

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

      # Each leader fired its own flow run; the non-leader did not.
      wait_until(fn ->
        length(FlowClusterHelper.runs(local_flow_for_local_repo)) == 1 and
          length(:erpc.call(b, FlowClusterHelper, :runs, [peer_flow_for_peer_repo])) == 1
      end)

      assert FlowClusterHelper.runs(local_flow_for_peer_repo) == []
      assert :erpc.call(b, FlowClusterHelper, :runs, [peer_flow_for_local_repo]) == []

      # Disconnect peer `b`: local MC must automatically take over `peer_key` on `:nodedown`
      # WITHOUT calling `poll_now/0`, and must NOT needlessly re-poll `local_key`.
      :peer.stop(peer)

      local_node = node()
      assert_receive {:github_poll, ^local_node, ^peer_key, _endpoint}, 5_000
      assert GitHubPoll.leader(peer_key) == local_node

      wait_until(fn ->
        length(FlowClusterHelper.runs(local_flow_for_peer_repo)) == 1
      end)

      failover_polls = drain_polls([])
      refute Enum.any?(failover_polls, fn {_n, key, _} -> key == local_key end)
    end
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
