defmodule HalC2.AgentReviewLeaseProofTest do
  # A code review's lease in the built-in AgentSandbox (HalC2.ReviewSandbox): the opener,
  # the closes, the runtime starting programs through the egress proxy, the lease
  # process restarting and the MC going down and coming back. test/hal_c2/review_sandbox_test.exs
  # and prop/hal_c2/review_sandbox_prop_test.exs run the code; this explores every
  # interleaving of those processes up to the bounds.
  @reads "answers from the lease process's tables; changes no lease"
  @pure "a pure helper over drivers, tiers, settings or words"
  @turn "puts a bound review's spec or launch arguments in its turn; changes no lease"

  use HalC2.Proof,
    model: "agent_review_lease.maude",
    module: "AGENT-REVIEW-LEASE",
    check: "AGENT-REVIEW-LEASE-PROPS",
    timeout: 600_000,
    code: [
      {:exports, HalC2.ReviewSandbox},
      {:messages, HalC2.ReviewSandbox},
      {:state, HalC2.ReviewSandbox}
    ],
    covers: %{
      "HalC2.ReviewSandbox.open/1" =>
        ~w(prepare prepare-refused spec open-fails commit commit-refused commit-fails),
      "HalC2.ReviewSandbox.close/3" => ~w(stop close stopped),
      "HalC2.ReviewSandbox.spent/3" => "spent",
      "HalC2.ReviewSandbox.charged/3" => "spent",
      "HalC2.ReviewSandbox.binding/1" => ~w(launch launch-refused),
      "HalC2.ReviewSandbox handle_call {:prepare, _, _}" => ~w(prepare prepare-refused),
      "HalC2.ReviewSandbox handle_call {:commit, _, _, _, _}" =>
        ~w(commit commit-refused commit-fails),
      "HalC2.ReviewSandbox handle_call {:close, _, _, _}" => ~w(stop close stopped),
      "HalC2.ReviewSandbox handle_cast {:spent, _, _, _}" => "spent",
      "HalC2.ReviewSandbox handle_cast {:charged, _, _, _}" => "spent",
      "HalC2.ReviewSandbox handle_info {:measured, _, _, _, _}" => "spent",
      "HalC2.ReviewSandbox handle_info {:expire, _, _}" => "deadline",
      "HalC2.ReviewSandbox state :timers" => ~w(commit deadline close lose),
      "HalC2.ReviewSandbox state :spent" => ~w(spent lose)
    },
    abstracts: %{
      "HalC2.ReviewSandbox.start_link/1" =>
        "starts the lease process; its init's reclaim is the model's reclaim",
      "HalC2.ReviewSandbox.for_turn/1" => @turn,
      "HalC2.ReviewSandbox.launch_args/1" => @turn,
      "HalC2.ReviewSandbox.proxy_env/4" => @pure,
      "HalC2.ReviewSandbox.proxy_args/2" => @pure,
      "HalC2.ReviewSandbox.resolve_proxy/1" =>
        "reads Settings for the CLIProxyAPI a review goes through; the model's is always there",
      "HalC2.ReviewSandbox.lookup_gateway/1" =>
        "reads the gateway token the model's gate is; changes no lease",
      "HalC2.ReviewSandbox.gateway_active?/1" => @reads,
      "HalC2.ReviewSandbox.watch_gateway/2" =>
        "lets the close end a gateway request on its upstream, and limits how many are open; the model's listener is every connection through it",
      "HalC2.ReviewSandbox.unwatch_gateway/1" =>
        "takes back a gateway request's watch; changes no lease",
      "HalC2.ReviewSandbox.ended/1" => @reads,
      "HalC2.ReviewSandbox.ended_settled/2" =>
        "reads the end once earlier counts are handled; the model handles each count as it is sent",
      "HalC2.ReviewSandbox.ended_text/1" => @pure,
      "HalC2.ReviewSandbox.opener/1" => @reads,
      "HalC2.ReviewSandbox.report_tool?/2" =>
        "asks whether a tool's taken report ends the review; the close it leads to is the model's stop",
      "HalC2.ReviewSandbox.drivers/0" => @pure,
      "HalC2.ReviewSandbox.supported?/1" => @pure,
      "HalC2.ReviewSandbox.tier?/1" => @pure,
      "HalC2.ReviewSandbox.check/1" =>
        "asks whether this machine's sandbox could run now; changes no lease",
      "HalC2.ReviewSandbox.running_count/2" =>
        "folds a runtime's context fill into the count `spent` sends; the model's counts are already that",
      "HalC2.ReviewSandbox.ready?/1" =>
        "asks whether this machine's sandbox could run now; changes no lease",
      "HalC2.ReviewSandbox.machine_status/1" =>
        "this machine's readiness for Settings; changes no lease",
      "HalC2.ReviewSandbox handle_call :settle" =>
        "answers once earlier messages are handled; the model handles each as it is sent",
      "HalC2.ReviewSandbox handle_info {:measure, _, _}" =>
        "starts a measurement of what the review filled; its answer is the model's `spent`",
      "HalC2.ReviewSandbox handle_info {:forget, _}" =>
        "drops an ended thread's end and owner an hour on; each run has a thread of its own, so the model's review, once ended, is never opened again",
      "HalC2.ReviewSandbox handle_info _" => "a stray message; changes nothing"
    },
    environment: %{
      "open-fails" => "the sandbox's spec cannot be made (no sandbox on this machine, say)",
      "opener-ends" => "the opener's caller ends mid-open",
      "stop" => "the user stops the review, or its agent reports and the MC closes it",
      "spent" => "the agent uses up the review's token budget or its storage",
      "launch" => "the thread's runtime starts a program for a turn or a subagent",
      "launch-refused" => "the thread's runtime starts a program after its review closed",
      "started" => "a program starts once its listener answered",
      "start-refused" => "a program whose review closed since its listen is ended as it starts",
      "commit-fails" => "the lease file cannot be written (a full or read-only disk, say)",
      "restart" => "the lease process crashes and its supervisor starts it again",
      "down" => "the MC goes down, with every process of its own",
      "up" => "the MC comes back, its proxy listening again for the durable programs",
      "reclaim" => "the lease process starts and finds a lease file",
      "reclaim-none" => "the lease process starts and finds no lease file",
      "tick" => "the lease runs out"
    },
    scenarios: %{
      "source-control/agent-code-review.feature" => [
        "A review in the built-in sandbox past its token budget is stopped",
        "A review in the built-in sandbox that fills the disk is stopped",
        "A review in the built-in sandbox ends with its report",
        "A program a closed built-in sandboxed review starts gets no way out",
        "A built-in sandboxed review the MC lost track of is stopped"
      ]
    }

  @code ~w(prepare prepare-refused spec commit commit-refused deadline stopped started start-refused reclaim reclaim-none tick)

  test "no interleaving leaves a token, a binding or a listener on a closed review",
       %{proof: proof} do
    refute_reachable(proof, "start(1, 1, 1, 1, 2)", "unsafe", [])
  end

  test "a review always ends with nothing open", %{proof: proof} do
    refute_deadlock(proof, "start(1, 1, 1, 1, 1)", "settled",
      besides:
        ~w(open-fails commit-fails opener-ends stop spent launch launch-refused restart down)
    )
  end

  test "a review the lease process loses mid-run is stopped", %{proof: proof} do
    assert_ltl(proof, "start(0, 1, 0, 0, 1)", "<> [] gone", fair: @code)
  end

  test "a review whose MC went down is stopped when it comes back", %{proof: proof} do
    assert_ltl(proof, "start(1, 0, 0, 0, 1)", "<> [] gone", fair: @code ++ ["up"])
  end
end
