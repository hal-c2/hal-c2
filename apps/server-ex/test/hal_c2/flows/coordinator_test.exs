defmodule HalC2.Flows.CoordinatorTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias HalC2.Flows
  alias HalC2.Flows.Coordinator

  setup do
    start_supervised!(Coordinator)
    :ok
  end

  describe "standalone claim/2, claimed?/1, and release/1" do
    test "claims a key once and rejects duplicates until released" do
      assert Node.list() == []
      refute Coordinator.claimed?("evt:1")

      assert :ok = Coordinator.claim("evt:1", %{flow_id: "f1"})
      assert Coordinator.claimed?("evt:1")

      assert {:error, {:already_claimed, %{node: owner, meta: %{flow_id: "f1"}}}} =
               Coordinator.claim("evt:1", %{flow_id: "f2"})

      assert owner == node()

      assert :ok = Coordinator.release("evt:1")
      refute Coordinator.claimed?("evt:1")
      assert :ok = Coordinator.claim("evt:1", %{flow_id: "f2"})
    end

    test "expires claims after their ttl_ms" do
      assert :ok = Coordinator.claim("evt:ttl", ttl_ms: 20, meta: %{n: 1})
      assert Coordinator.claimed?("evt:ttl")

      Process.sleep(30)

      refute Coordinator.claimed?("evt:ttl")
      assert :ok = Coordinator.claim("evt:ttl", ttl_ms: 5_000, meta: %{n: 2})
      assert Coordinator.claimed?("evt:ttl")
    end

    test "serializes concurrent local claims so exactly one wins" do
      results =
        1..20
        |> Task.async_stream(fn i -> Coordinator.claim("evt:concurrent", %{worker: i}) end,
          max_concurrency: 20
        )
        |> Enum.map(fn {:ok, res} -> res end)

      assert Enum.count(results, &(&1 == :ok)) == 1
      assert Enum.count(results, &match?({:error, {:already_claimed, _}}, &1)) == 19
    end
  end

  describe "reduce_peer_claims/1" do
    test "continues scanning past timeout errors and returns a peer claim if another peer holds it" do
      claim = %{node: :c@host, meta: %{source: :slack}, claimed_at: 1234}

      assert {:claimed, ^claim} =
               Coordinator.reduce_peer_claims([
                 {:error, {:erpc, :timeout}},
                 {:ok, claim}
               ])

      assert {:claimed, ^claim} =
               Coordinator.reduce_peer_claims([
                 {:ok, nil},
                 {:error, {:erpc, :timeout}},
                 {:error, {:erpc, :noconnection}},
                 {:ok, claim}
               ])
    end

    test "returns :timeout when a peer timed out and no other peer holds the claim" do
      assert :timeout ==
               Coordinator.reduce_peer_claims([
                 {:error, {:erpc, :timeout}},
                 {:ok, nil}
               ])
    end

    test "ignores absent peers (:noconnection, :undef, :noproc) and returns :none" do
      assert :none ==
               Coordinator.reduce_peer_claims([
                 {:ok, nil},
                 {:error, {:erpc, :noconnection}},
                 {:error, {:exception, :undef, []}},
                 {:exit, {:exception, :noproc}}
               ])
    end
  end

  describe "Flows.fire_claimed/4" do
    test "returns :ok silently on :already_claimed without firing" do
      trigger = %{node_id: "n1", key: "slack:evt-1"}
      fired = :ets.new(:fired, [:set])

      log =
        capture_log(fn ->
          assert :ok =
                   Flows.fire_claimed("flow-1", trigger, :slack,
                     peers: [:peer@host],
                     claim: fn _key, _meta ->
                       {:error, {:already_claimed, %{node: :peer@host}}}
                     end,
                     fire: fn _, _ ->
                       :ets.insert(fired, {:called, true})
                       {:ok, "run-1"}
                     end
                   )
        end)

      refute log =~ trigger.key
      assert :ets.tab2list(fired) == []
    end

    test "logs a warning and returns the error on non-already_claimed claim failures" do
      trigger = %{node_id: "n1", key: "alert:evt-2"}

      for reason <- [:timeout, :aborted] do
        log =
          capture_log(fn ->
            assert {:error, ^reason} =
                     Flows.fire_claimed("flow-1", trigger, :alert,
                       peers: [:peer@host],
                       claim: fn _key, _meta -> {:error, reason} end,
                       fire: fn _, _ -> flunk("must not fire when claim fails with #{reason}") end
                     )
          end)

        assert log =~ "Could not coordinate alert trigger"
        assert log =~ inspect(reason)
      end
    end

    test "releases the Coordinator claim and logs a warning if Live.fire exits" do
      trigger = %{node_id: "n1", key: "slack:evt-exit"}
      claim_key = "flow:flow-exit:slack:evt-exit"

      log =
        capture_log(fn ->
          assert {:error, {:exit, :noproc}} =
                   Flows.fire_claimed("flow-exit", trigger, :slack,
                     peers: [:peer@host],
                     claim: fn key, meta -> Coordinator.claim(key, meta) end,
                     release: &Coordinator.release/1,
                     fire: fn _, _ -> exit(:noproc) end
                   )
        end)

      refute Coordinator.claimed?(claim_key)
      assert log =~ "exited before taking trigger"
      assert log =~ "no process"
    end
  end

  describe "rendezvous hashing leader/2 and leader?/2" do
    test "returns nil for an empty candidate list" do
      assert Coordinator.leader("github.com/acme/repo", []) == nil
      refute Coordinator.leader?("github.com/acme/repo", [])
    end

    test "is deterministic and independent of candidate ordering and duplicates" do
      nodes = [:a@host, :b@host, :c@host]
      winner = Coordinator.leader("github.com/acme/repo", nodes)
      assert winner in nodes

      for perm <- [
            [:c@host, :a@host, :b@host],
            [:b@host, :c@host, :a@host],
            [:a@host, :a@host, :b@host, :c@host]
          ] do
        assert Coordinator.leader("github.com/acme/repo", perm) == winner
      end
    end

    test "only moves keys whose leader left when a node disconnects" do
      nodes = [:a@host, :b@host, :c@host]
      remaining = [:a@host, :c@host]

      for n <- 1..50 do
        key = "github.com/acme/repo-#{n}"
        before = Coordinator.leader(key, nodes)
        after_leave = Coordinator.leader(key, remaining)

        if before == :b@host do
          assert after_leave in remaining
        else
          assert after_leave == before
        end
      end
    end

    test "elects this node when it is the sole candidate" do
      assert Coordinator.leader("github.com/acme/solo", [node()]) == node()
      assert Coordinator.leader?("github.com/acme/solo", [node()])
    end
  end
end
