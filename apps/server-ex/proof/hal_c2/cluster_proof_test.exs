defmodule HalC2.ClusterProofTest do
  # Members gossiping their member table, between two or three MCs: casts in any order,
  # lost when the receiving cluster process is down, connections dropping, cluster
  # processes crashing and reloading their table, version changes and clocks that
  # disagree. prop/hal_c2/cluster_prop_test.exs runs the code as one MC; this explores
  # every interleaving between MCs up to the bounds.
  @names "names an MC or where it keeps its files; the model names MCs by id"
  @words "words for a refusal; no part of the table"
  @reads "reads the table; changes nothing"
  @off "an MC booted without distribution never clusters; the model's MCs all do"
  @address "which address and port reach a member; the model connects members by id"
  @task "Discovery's bookkeeping of the connection attempt it runs; connect models the attempt"
  @offline "how long a member has failed, for clients; an offline member is still tried, as connect is"
  @settings "carries shared settings, no part of the table; settings_shared.maude models it"

  use HalC2.Proof,
    model: "cluster.maude",
    module: "CLUSTER",
    check: "CLUSTER-PROPS",
    # Its widest search takes under two minutes alone, and four times that or more on a CI runner.
    timeout: 900_000,
    code: [
      {:exports, HalC2.Cluster},
      {:messages, HalC2.Cluster},
      {:state, HalC2.Cluster},
      {:exports, HalC2.Cluster.Distribution},
      {:exports, HalC2.Cluster.Discovery},
      {:messages, HalC2.Cluster.Discovery},
      {:exports, HalC2.Cluster.Epmd}
    ],
    covers: %{
      "HalC2.Cluster.start_link/1" => "restart",
      "HalC2.Cluster.version_changed/0" => "version-changed",
      "HalC2.Cluster.peers/0" => "connect",
      "HalC2.Cluster.admit/1" => "admit",
      "HalC2.Cluster.remove/1" => "remove",
      # Off is a removal that the table keeps listing, on an admission from what it kept.
      "HalC2.Cluster.switch/2" => ~w(admit remove),
      "HalC2.Cluster handle_call {:switch, _, _}" => ~w(admit remove),
      "HalC2.Cluster.reconnect/1" => "connect",
      "HalC2.Cluster.join/1" => ~w(admit merge),
      "HalC2.Cluster.merge/3" => ~w(merge mergeE),
      "HalC2.Cluster.stamp/1" => "stamp",
      "HalC2.Cluster.member?/1" => "member",
      "HalC2.Cluster.verify_peer/3" => ~w(connect present),
      "HalC2.Cluster handle_call :peers" => "connect",
      "HalC2.Cluster handle_call {:admit, _}" => "admit",
      "HalC2.Cluster handle_call {:joined, _, _, _}" => "merge",
      "HalC2.Cluster handle_call {:remove, _}" => "remove",
      "HalC2.Cluster handle_cast {:merge, _}" => "merge",
      "HalC2.Cluster handle_cast :version_changed" => "version-changed",
      "HalC2.Cluster handle_info {:nodeup, _}" => "nodeup",
      "HalC2.Cluster handle_info :gossip" => "gossip",
      "HalC2.Cluster.Distribution.start/2" => "restart",
      "HalC2.Cluster.Distribution.connected/0" => ~w(broadcast gossip cut),
      "HalC2.Cluster.Distribution.disconnect/1" => "cut",
      "HalC2.Cluster.Distribution.allow/1" => "present",
      "HalC2.Cluster.Distribution.send/2" => "send",
      "HalC2.Cluster.Distribution.version_changed/1" => "version-changed",
      "HalC2.Cluster.Discovery.poll/0" => "connect",
      "HalC2.Cluster.Discovery.connect/3" => "connect",
      "HalC2.Cluster.Discovery handle_info :poll" => "connect",
      "HalC2.Cluster.Discovery.reconnect/1" => "connect",
      "HalC2.Cluster.Discovery handle_call {:reconnect, _}" => "connect",
      "HalC2.Cluster state :members" => "mc"
    },
    abstracts: %{
      "HalC2.Cluster state :dir" => @names,
      "HalC2.Cluster state :id" => @names,
      "HalC2.Cluster state :fingerprint" => @names,
      "HalC2.Cluster state :off" => @off,
      "HalC2.Cluster state :gossip" =>
        "the timer of the next gossip, kept so an update in place starts one; the model gossips at any time",
      "HalC2.Cluster state :transport" =>
        "which module carries the casts, a fake in tests; the model's links and channels are the real one",
      "HalC2.Cluster.dist_port/0" => @names,
      "HalC2.Cluster.dir/1" => @names,
      "HalC2.Cluster.host/1" => @names,
      "HalC2.Cluster.mc_name/1" => @names,
      "HalC2.Cluster.fingerprint/1" => @names,
      "HalC2.Cluster.status/0" => @reads,
      "HalC2.Cluster.off?/1" =>
        "reads offAt, which marks a removal as a switch-off and decides no membership",
      "HalC2.Cluster.Discovery.offline/0" => @reads,
      "HalC2.Cluster.Discovery handle_call :offline" => @reads,
      "HalC2.Cluster.Discovery.settle/3" => @offline,
      "HalC2.Cluster.Discovery.offline/3" => @offline,
      "HalC2.Cluster handle_call :status" => @reads,
      "HalC2.Cluster handle_call :fingerprint" => @reads,
      "HalC2.Cluster.removed?/1" => @reads,
      "HalC2.Cluster handle_call {:removed?, _}" => @reads,
      "HalC2.Cluster handle_call :entry" =>
        "describes this MC to an inviter, whose admit takes it; changes nothing",
      "HalC2.Cluster.invite/1" => "makes a cluster-only invite; changes no table",
      "HalC2.Cluster.read_invite/1" => "reads an invite's link; changes nothing",
      "HalC2.Cluster.join_challenge/1" => "cluster_join.maude models the join handshake",
      "HalC2.Cluster.join_admit/1" => "cluster_join.maude models the join handshake",
      "HalC2.Cluster handle_call :identity" => "reads this MC's key for the join handshake",
      "HalC2.Cluster handle_call {:join_admit, _}" =>
        "cluster_join.maude models the join handshake",
      "HalC2.Cluster.describe/1" => @words,
      "HalC2.Cluster.reason/1" => @words,
      "HalC2.Cluster.detail/1" => @words,
      "HalC2.Cluster handle_call _" => @off,
      "HalC2.Cluster handle_cast _" => @off,
      "HalC2.Cluster.share_settings/0" => @settings,
      "HalC2.Cluster handle_cast :share_settings" => @settings,
      "HalC2.Cluster handle_cast {:settings, _, _}" => @settings,
      "HalC2.Cluster handle_info {:nodedown, _}" =>
        "does nothing; the connection dropping is disconnect",
      "HalC2.Cluster.Discovery.start_link/1" => "starts the process connect stands for",
      "HalC2.Cluster.Discovery.behaviour_info/1" => @address,
      "HalC2.Cluster.Discovery.candidates/3" => @address,
      "HalC2.Cluster.Discovery.resolve/1" => @address,
      "HalC2.Cluster.Discovery handle_info {_, _}" => @task,
      "HalC2.Cluster.Discovery handle_info {:DOWN, _, :process, _, _}" => @task,
      "HalC2.Cluster.Discovery handle_info {:EXIT, _, _}" => @task,
      "HalC2.Cluster.Epmd.start_link/0" => @address,
      "HalC2.Cluster.Epmd.register_node/2" => @address,
      "HalC2.Cluster.Epmd.register_node/3" => @address,
      "HalC2.Cluster.Epmd.listen_port_please/2" => @address,
      "HalC2.Cluster.Epmd.port_please/2" => @address,
      "HalC2.Cluster.Epmd.port_please/3" => @address,
      "HalC2.Cluster.Epmd.names/1" => @address,
      "HalC2.Cluster.Epmd.address_please/3" => @address,
      "HalC2.Cluster.Epmd.listen_port/0" => @address,
      "HalC2.Cluster.Epmd.put_listen_port/1" => @address,
      "HalC2.Cluster.Epmd.put/3" => @address,
      "HalC2.Cluster.Epmd.forget/1" => @address,
      "HalC2.Cluster.Epmd.lookup/1" => @address
    },
    environment: %{
      "crash" => "a cluster process dies, and its mailbox with it; its connections stay",
      "disconnect" =>
        "a connection drops and loses the casts in flight on it; a cast already in a mailbox is the one commit's sever keeps",
      "clock" => "time passes",
      "move" => "an MC that is down comes back at other addresses",
      "pick" => "draws entries for the laws of merge/3"
    },
    scenarios: %{
      "connections/cluster.feature" => [
        "A machine that joins one member reaches every member",
        "A member removed from the cluster can no longer connect",
        "A removed member's projects and threads leave the sidebar",
        "An MC that is not a member is turned away",
        "A pin presented by another node is refused",
        "Members find each other again after restarting",
        "A member whose cluster process restarted learns of a removal it missed",
        "Members on different HAL-C2 versions connect",
        "A member that moves to another version in place stays connected"
      ]
    }

  @fair ~w(merge nodeup restart connect gossip)

  test "merging entries does not depend on their order, grouping or repetition",
       %{proof: proof} do
    refute_reachable(proof, "laws", "broken", [])
  end

  # One search per start refutes all six: a removal no admission came after is never
  # undone, nor an admission after every removal (an admission comes after a removal
  # when it carries it; one stamped later that does not is concurrent, and loses); a
  # change outranks everything its MC had heard of; a non-member is never kept
  # connected, nor sent the table; no machine is admitted as a member with a key issued
  # to another.
  #
  # A version change keeps an MC connected, so every step after it interleaves with the
  # other members: the two-MC start takes one, with one clock step (two take past the
  # timeout), and the three-MC start takes none. A version change only changes what an
  # MC says of itself, which the two-MC start and the agreement below cover. The
  # three-MC start's gossip timers fire in any order rather than in turn: every state
  # the turn reaches and more, in 596k states rather than 1.03M.
  #
  # Neither start has a stale admission outrank a removal: with one removal and one
  # admission, the admitting MC heard of the only removal. The third start has two
  # removals and two clock steps: b removes c and admits it again on its clock ahead of
  # a's, while a, not having heard of either, removes c between the two. b's admission is
  # stamped after a's removal but does not carry it, and a's removal wins (merge_entry/2
  # counts only admissions carrying the newest removal). If merge kept the latest
  # admission whatever removal it carried, a would hold c a member again. 14k states,
  # under a second.
  for init <- ["two(1, 1, 2, 1, 1, 1)", "three(1, 1, 1, 0, 0, 0)", "two(1, 2, 0, 0, 2, 0)"] do
    test "no change is undone or misordered, and no non-member kept or told, from #{init}",
         %{proof: proof} do
      refute_reachable(proof, unquote(init), "unsafe", [])
    end
  end

  test "connected members' tables come to agree, and members connect whatever their versions",
       %{proof: proof} do
    assert_ltl(proof, "two(1, 1, 1, 1, 1, 1)", "<> [] (agreed /\\ meshed)", fair: @fair)
  end

  test "a removal reaches every member that ends up connected", %{proof: proof} do
    formula =
      "(<> [] near(a, b) -> [] (gone(a, c) -> <> gone(b, c))) /\\ " <>
        "(<> [] near(a, b) -> [] (gone(b, c) -> <> gone(a, c)))"

    assert_ltl(proof, "two(0, 1, 1, 0, 1, 0)", formula, fair: @fair)
  end
end
