defmodule HalC2.CodeReviewClaimsProofTest do
  # The code-review plugin on two or three machines of a cluster watching one pull
  # request: looks that leave the review to a machine that queued or claimed the head,
  # runs that claim the commit they checked out under a :global lock across the
  # machines connected then, posts under a lock of their own, and the looks again at
  # once when a machine leaves or :peer_claims says no other machine has a review left
  # to it. Machines crash, partition and have their plugin restart; checkouts fail, the
  # agent hits its usage limit, which pauses its machine and keeps its queue from the
  # others, and the pull request gets a push. Apart, two or three machines count their
  # starts against the review limits under a lock of their own, with what the others
  # started, and run them once those in reach heard. A machine that cannot open review
  # sandboxes offers its run to the connected machines, which may refuse it, go down or
  # find they cannot either.
  # prop/hal_c2/code_review_claims_prop_test.exs runs the code one step at a time; this
  # explores every interleaving between machines up to the bounds.
  @reads "answers from the plugin's state; changes no claim"
  @user "the user's own ask, which means to review or forget again (and ends a pause); the model's reviews start on their own, but it has the user's Stop"
  @pause "the pause after three failed runs holds the queue back as the usage limit's does, which the model has"
  @hold "reviews waiting for a key a sandbox can use let their queued claims go and refuse takes as the usage limit's pause does, and start again at any time as the model's resume does"
  @shown "what the page and the threads show; no part of a claim"
  @look "the parts of a look the model leaves out: which pull requests, their sizes and comments; it has one pull request, automatically reviewed"
  @agent "the review thread and its agent; the model's runs end when they claim or step back"
  @host "a host function no claim or post goes through"
  @trust "who stands behind a pull request and the user's approval of one; the model's pull request is trusted"
  # Not a protocol between processes, so no model of its own: one machine's rows, read
  # once and then forwarded one way from HalC2.Shell's broadcasts to the linked caller,
  # deciding nothing. A change between the read and the watch is not lost because the
  # caller watches first and then reads, and one that comes twice is the same row; the
  # relay dies with the caller (linked and monitoring it), so a pending delivery has
  # nowhere to go and nothing to undo.
  @rows "this machine's thread rows for the office plugin, read or relayed one way from HalC2.Shell to the linked caller (watch first, then read: a change in between comes again); no claim or post goes through them"

  # The model's checkout is only a step of a run, never files a sweep could take.
  @swept "removes the checkouts no review owns, read from the reviews after listing the store, and stops an agent left in one; no claim, post or run state, and a run's own checkout is owned from its start to its next run"

  use HalC2.Proof,
    model: "code_review_claims.maude",
    module: "CODE-REVIEW-CLAIMS",
    check: "CODE-REVIEW-CLAIMS-PROPS",
    # three(1,0,0,0,0,0,0) has run past 20 minutes on a slow runner, on a model that
    # passes in a 13-minute job on a fast one.
    timeout: 1_800_000,
    code: [
      {:exports, HalC2Plugins.CodeReview},
      {:messages, HalC2Plugins.CodeReview},
      {:state, HalC2Plugins.CodeReview},
      {:exports, HalC2Plugins.CodeReview.Checkout},
      {:exports, HalC2.Plugins.Host}
    ],
    covers: %{
      "HalC2Plugins.CodeReview.claims/1" => ~w(peers started defer post peer-claims restartingBy),
      "HalC2Plugins.CodeReview.claims_changed/0" => ~w(note peer-claims),
      "HalC2Plugins.CodeReview handle_call {:looked, _, :asked}" => ~w(polled pump resume),
      "HalC2Plugins.CodeReview handle_call {:publish, _, _, _}" =>
        ~w(publish post-lock post refused covered),
      "HalC2Plugins.CodeReview handle_call {:published, _, _, _}" => "published",
      "HalC2Plugins.CodeReview handle_call {:report, _, _}" => "report",
      "HalC2Plugins.CodeReview handle_call {:started, _, _, _}" => "started",
      "HalC2Plugins.CodeReview handle_cast {:turn_finished, _, _, _}" => "turn-finished",
      "HalC2Plugins.CodeReview handle_cast {:elsewhere, _, _, _}" => ~w(elsewhere peer-claims),
      # Stopped while offered, it tells the machine that took it at once.
      "HalC2Plugins.CodeReview handle_call {:handed, _, _, _}" =>
        ~w(offer elsewhere peer-claims take-late handedOn ho),
      "HalC2Plugins.CodeReview handle_cast {:start_failed, _, _, _}" =>
        ~w(start-failed sandbox-failed),
      # The same failure, taking back an approval the checkout found stale (which the
      # claims do not model), or a sandbox lost before its agent started, whose review is
      # queued again.
      "HalC2Plugins.CodeReview handle_cast {:start_failed, _, _, _, _}" =>
        ~w(start-failed sandbox-lost),
      # A run that ended, or ran past its time to start, before it began (`begun/3`):
      # before its claim, at any step to it, the lock too, it fails as a failed checkout
      # does; after it, its claim standing. A live run without a sandbox begins with its
      # claim; one that ended with its claim asked for has not. The lister's exit, the
      # same message, only changes what is shown.
      "HalC2Plugins.CodeReview handle_info {:EXIT, _, _}" =>
        ~w(start-failed sandbox-failed start-ended),
      "HalC2Plugins.CodeReview handle_info {:EXIT, _, {:start_failed, _, _, _}}" =>
        ~w(start-failed sandbox-failed start-ended),
      # A run whose call to this server ran out, the server held up: its review is queued
      # again, before its claim or after it (#4029), and past its retries fails as above.
      "HalC2Plugins.CodeReview handle_info {:EXIT, _, {:stalled, _}}" =>
        ~w(start-stalled sandbox-lost start-failed start-ended),
      "HalC2Plugins.CodeReview handle_info {:start_deadline, _}" =>
        ~w(start-failed sandbox-failed start-ended),
      "HalC2Plugins.CodeReview.take/1" => ~w(offer answers takes taken),
      "HalC2Plugins.CodeReview handle_call {:take, _, _}" =>
        ~w(offer takes failedAt taken claimedThere there take-late withdrawn untook renews goes by),
      "HalC2Plugins.CodeReview handle_call {:untake, _, _}" =>
        ~w(untake withdrawn untaken halt stops goesWith),
      # A withdrawal that reached this machine: what it stops, and the machine this one
      # handed the review on to, told in turn (`take_back/2`).
      "HalC2Plugins.CodeReview.untake/1" => ~w(untake withdrawn),
      "HalC2Plugins.CodeReview handle_call {:untake, _}" =>
        ~w(untake passed withdraws ud giveBack),
      "HalC2Plugins.CodeReview handle_call {:stop, _}" => ~w(stop halts over withdraws telling),
      # The machine a run asks to take its review, which a Stop then withdraws the take
      # from, saved until that machine answers (`"untakes"`), and with the review while
      # the run is out for it (`"offer"`), which a restart then withdraws.
      "HalC2Plugins.CodeReview handle_call {:offer, _, _, _}" =>
        ~w(offer offered of owes wd kept),
      # A take the machine asked did not answer in time, its withdrawal saved and told
      # at once (`withdraw/3`).
      "HalC2Plugins.CodeReview handle_call {:withdrawn, _, _, _}" => ~w(offer wd try),
      # How telling a withdrawal went: answered, or lost to a machine that did not
      # answer in time (told again while the two stay connected, `{:untake_again,
      # ...}`), or failed, the two parted or its plugin down as the call ran, and told
      # again at once if a trigger came while it was under way.
      "HalC2Plugins.CodeReview handle_cast {:untaken, _, _, _, _}" =>
        ~w(untake withdrawn untaken answered reply lost trying miss nk missed retold),
      "HalC2Plugins.CodeReview handle_info {:untake_again, _, _, _}" => ~w(try trying tells),
      # One call telling each withdrawal at a time: the model's attempt (`try`, or its
      # failed answer on its way back, `nk`) is there once, a trigger meanwhile
      # marking it to be made again (`ag`).
      "HalC2Plugins.CodeReview state :untaking" => ~w(try nk ag tell rearm retry),
      # The withdrawals a review gone from here (discarded, say) still owes, kept apart
      # from its row until answered (#2755): the model's saved withdrawal is apart from
      # its review's row already, and goes only once answered.
      "HalC2Plugins.CodeReview state :discarded" => ~w(wd kept answered),
      "HalC2Plugins.CodeReview handle_call {:unoffered, _, _}" => ~w(unoffered unoffer onceMore),
      "HalC2Plugins.CodeReview handle_info {:nodeup, _}" =>
        ~w(connect wake reoffer offerable tells retry),
      "HalC2Plugins.CodeReview handle_info :reoffer" => ~w(reoffer offerable boot),
      "HalC2Plugins.CodeReview.started/0" => ~w(hello his peer-started told),
      "HalC2Plugins.CodeReview handle_info :peer_started" =>
        ~w(peer-started mark wake reoffer tells told retry),
      "HalC2Plugins.CodeReview handle_info {:sandboxes, _}" => ~w(mend hello),
      "HalC2Plugins.CodeReview state :reoffer_again" => ~w(ra mark onceMore unra),
      "HalC2Plugins.CodeReview state :sandboxes" => ~w(mend nosb),
      "HalC2Plugins.CodeReview state :withdrawn" => ~w(withdrawn take-late),
      "HalC2Plugins.CodeReview handle_info :poll" => ~w(look peers),
      # The shipped flow's `code-review.review` node: a look of the one pull request
      # its trigger heard, asking the peers' claims as a look does, then queued and
      # started as a look's are, unless a machine claimed or holds it.
      "HalC2Plugins.CodeReview.review_from_flow/3" => ~w(look peers),
      "HalC2Plugins.CodeReview handle_call {:flow_review, _, _}" => ~w(polled pump away orAway),
      "HalC2Plugins.CodeReview handle_info {:polled, _}" =>
        ~w(polled polled-behind pump away orAway),
      "HalC2Plugins.CodeReview handle_info {:resume, _}" => ~w(resume pump),
      "HalC2Plugins.CodeReview handle_info {:DOWN, _, :process, _, _}" => "polled",
      "HalC2Plugins.CodeReview handle_info {:nodedown, _}" => ~w(nodedown relook on),
      "HalC2Plugins.CodeReview handle_info :peer_claims" => ~w(peer-claims orHanded),
      "HalC2Plugins.CodeReview handle_info {:elsewhere_seen, _, _, _}" =>
        ~w(elsewhere-seen relook shown restarting away orAway),
      "HalC2Plugins.CodeReview state :reviews" => ~w(rv rowOf withHeld applied queued holding),
      "HalC2Plugins.CodeReview state :resumed" => ~w(restart reload returned),
      "HalC2Plugins.CodeReview state :looked" => "polled",
      "HalC2Plugins.CodeReview state :polling" => "poll",
      "HalC2Plugins.CodeReview state :paused_until" => ~w(paused shareOf pump resume),
      "HalC2Plugins.CodeReview state :claimed_at" => ~w(started older polled),
      "HalC2Plugins.CodeReview handle_call {:budget, _, _, _}" =>
        ~w(count count-lock bblocked admit over toldOf restartingOf membersOf ledgers join plus without part),
      "HalC2Plugins.CodeReview handle_call {:told, _, _, _, _}" => ~w(counted untold),
      "HalC2Plugins.CodeReview handle_call {:count_start, _}" => ~w(tell join),
      "HalC2Plugins.CodeReview.starts/0" => ~w(admit over ledgers),
      "HalC2Plugins.CodeReview.count_start/1" => ~w(tell heard counted),
      "HalC2Plugins.CodeReview state :starts" => ~w(bm join count),
      "HalC2Plugins.CodeReview state :machines" => ~w(bm plus membersOf without part),
      "HalC2Plugins.CodeReview.Checkout.prepare/8" => ~w(checkout claim lock),
      "HalC2Plugins.CodeReview.Checkout.remove/2" => "defer",
      "HalC2.Plugins.Host.peers/4" =>
        ~w(peers started defer post peer-claims note heldBy restart admit tell toldOf restartingOf muted),
      "HalC2.Plugins.Host.peer/3" => ~w(hardBy softBy publishedBy),
      "HalC2.Plugins.Host.pull_requests/3" => ~w(peers post),
      "HalC2.Plugins.Host.cluster_machines/1" => ~w(members membersOf admit over),
      "HalC2.Plugins.Host.sandboxes_ready?/2" => ~w(nosb unboxed handoff checkout takes),
      "HalC2.Plugins.Host.peer_call/5" => ~w(offer answers),
      "HalC2.Plugins.Host.open_sandbox/3" => ~w(sandbox-failed sandbox-lost)
    },
    abstracts: %{
      "HalC2Plugins.CodeReview.prompt/3" => @agent,
      "HalC2Plugins.CodeReview handle_call :snapshot" => @reads,
      "HalC2Plugins.CodeReview handle_call {:review, _}" => @reads,
      "HalC2Plugins.CodeReview handle_call :reviews" => @reads,
      "HalC2Plugins.CodeReview handle_call :settings" => @reads,
      "HalC2Plugins.CodeReview handle_call {:for_thread, _}" => @reads,
      "HalC2Plugins.CodeReview handle_call {:review_thread?, _}" => @reads,
      "HalC2Plugins.CodeReview handle_call {:start, _, _}" => @user,
      "HalC2Plugins.CodeReview handle_call :resume" =>
        "the user's ask to end this machine's pause now, which the model's resume does at any time; no cluster claim goes through it",
      "HalC2Plugins.CodeReview handle_cast {:account_changed, _}" =>
        "another account signed in to the instance reviews run on ends this machine's pause, as the model's resume does at any time; no cluster claim goes through it",
      "HalC2Plugins.CodeReview handle_cast :providers_changed" => @hold,
      "HalC2Plugins.CodeReview handle_cast {:rechecked, _, _}" => @hold,
      "HalC2Plugins.CodeReview handle_cast {:rechecked, _, nil}" => @hold,
      "HalC2Plugins.CodeReview state :hold" => @hold,
      "HalC2.Plugins.Host.sandbox_refusal/2" => @hold,
      "HalC2Plugins.CodeReview handle_call {:dismiss, _, _, _}" => @user,
      "HalC2Plugins.CodeReview handle_call {:approve, _, _, _}" => @trust,
      "HalC2Plugins.CodeReview handle_call {:unapprove, _}" => @trust,
      "HalC2Plugins.CodeReview.neutral/1" => @agent,
      "HalC2Plugins.CodeReview.closed/1" =>
        "closes the code fences the agent's prose leaves open; text, no claim or run state",
      "HalC2Plugins.CodeReview.comment_body/2" =>
        "the text of an inline comment as posted; no claim or run state",
      "HalC2Plugins.CodeReview.existing_comments/4" =>
        "the review comments the agent's prompt quotes; text, no claim or run state",
      "HalC2Plugins.CodeReview handle_call {:preview, _}" => @reads,
      "HalC2Plugins.CodeReview handle_call {:discard, _, _}" => @user,
      "HalC2Plugins.CodeReview handle_call {:settings, _}" =>
        "a save applies from the next step: the model looks at any time, starts a queued review in the step that queues it and has no display",
      "HalC2Plugins.CodeReview handle_cast {:launched, _}" => @shown,
      "HalC2Plugins.CodeReview handle_info _" =>
        "nodeup and the rest change nothing; connect stands for a nodeup",
      "HalC2Plugins.CodeReview state :settings" => @look,
      "HalC2Plugins.CodeReview state :problem" => @shown,
      "HalC2Plugins.CodeReview state :unwatched" => @shown,
      "HalC2Plugins.CodeReview state :checked_at" => @shown,
      "HalC2Plugins.CodeReview state :threads" => @shown,
      "HalC2Plugins.CodeReview state :snapshot" =>
        "the `reviews` last sent to clients, so an unchanged one is not sent again; " <>
          @shown,
      "HalC2Plugins.CodeReview state :paused_reason" => @shown,
      "HalC2Plugins.CodeReview state :failures" => @pause,
      "HalC2Plugins.CodeReview state :poll_backoff" =>
        "how long until the next look; the model looks at any time",
      "HalC2Plugins.CodeReview state :poll_until" =>
        "when the next look is after a rate limit with a known reset; the model looks at any time",
      "HalC2Plugins.CodeReview state :timer" =>
        "when the next look is; the model looks at any time",
      "HalC2Plugins.CodeReview state :lister" => @shown,
      "HalC2Plugins.CodeReview.sweep_checkouts/0" => @swept,
      "HalC2Plugins.CodeReview handle_info :sweep" => @swept,
      "HalC2Plugins.CodeReview state :sweeper" => @swept,
      "HalC2Plugins.CodeReview.Checkout.own_checkouts/1" => @swept,
      "HalC2Plugins.CodeReview.Checkout.read/4" => @agent,
      "HalC2Plugins.CodeReview.Checkout.diff_lines/4" => @agent,
      "HalC2Plugins.CodeReview.Checkout.regular?/3" =>
        "whether a commit has a regular file at a path, which the agent's prompt says of .gitmodules; no claim or run state",
      "HalC2Plugins.CodeReview.Checkout.position/4" => @agent,
      "HalC2Plugins.CodeReview.Checkout.submodules/4" =>
        "fills in the submodules of a checkout prepare made that its base branch already reaches, before its claim, and fails nothing; the model's checkout has no files",
      "HalC2Plugins.CodeReview.Checkout.host_of/1" =>
        "the host a submodule address names, read from the string alone; no claim or run state",
      "HalC2Plugins.CodeReview.Checkout.start/0" =>
        "the table of the attempt refs a machine's runs hold, made when its plugin starts; no claim or post goes through it",
      "HalC2Plugins.CodeReview.Checkout.same_patch?/4" =>
        "whether a new push only rebased the reviewed change, read from the clone after prepare; the model's checkout has one head and no patch",
      "HalC2Plugins.CodeReview handle_call {:carried, _, _}" =>
        "a run past its claim whose push only rebased what was reviewed: the claim stands as the model's started, and its start is taken off the limits on every machine told, which only makes room, so what the model's budget counts is never more than it admitted",
      "HalC2Plugins.CodeReview.Checkout.release/0" =>
        "a run lets its attempt's refs go once its review has started; the model's checkout has one head and no refs",
      "HalC2.Plugins.Host.publish/3" => @shown,
      "HalC2.Plugins.Host.push_subscriptions/1" => @host,
      "HalC2.Plugins.Host.drop_push_subscription/2" => @host,
      "HalC2.Plugins.Host.data_dir/1" => @host,
      "HalC2.Plugins.Host.flow_nodes/2" => @host,
      "HalC2.Plugins.Host.edit_flow/3" => @host,
      "HalC2.Plugins.Host.watch_flow/2" => @host,
      "HalC2.Plugins.Host.provider_usage_limits/3" => @host,
      "HalC2.Plugins.Host.usage_limits_unavailable/3" => @host,
      "HalC2.Plugins.Host.workspace_id/1" => @host,
      "HalC2.Plugins.Host.provider_plan_label/2" => @host,
      "HalC2.Plugins.Host.oauth_callback/3" => @host,
      "HalC2.Plugins.Host.usage_limit_sources_changed/1" => @host,
      "HalC2.Plugins.Host.stop_thread/2" => @agent,
      "HalC2.Plugins.Host.thread_running?/2" => @agent,
      "HalC2.Plugins.Host.thread_run/2" => @agent,
      "HalC2.Plugins.Host.projects/1" => @look,
      "HalC2.Plugins.Host.workspaces/1" => @look,
      "HalC2.Plugins.Host.providers/1" => @host,
      "HalC2.Plugins.Host.sandbox_machines/1" => @host,
      "HalC2.Plugins.Host.issues/3" => @host,
      "HalC2.Plugins.Host.open_pull_request/3" => @host,
      "HalC2.Plugins.Host.thread/2" => @agent,
      "HalC2.Plugins.Host.threads/1" => @rows,
      "HalC2.Plugins.Host.watch_threads/1" => @rows,
      "HalC2Plugins.CodeReview handle_call {:run, _, _}" => @agent,
      "HalC2Plugins.CodeReview handle_call {:begun, _, _}" =>
        "a run past its claim, and its sandbox if it has one, ends its time to start and is told what {:run, _, _} tells it; " <>
          @agent,
      "HalC2Plugins.CodeReview state :runs" =>
        "the runs not yet begun and the timers of their time to start; one that ends or runs out of time fails as start-failed, sandbox-failed or start-ended, which the model has",
      "HalC2Plugins.CodeReview state :closers" =>
        "the process closing a run that ended without its report, which the review's next run waits for before it stops that run's agent and makes its checkout; that run fails before its claim as any other if it never begins",
      "HalC2.Plugins.Host.launch_thread/4" => @agent,
      "HalC2.Plugins.Host.organize_thread/3" => @shown,
      "HalC2.Plugins.Host.granted?/2" => @host,
      "HalC2.Plugins.Host.slack/3" => @host,
      "HalC2.Plugins.Host.close_sandbox/3" => @agent,
      "HalC2.Plugins.Host.sandbox_ended/2" => @agent,
      "HalC2.Plugins.Host.mcp_servers/2" =>
        "what a run that ended without its report logs of its agent's MCP servers; no claim or run state",
      "HalC2Plugins.CodeReview.sandboxed?/2" => @host,
      "HalC2.Plugins.Host.pull_request_trust/2" => @trust,
      "HalC2.Plugins.Host.pull_request_account/2" => @trust,
      "HalC2.Plugins.Host.pull_request_roles/2" =>
        "whose comments the prompt of a run already claimed quotes; changes no claim",
      "HalC2Plugins.CodeReview handle_call :trusted" => @reads,
      "HalC2Plugins.CodeReview handle_call {:trusted_at, _, _, _, _}" =>
        "whether a running review's suppliers were read at the head its checkout fetched; a read before any claim that only refuses a checkout, which fails as a failed checkout does, and the model's pull request is trusted",
      "HalC2Plugins.CodeReview state :bindings" => @trust,
      "HalC2Plugins.CodeReview state :trusted_warnings" => @trust,
      "HalC2Plugins.CodeReview state :trusted_since" => @trust,
      "HalC2.Plugins.Host.pull_request_fetch/2" =>
        "where a Forgejo checkout fetches from and with what token; read before the checkout, it fails the run before any claim as a failed checkout does, which the model has",
      "HalC2.Plugins.Host.left_cluster?/2" =>
        "a machine the user switched off or removed from the cluster stops counting with the others; the model's machines stay in it",
      "HalC2.Plugins.Host.steer/4" => @host,
      "HalC2.Plugins.Host.notice/5" => @shown,
      "HalC2.Plugins.Host.generate/3" => @host,
      "HalC2.Plugins.Host.history/3" => @host,
      "HalC2.Plugins.Host.project_threads/2" => @host,
      "HalC2.Plugins.Host.thread_project/2" => @host,
      "HalC2.Plugins.Host.delegated_by/2" => @host,
      "HalC2.Plugins.Host.lineage/2" => @host,
      "HalC2.Plugins.Host.feed_backlog/1" => @host,
      "HalC2.Plugins.Host.await_feed/2" => @host,
      "HalC2.Plugins.Host.turn_answer/3" => @host,
      "HalC2.Plugins.Host.run_active?/3" => @host,
      "HalC2.Plugins.Host.provider_instances/3" => @host,
      "HalC2.Plugins.Host.secret_references/3" => @host,
      "HalC2.Plugins.Host.provider_routes/3" => @host,
      "HalC2.Plugins.Host.reprobe_instances/1" => @host,
      "HalC2.Plugins.Host.browser_profiles/3" => @host,
      "HalC2.Plugins.Host.added_instances/2" => @host,
      "HalC2.Plugins.Host.released_instances/2" => @host,
      "HalC2.Plugins.Host.seal_records/3" => @host,
      "HalC2.Plugins.Host.resource_snapshot/1" => @host,
      "HalC2.Plugins.Host.resource_history/3" => @host,
      "HalC2.Plugins.Host.retry_resources/1" => @host,
      "HalC2.Plugins.Host.trace_diagnostics/1" => @host
    },
    environment: %{
      "push" => "a commit is pushed to the pull request",
      "crash" => "a machine goes down, and its connections and the locks held on it",
      "bounce" => "the plugin's server alone goes down, its node connected throughout",
      "restart" => "the plugin, and its machine if down, come back: init/1 and load/0",
      "partition" => "a connection drops",
      "mute" =>
        "a connected machine does not answer the others' Host.peers/4 in time, too busy, say",
      "unmute" => "it answers again, telling no one",
      "connect" => "Discovery connects two machines that are up",
      "break" =>
        "a machine that could open review sandboxes no longer can: its gateway or container runtime stopped, say"
    },
    scenarios: %{
      "source-control/agent-code-review.feature" => [
        "Two machines watching the same repository review a pull request once",
        "A machine on its own reviews",
        "The review moves to another machine when its machine leaves before starting it",
        "The review moves to another machine when its machine's agent reaches its usage limit",
        "A commit two machines reviewed while apart is posted once",
        "A commit a machine posted just before it restarted is published without posting it again",
        "Machines out of each other's reach each have only their share of the limits",
        "A machine that cannot run review sandboxes leaves the review to one that can",
        "A review that needs a sandbox fails when no machine of the cluster can run it",
        "A review handed over to be sandboxed is refused by a machine that cannot open one",
        "A review handed over too late to be waited for is stopped",
        "A stopped review stays stopped at the next look",
        "A review handed over is still reviewed when code review restarts before its run begins",
        "A review handed to a machine still running another commit stays shown there",
        "A review that failed for want of a sandbox moves to a machine that can run it once they meet",
        "A review whose sandbox OpenShell loses before its agent starts runs in a new one, a few times",
        "A review whose start code review itself held up runs again, a few times"
      ]
    }

  # The code's own steps, which do not stop while they can happen. The end of a pause
  # is not among them: the reviews get done without it.
  @fair ~w(look peers polled checkout claim lock started defer elsewhere nodedown
           peer-claims elsewhere-seen)

  # The same with a machine that cannot open review sandboxes handing its runs over.
  # Its checks are tagged as shards, which CI runs as jobs of their own: with the rest
  # they outrun one job.
  @handing ~w(handoff offer) ++ @fair

  # The plugin is loaded by the plugin host at run time; the facts need its compiled
  # module, docs included.
  setup_all do
    plugin = Path.expand("../../../../plugins/code-review/mc", __DIR__)
    dir = Path.join(Mix.Project.build_path(), "proof-plugins/code-review")
    files = Enum.map(~w(checkout.ex code_review.ex), &Path.join(plugin, &1))
    HalC2.Proof.compile_plugin(files, dir)
    Enum.each([HalC2Plugins.CodeReview, HalC2Plugins.CodeReview.Checkout], &Code.ensure_loaded!/1)
    :ok
  end

  # Looks, crashes, partitions, plugin restarts, failed checkouts or runs past their
  # claims, and usage limits in two machines; looks in three.
  @safe ~w[two(2,0,0,0,0,0,0) two(1,0,1,0,0,0,0) two(1,0,0,1,0,0,0) two(1,0,0,0,1,0,0)
           two(1,0,0,0,0,1,1) three(1,0,0,0,0,0,0) both(2,1)]

  for init <- @safe do
    test "no machine claims, starts or posts a commit a connected machine it locked has, from #{init}",
         %{proof: proof} do
      refute_reachable(proof, unquote(init), "unsafe", [])
    end
  end

  # The limit of two between two machines, apart, restarting or down at any step; of
  # three between three.
  @limited ~w[limited(2,2,0,0) limited(2,1,1,0) limited(2,1,0,1) limited(3,2,0,0) limited3(1,0)]

  test "machines out of each other's reach run no more reviews than the limits allow",
       %{proof: proof} do
    for init <- @limited, do: refute_reachable(proof, init, "unsafe", [])
  end

  # Members of the cluster that have never answered each other, which may meet at any
  # step: with the machines the limits count with learned only from those that answered,
  # each spends the whole limit (strangers(2,0,0) runs three reviews against two).
  @strangers ~w[strangers(2,0,0) strangers(2,1,0) strangers(2,0,1) strangers(3,1,0) stranger3(0)]

  test "members of a cluster that never met run no more reviews than the limits allow",
       %{proof: proof} do
    for init <- @strangers, do: refute_reachable(proof, init, "unsafe", [])
  end

  # A machine that does not answer in time may stop doing so at any step and answer
  # again at any later one: once for one of the two, twice for both.
  test "no machine claims, starts or posts a commit over a connected machine that does not answer",
       %{proof: proof} do
    for init <- ~w[quiet(1) quiet(2) quietApart(2)],
        do: refute_reachable(proof, init, "unsafe", [])
  end

  test "machines that do not answer each other in time run no more reviews than the limits allow",
       %{proof: proof} do
    for init <- ~w[hushed(2,2) hushed(3,1)], do: refute_reachable(proof, init, "unsafe", [])
  end

  test "a machine that stepped back for one that did not answer leaves it the review",
       %{proof: proof} do
    assert_ltl(proof, "quiet(1)", "<> [] reviewed", fair: ["unmute" | @fair])
  end

  test "a push does not start or post a commit twice", %{proof: proof} do
    refute_reachable(proof, "two(1,1,0,0,0,0,0)", "unsafe", [])
  end

  test "a push and a push back do not start or post a commit twice", %{proof: proof} do
    refute_reachable(proof, "pushedBack", "unsafe", [])
  end

  test "a machine that stops before it saves its post does not post the commit again, nor does another",
       %{proof: proof} do
    for init <- ~w[apart(0,1) apart(1,0)], do: refute_reachable(proof, init, "unsafe", [])
  end

  test "a machine that stepped back for a restarting plugin looks again once it is back",
       %{proof: proof} do
    assert_ltl(proof, "both(0,1)", "<> [] reviewed", fair: ["restart" | @fair])
  end

  test "two machines looking in turn get the head reviewed", %{proof: proof} do
    assert_ltl(proof, "live(0,0,0,0,0,0)", "<> [] reviewed", fair: @fair)
  end

  # One periodic look between the machines: with any number the check runs past the
  # timeout. Repeated looks are left to the claims property, which looks again at will.
  test "the review gets done when a plugin restarts while both machines start it",
       %{proof: proof} do
    assert_ltl(proof, "both(1,1)", "<> [] reviewed", fair: ["restart" | @fair])
  end

  # A sandbox lost before its agent started gives the claim back while the run starts
  # again, as another machine looks or starts the review too (#3924). So does a run cut
  # off by its own server's stall, before its claim or after it (#4029).
  for init <- ["losing(1, two(1,0,0,0,0,0,0))", "losing(2, both(0,0))"] do
    test "no machine claims or starts a commit a connected machine has as a review cut off before its agent started runs again, from #{init}",
         %{proof: proof} do
      refute_reachable(proof, unquote(init), "unsafe", [])
    end
  end

  test "the review gets done when its runs are cut off before its agent starts",
       %{proof: proof} do
    assert_ltl(proof, "losing(2, both(0,0))", "<> [] reviewed", fair: @fair)
  end

  test "the review moves to another machine when its machine leaves before starting it",
       %{proof: proof} do
    for init <- ~w[left(1,0,0) left(0,1,0)] do
      assert_ltl(proof, init, "[] steady(a) -> <> [] reviewed", fair: @fair)
    end
  end

  test "the review moves to another machine when its machine pauses before starting it",
       %{proof: proof} do
    assert_ltl(proof, "left(0,0,1)", "<> [] reviewed", fair: @fair)
  end

  test "a review queued behind another moves to another machine when its machine pauses",
       %{proof: proof} do
    assert_ltl(proof, "behind(0,0,1)", "<> [] reviewed", fair: ["turn-finished" | @fair])
  end

  # A machine that cannot open review sandboxes, and one that can: a periodic look, and
  # apart from it pushes, crashes, partitions, plugin restarts, usage limits, the one
  # that can finding it cannot after all, and a machine not answering the offer in
  # time. A periodic look with any of the others runs past minutes.
  @boxless ~w[boxless(1,0,0,0,0,0,0,0) boxless(0,1,0,0,0,0,0,0) boxless(0,0,1,0,0,0,0,0)
              boxless(0,0,0,1,0,0,0,0) boxless(0,0,0,0,1,0,0,0) boxless(0,0,0,0,0,1,0,0)
              boxless(0,0,0,0,0,0,1,0) boxless(0,0,0,0,0,0,0,1)]

  for init <- @boxless do
    @tag shard: :handoff
    test "no machine claims, starts or posts a commit a connected machine it locked has, as one hands its run over, from #{init}",
         %{proof: proof} do
      refute_reachable(proof, unquote(init), "unsafe", [])
    end
  end

  @tag shard: :handoff
  test "a machine that cannot run review sandboxes leaves the review to one that can",
       %{proof: proof} do
    assert_ltl(proof, "handed(0,inf)", "<> [] boxed", fair: @handing)
  end

  # One test per start: each gets a Maude of its own, and a check in one that searched
  # before pays for that search's memory.
  # A shard of their own: gone(0,1,0) alone takes a quarter of the rest.
  for init <- ~w[gone(1,0,0) gone(0,1,0)] do
    @tag shard: :leaving
    test "the review moves on when the machine that took it leaves before starting it, from #{init}",
         %{proof: proof} do
      assert_ltl(proof, unquote(init), "[] steady(a) -> <> [] boxed", fair: @handing)
    end
  end

  # A machine that finds it cannot after all hands the run on if it finds out before
  # its claim, and otherwise fails it there: either way the review settles on a machine,
  # which says why it failed, and does not go back and forth. handed(1,1) looks once more
  # after the first looks; with looks forever the search runs past half an hour on a
  # runner, and with more of them, longer.
  for init <- ~w[handed(1,1) gone(0,0,1) gone(0,0,2)] do
    @tag shard: :handoff
    test "a review settles when the machine that took it cannot open its sandbox after all, from #{init}",
         %{proof: proof} do
      assert_ltl(proof, unquote(init), "<> [] settled", fair: ["sandbox-failed" | @handing])
    end
  end

  for init <- ~w[stranded(1,0) stranded(0,1)] do
    @tag shard: :handoff
    test "no machine claims a commit twice as the machines that took it go or cannot, from #{init}",
         %{proof: proof} do
      refute_reachable(proof, unquote(init), "unsafe", [])
    end
  end

  # b is still running its review of an earlier head when a hands the new head to it:
  # a shows the review there until b's run ends, rather than looking again at every
  # :peer_claims and taking the review back (#1836).
  @tag shard: :handoff
  test "a machine that handed its review over does not look again and again while the other runs an earlier head",
       %{proof: proof} do
    refute_reachable(proof, "pending(true)", "polling", [])
    refute_reachable(proof, "pending(true)", "unsafe", [])
    assert_reachable(proof, "pending(false)", "polling")
  end

  # The review a, which cannot open review sandboxes, failed alone gets done once b,
  # which can, connects (#1833).
  @tag shard: :handoff
  test "a review that failed for want of a sandbox gets done when a machine that can run it joins",
       %{proof: proof} do
    assert_ltl(proof, "rejoin", "<> [] boxed", fair: ~w(connect reoffer unoffered) ++ @handing)
    refute_reachable(proof, "rejoin", "unsafe", [])
  end

  # The same with b connected throughout as a's plugin restarts: no {:nodeup, ...} comes,
  # and the plugin offers it on its own; a restart while it offers it, too.
  @tag shard: :handoff
  test "a review that failed for want of a sandbox gets done when its plugin restarts with a machine that can run it connected",
       %{proof: proof} do
    for init <- ~w[restarted(false) restarted(true)] do
      assert_ltl(proof, init, "<> [] boxed", fair: ~w(restart reoffer unoffered) ++ @handing)
      refute_reachable(proof, init, "unsafe", [])
    end
  end

  # The same with a's plugin running throughout as b's restarts, or as b comes to open
  # review sandboxes: b tells a it started, and a offers it the review again, once more
  # if b started while a offered it, too late to take it (#2583).
  @tag shard: :handoff
  test "a review that failed for want of a sandbox gets done when a connected machine's plugin restarts or comes to open sandboxes",
       %{proof: proof} do
    for init <- ~w[peerRestarted peerOffered] do
      assert_ltl(proof, init, "<> [] boxed",
        fair: ~w(restart peer-started reoffer unoffered) ++ @handing
      )

      refute_reachable(proof, init, "unsafe", [])
    end

    assert_ltl(proof, "mended", "<> [] boxed",
      fair: ~w(mend peer-started reoffer unoffered) ++ @handing
    )

    refute_reachable(proof, "mended", "unsafe", [])
  end

  # b took the review from a, which cannot open review sandboxes, and its plugin
  # restarted before the run claimed the commit: some machine that can open them still
  # runs it, rather than b failing it there and refusing a's next take (#2661).
  @tag shard: :handoff
  test "a review taken by a machine whose plugin restarts before it claims the commit gets done there",
       %{proof: proof} do
    assert_ltl(proof, "takeRestarted", "<> [] boxed", fair: ~w(restart turn-finished) ++ @handing)
    refute_reachable(proof, "takeRestarted", "unsafe", [])
  end

  # A take that comes after a stopped waiting for it is stopped, or refused if the
  # withdrawal came first (#1835).
  @tag shard: :handoff
  test "a take that came after the machine handing the review over stopped waiting does not stay",
       %{proof: proof} do
    init = "boxless(0,0,0,0,0,0,0,1)"
    assert_reachable(proof, init, "lateTake")
    refute_deadlock(proof, init, "settledTake", besides: proof.rules -- ["untake"])
  end

  # What the user stopped while a machine handed it over, from here on, is a shard of its
  # own: with the handing over itself it ran past CI's hour.

  # The user stopped a's review while b's take of it was on its way, and a went down,
  # apart from b or only its plugin, for as long as it takes: b may take the review
  # meanwhile, and a tells b once they are back, so b ends with the review stopped and
  # nothing of the take left (#2723, #2725). a tells it only when its plugin starts, a
  # machine connects or a peer's plugin starts; an attempt that fails waits for the
  # next.
  @untaken ~w(restart connect take-late withdrawn untake untaken missed)

  @tag shard: :withdrawn
  test "a review stopped while another machine takes it is withdrawn there however long they are apart",
       %{proof: proof} do
    assert_ltl(proof, "stoppedTake(true)", "<> [] untaken", fair: @untaken)
    refute_reachable(proof, "stoppedTake(true)", "unsafe", [])
  end

  @tag shard: :withdrawn
  test "a review stopped while another machine takes it is withdrawn there however long its plugin is down",
       %{proof: proof} do
    assert_ltl(proof, "stoppedTake(false)", "<> [] untaken", fair: @untaken)
    refute_reachable(proof, "stoppedTake(false)", "unsafe", [])
  end

  # b's run may reach its claim while a cannot say what it has, its plugin starting, and
  # stand down for a before a's withdrawal comes: stopped then too, or b queued the review
  # again once a had it no more, and what the user stopped ran (#2579).
  @tag shard: :withdrawn
  test "a stopped review another machine took is not run there again once withdrawn",
       %{proof: proof} do
    for init <- ~w[stoppedTake(true) stoppedTake(false)],
        do: refute_reachable(proof, init, "resumed", [])

    assert_reachable(proof, "passed(stoppedTake(false))", "resumed")
  end

  # b, connected to a throughout, does not answer in time for a while: it may take the
  # withdrawal and its answer be lost, and a tells it again ({:untake_again, ...}) until
  # an answer comes.
  @tag shard: :withdrawn
  test "a review stopped while another machine takes it is withdrawn there however long that machine does not answer",
       %{proof: proof} do
    assert_ltl(proof, "slow(stoppedTake(false))", "<> [] untaken", fair: ["unmute" | @untaken])
    refute_reachable(proof, "slow(stoppedTake(false))", "unsafe", [])
  end

  # b's plugin goes down as a tells it, and comes back before or after the call's
  # failed answer reaches a: a call is answered as b was when it ran, so b's start
  # while it was under way has a tell b again once that answer is in (#2751).
  @tag shard: :withdrawn
  test "a review stopped while another machine takes it is withdrawn there whether that machine's plugin is back before or after a failed call's answer",
       %{proof: proof} do
    init = "bounced(stoppedTake(false))"
    assert_ltl(proof, init, "<> [] untaken", fair: @untaken)
    refute_reachable(proof, init, "unsafe", [])
  end

  # Before the third round of #2751 a trigger that came while a call was under way
  # was dropped, and the call's failed answer left the withdrawal to a later trigger.
  @tag shard: :withdrawn
  test "a trigger dropped behind a call under way leaves the machine with the review",
       %{proof: proof} do
    assert_raise ExUnit.AssertionError, ~r/untaken fails/, fn ->
      assert_ltl(proof, "dropped(bounced(stoppedTake(false)))", "<> [] untaken", fair: @untaken)
    end
  end

  # Before #2725 the withdrawal was in hand only: apart from b, a lost it.
  @tag shard: :withdrawn
  test "a stopped review's withdrawal kept only in hand is lost while the machines are apart",
       %{proof: proof} do
    assert_raise ExUnit.AssertionError, ~r/untaken fails/, fn ->
      assert_ltl(proof, "forgot(stoppedTake(true))", "<> [] untaken", fair: @untaken)
    end
  end

  # b did not answer a's take in time, so a went on to c, and the user stopped the
  # review as c was asked: both may still take it, and both are told.
  @tag shard: :withdrawn
  test "a review stopped after an earlier machine did not answer its take is withdrawn from both",
       %{proof: proof} do
    assert_ltl(proof, "stoppedTwo(true)", "<> [] untaken", fair: @untaken)
  end

  @tag shard: :withdrawn
  test "no machine claims, starts or posts a commit another has as a review an earlier machine may have taken is stopped",
       %{proof: proof} do
    refute_reachable(proof, "stoppedTwo(true)", "unsafe", [])
  end

  # Before the fix a Stop saved only the take its run was asking for: b's, in hand only,
  # was lost while a was apart.
  @tag shard: :withdrawn
  test "a stop that saves only the last take's withdrawal leaves the earlier machine with the review",
       %{proof: proof} do
    assert_raise ExUnit.AssertionError, ~r/untaken fails/, fn ->
      assert_ltl(proof, "firstForgot(stoppedTwo(true))", "<> [] untaken", fair: @untaken)
    end
  end

  # A review the user stopped at a head stays so at the next looks and after a restart,
  # whether or not an earlier head was reviewed (#3954): queued again there, as before
  # the fix, it runs.
  test "a review the user stopped is not started again at the head it was stopped at",
       %{proof: proof} do
    refute_reachable(proof, "stayed", "runsOn", [])
    assert_reachable(proof, "restless(stayed)", "runsOn")
  end

  # a's plugin restarts as its run asks b to take the review, which then runs on b with
  # no one to stop it: the ask is saved with the review, so a withdraws it (#3952).
  @tag shard: :withdrawn
  test "a review whose machine's plugin restarts while it hands it over runs nowhere once stopped",
       %{proof: proof} do
    for init <- ~w[cut(false) cut(true)] do
      refute_reachable(proof, init, "runsOn", [])
      refute_reachable(proof, init, "unsafe", [])
    end

    assert_reachable(proof, "unsaid(cut(true))", "runsOn")
  end

  # a hands the review to b, which cannot open its sandbox after all and hands it on to
  # c: stopped on a, it stops on c too, whichever of them restarts, or loses its
  # connection to the next, between the steps (#3955).
  @chains ~w[chain(empty) chain(stumbles(a)) chain(stumbles(b)) chain(stumbles(c))
             chain(drops(a,b)) chain(drops(b,c))]

  @tag shard: :withdrawn
  test "a review handed on by the machine that took it runs nowhere once stopped",
       %{proof: proof} do
    for init <- @chains do
      refute_reachable(proof, init, "runsOn", [])
      refute_reachable(proof, init, "unsafe", [])
    end

    assert_reachable(proof, "kept(chain(empty))", "runsOn")
    assert_reachable(proof, "unsaid(chain(stumbles(b)))", "runsOn")
  end

  # Every withdrawal reaches its machine in the end.
  @tag shard: :withdrawn
  test "a stopped review's withdrawals reach every machine that took it", %{proof: proof} do
    for init <- ["cut(true)" | @chains] do
      assert_ltl(proof, init, "<> [] untaken", fair: @untaken ++ @handing)
    end
  end
end
