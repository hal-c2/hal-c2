defmodule HalC2.OAuthCallbackProofTest do
  # Cluster-wide temporary loopback HTTP callback listeners for OAuth sign-ins:
  # `HalC2.OAuthCallback`, `HalC2.OAuthCallback.Coordinator`, and
  # `HalC2.OAuthCallback.Listener`. Explores every interleaving across two MCs
  # (local + remote peer over `:erpc`): partial bind failures, racing browser
  # callbacks, duplicate deliveries, owner reply vs reply timeout, explicit stop,
  # TTL expiry, owner exit, listener crash, and cluster partition.

  @pure "pure helper or supervisor wiring; changes no protocol state"
  @http "per-connection Pump framing and HTTP/HTML encoding on one listener; modelled as valid or bad request"

  use HalC2.Proof,
    model: "oauth_callback.maude",
    module: "OAUTH-CALLBACK",
    check: "OAUTH-CALLBACK-PROPS",
    timeout: 600_000,
    code: [
      {:exports, HalC2.OAuthCallback},
      {:exports, HalC2.OAuthCallback.Coordinator},
      {:messages, HalC2.OAuthCallback.Coordinator},
      {:state, HalC2.OAuthCallback.Coordinator},
      {:exports, HalC2.OAuthCallback.Listener},
      {:messages, HalC2.OAuthCallback.Listener},
      {:state, HalC2.OAuthCallback.Listener}
    ],
    covers: %{
      "HalC2.OAuthCallback.start/1" =>
        ~w(start-both start-local-only start-remote-only start-none),
      "HalC2.OAuthCallback.reply/2" => "reply",
      "HalC2.OAuthCallback.stop/1" => "stop",
      "HalC2.OAuthCallback.listen_local/1" => ~w(start-both start-local-only start-remote-only),
      "HalC2.OAuthCallback.stop_local/1" => ~w(reply reply-timeout stop ttl owner-down),
      "HalC2.OAuthCallback.Coordinator.deliver/2" => ~w(deliver-local deliver-remote deliver-dup),
      "HalC2.OAuthCallback.Coordinator.reply/2" => "reply",
      "HalC2.OAuthCallback.Coordinator.stop/1" => "stop",
      "HalC2.OAuthCallback.Coordinator handle_call {:deliver, _}" =>
        ~w(deliver-local deliver-remote deliver-dup),
      "HalC2.OAuthCallback.Coordinator handle_call :stop" => "stop",
      "HalC2.OAuthCallback.Coordinator handle_cast {:reply, _}" => "reply",
      "HalC2.OAuthCallback.Coordinator handle_info :reply_timeout" => "reply-timeout",
      "HalC2.OAuthCallback.Coordinator handle_info :ttl" => "ttl",
      "HalC2.OAuthCallback.Coordinator handle_info {:DOWN, _, :process, _, _}" =>
        ~w(owner-down loc-down rem-down coord-sees-rem-down),
      "HalC2.OAuthCallback.Coordinator state :listeners" =>
        ~w(start-both start-local-only start-remote-only loc-down rem-down coord-sees-rem-down),
      "HalC2.OAuthCallback.Coordinator state :delivered" =>
        ~w(deliver-local deliver-remote deliver-dup ttl loc-down rem-down coord-sees-rem-down),
      "HalC2.OAuthCallback.Coordinator state :notified" =>
        ~w(reply reply-timeout stop ttl owner-down loc-down rem-down coord-sees-rem-down),
      "HalC2.OAuthCallback.Coordinator state :waiter" =>
        ~w(deliver-local deliver-remote reply reply-timeout stop ttl owner-down),
      "HalC2.OAuthCallback.Coordinator state :reply_timer" =>
        ~w(deliver-local deliver-remote reply reply-timeout),
      "HalC2.OAuthCallback.Coordinator state :ttl_timer" =>
        ~w(start-both start-local-only start-remote-only ttl),
      "HalC2.OAuthCallback.Listener handle_info {:DOWN, _, :process, _, _}" =>
        "rem-sees-coord-down",
      "HalC2.OAuthCallback.Listener state :coordinator_mon" => "rem-sees-coord-down"
    },
    abstracts: %{
      "HalC2.OAuthCallback.parse_redirect_uri/1" => @pure,
      "HalC2.OAuthCallback.alive?/1" => "read-only registry probe; changes no protocol state",
      "HalC2.OAuthCallback.Coordinator.start_link/1" =>
        "starts the coordinator; the model's init",
      "HalC2.OAuthCallback.Coordinator.info/1" => "read-only metadata query; changes no state",
      "HalC2.OAuthCallback.Coordinator handle_call :info" =>
        "read-only metadata query; changes no state",
      "HalC2.OAuthCallback.Coordinator handle_info {:EXIT, _, _}" =>
        "a closed listening socket the coordinator owned; changes no state",
      "HalC2.OAuthCallback.Coordinator state :ref" =>
        "session identity; model tracks one session",
      "HalC2.OAuthCallback.Coordinator state :owner" =>
        "owner pid; model tracks one owner process",
      "HalC2.OAuthCallback.Coordinator state :owner_mon" =>
        "monitor ref for owner; modelled via owner-down",
      "HalC2.OAuthCallback.Coordinator state :port" =>
        "bound port number; port ownership is modelled by loc/rem",
      "HalC2.OAuthCallback.Listener.start_link/1" => "starts a listener; the model's start-*",
      "HalC2.OAuthCallback.Listener.port/1" => "read-only bound port query; changes no state",
      "HalC2.OAuthCallback.Listener.step/2" => @http,
      "HalC2.OAuthCallback.Listener handle_call :port" =>
        "read-only bound port query; changes no state",
      "HalC2.OAuthCallback.Listener handle_info {:accepted, _}" => @http,
      "HalC2.OAuthCallback.Listener handle_info {:delivering, _}" => @http,
      "HalC2.OAuthCallback.Listener handle_info {:EXIT, _, _}" =>
        "acceptor exit shuts down the listener; modelled as loc-down/rem-down",
      "HalC2.OAuthCallback.Listener state :coordinator" =>
        "coordinator pid; model tracks one coordinator",
      "HalC2.OAuthCallback.Listener state :host" => @http,
      "HalC2.OAuthCallback.Listener state :port" =>
        "bound port number; port ownership is modelled by loc/rem",
      "HalC2.OAuthCallback.Listener state :path" => @http,
      "HalC2.OAuthCallback.Listener state :expected_state" => @http,
      "HalC2.OAuthCallback.Listener state :sockets" =>
        "listening TCP sockets, owned by a coordinator on the same MC, which closes them before it reports the listener gone",
      "HalC2.OAuthCallback.Listener state :workers" => @http
    },
    environment: %{
      "partition" => "Erlang distribution link between originating MC and peer MC drops",
      "bad-request" => "unrelated HTTP path, wrong state, or non-GET hits a live listener"
    },
    scenarios: %{
      "plugins/cliproxyapi.feature" => [
        "Signing in to Claude finishes automatically when the browser redirects to localhost",
        "Pasting the callback address still works as backup while listening on localhost"
      ]
    }

  @code ~w(start-both start-local-only start-remote-only start-none
           reply reply-timeout ttl coord-sees-rem-down rem-sees-coord-down)

  test "never delivers twice, never sends both callback and closed, never leaks local listener or waiter",
       %{proof: proof} do
    refute_reachable(proof, "start(2, 1, 1, 1, 1)", "unsafe", [])
  end

  test "every started session terminates with all listeners stopped and no waiter stuck",
       %{proof: proof} do
    refute_deadlock(proof, "start(2, 1, 1, 1, 1)", "settled",
      besides:
        ~w(deliver-local deliver-remote deliver-dup bad-request stop owner-down loc-down rem-down partition)
    )
  end

  test "under fairness every session eventually frees all local and remote listeners, even across partitions",
       %{proof: proof} do
    assert_ltl(proof, "start(2, 1, 1, 1, 1)", "<> [] gone", fair: @code)
  end

  test "a partition can transiently leave a remote listener alive until its coordinator monitor fires",
       %{proof: proof} do
    assert_reachable(proof, "start(1, 1, 1, 0, 0)", "strayRemote")
  end
end
