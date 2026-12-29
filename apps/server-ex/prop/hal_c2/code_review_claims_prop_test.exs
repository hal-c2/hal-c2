defmodule HalC2.CodeReviewClaimsPropTest do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  A state machine model of how the code-review plugin (`plugins/code-review/mc`) shares
  the reviewing of a pull request's commits with another of the user's machines.

  The plugin runs here as in `HalC2.CodeReviewPropTest` (loaded and enabled through
  `HalC2.Plugins`, against the fake GitHub, fake remotes and the fake Codex whose turns
  stay open), reviewing every new head of `acme/api#1` and `acme/api#2` on its own,
  one review at a time, and publishing when asked. The other machine, "laptop", is a
  bare `:peer` node with only a stand-in `HalC2.Plugins.Host`, whose `peer/3` answers
  the rows (queued, running, claimed, published, each maybe holding a claim of the
  other commit) the test gives it, or that its plugin is restarting, or does not answer
  at all, so the plugin sees a peer whose claims the test controls; it takes a review
  handed to it, or refuses it, as the test says. The laptop is a member of this machine's
  cluster, connected at the start or never yet in reach, when this machine has only
  its share of the limits until the two meet. The commands set and clear those rows,
  restart the laptop's plugin, stop it answering and let it answer again (telling no
  one), cut the laptop off and connect it again, push, look,
  ask for reviews, have a flow hand one in (`flow_review`, the watch's own review,
  under its limits), hold checkouts at the fetch, report, stop a run at the agent's usage
  limit, publish, crash the plugin, and put a review on GitHub as the laptop or this
  machine would have just before its plugin stopped, before it saved that it posted
  (or as another user's HAL-C2 would, under their own login). A change of the
  laptop's rows while it is connected, and its plugin coming back, reach the plugin as a real peer's would, by
  `Host.peer/3` calling `claims_changed/0` here. After every step:

  - a run launches its thread only when the connected laptop neither claims the commit
    it checked out at the moment it claims it nor cannot say, restarting its plugin or
    not answering; one that
    does not is back to ready, left to the laptop, and its checkout is gone;
  - what this machine shares (`claims/1`) is the model's row for each review, a commit
    it reviewed held when the review is queued again for another head;
  - the `reviews` snapshot, `elsewhere` included, and the topic clients follow, match
    the model, a review left to the laptop shown out of reach exactly while it is cut
    off;
  - nothing is posted exactly when the connected laptop has published the reviewed
    commit or cannot say, or GitHub already has a review of that commit under the
    user's login; the review is published then, but while the laptop cannot say;
  - when the laptop leaves, a review it had only queued or not yet started is looked
    at again at once, and one it started stays its own while it is away; when it
    tells it no longer has a review this machine left to it, that review is looked at
    again at once; one it still has, or may have while its plugin restarts, shows
    where it is now;
  - paused at the usage limit, this machine shares no queued review, and the user's
    ask that ends the pause (a start or "Look now") still leaves a commit the laptop
    claimed to the laptop;
  - a review the look found starts only while the repository's daily limit has room,
    counting the reviews this machine started and those the connected laptop tells it
    started in the last day (kept once heard, cut off or not); while the laptop cannot
    say, cut off, restarting its plugin or not answering, only this machine's half of
    the limit. One
    over it waits as ready, limited (while the laptop is cut off, for a half), and one
    the user asked for starts anyway and counts;
  - the laptop hears of every start this machine makes while it can say what it
    started, before that start runs, so the two count the same starts once apart;
  - in a case where every review needs a sandbox (`sandbox`), which this machine
    cannot open, a review about to start goes to the laptop while it is connected,
    answering and takes it (`takes`), before it counts toward the limits: it shows
    queued there and launches nothing here. With no laptop that takes it, it runs
    here and fails at its sandbox once it claimed its commit, and three such failures
    in a row pause the queue. A review the user stops while the laptop is taking it
    (`hold_take`) is stopped here, and the laptop, told once it took it, has none; with
    this machine's plugin crashing before the take is answered, the plugin back tells
    the laptop, which refuses the take when it comes;
  - a run checks out only a head whose suppliers were read (`trust`), by a look or
    by the user's start of a review not queued or running, when it started or while
    it was held at the fetch: a push none read fails it at the fetch, before it
    claims or launches anything, as a failure in a row, and the next look reads
    that head;
  - a look the host's rate limit cut short, when it names the time the limit resets,
    arms the next look just past that time and never at the backoff interval; one that
    names none doubles the backoff (to 8 times the poll interval); a clean look
    resets both. The clock the reset is read against is the test's (`:github_clock`),
    moved by `tick`;
  - a review its repository posts on its own (`auto`) that waits because the laptop
    did not answer or was restarting, or because GitHub failed its post with a hiccup
    (`hiccup`: a 502 that lost the post, or an answer cut off after the post landed),
    is posted again by a later look, up to three times and at most once per poll
    interval, however many looks come between (a burst of them spends one), then left
    waiting; a look the rate limit cut short retries none; one the user published is
    never retried, and a published review is never posted twice, one whose answer was
    cut off included. This holds whatever the laptop is called, even a name (which
    its error carries) holding what a rate limit says, such as `laptop429`;
  - a take the laptop holds when it is cut off (`lose_take`: its answer is lost) is
    withdrawn, and the review, unless the user stopped it, goes on to the next
    machine: "tower", a second bare `:peer` node connected in some cases where
    reviews need a sandbox, which holds every take until let go (`release_tower`),
    or, with none, it runs here. The laptop's take, let go while it is away, leaves
    a stale queued row there, of a review the user stopped too (the laptop hears of
    a Stop only once it answers the take). The review keeps the withdrawal, stopped
    or discarded or not, and the laptop is told once it connects again, so that row
    is gone once this machine settles
    (`reconnect` answers the laptop's rows); one back but not answering keeps it
    until it connects again answering. A take the tower holds of a review the
    user stopped is withdrawn once it lands (`release_tower` answers the tower's
    rows). Between the laptop connecting and the withdrawal landing, the stale row
    can show here for a moment; the model reads after it landed, and keeps any other
    review from being handed to the laptop in that moment, which would read it;
  - a review the user discards (`discard`), one not running, is forgotten with its
    checkout, while the withdrawals it still owes the machines that took it are kept
    and told as its own were;
  - a review the laptop hands this machine (`taken`) and then withdraws (`untaken`), as
    the user stopped it there, is stopped here: one queued, and one whose run stood
    down for the laptop, which is not queued again once the laptop has it no more. One
    this machine had queued, running or reviewed before is not the laptop's to stop;
  - a review the user or the laptop stopped, or whose run failed, stays so at the
    commit it was stopped or failed at, whatever this machine reviewed before it and
    whether a look or a flow's push hands it in again: only another commit or the
    user's start runs it again;
  - where reviews need a sandbox, this machine can be the middle one of three: the tower
    hands it a review (`relayed`) which it hands on to the laptop, and then withdraws it
    (`called_off`). The laptop then has none, told at once, or as it answers the take it
    still holds, or, cut off or not answering, once it connects again, whatever this
    machine's plugin did meanwhile. A review back here by then, failed at its sandbox,
    stops too: the laptop back is not offered it again.
  """
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity

  @id "code-review"
  @server HalC2Plugins.CodeReview
  @package Path.expand("../../../../plugins/code-review", __DIR__)
  @support Path.expand("../../test/support", __DIR__)
  @prompt "Review \#{{pr.number}} {{pr.title}} in {{repository}}. answer from gate"
  @keys ["acme/api#1", "acme/api#2"]
  @numbers %{"acme/api#1" => 1, "acme/api#2" => 2}
  # Distinct, so the listing (newest first) comes in the order of `@keys`.
  @updated %{"acme/api#1" => "2026-09-03T00:00:00Z", "acme/api#2" => "2026-09-02T00:00:00Z"}
  @order ~w(running queued publishing waiting failed kept ready published)a
  @statuses Map.new(@order, &{Atom.to_string(&1), &1})
  # The rows the laptop may hold for a pull request: queued or running there but not
  # yet started (soft), or started on a commit (hard).
  @rows [{"queued", false}, {"running", false}, {"running", true}, {"published", true}]
  # How long drain/0 sees nothing change before it calls code-review stuck. Not a
  # deadline for settling: a process ending, or one more held, starts it again.
  @hang_ms 300_000
  # The most reviews a day of the repository; no author limit.
  @per_repository 5
  # 23:58:30 UTC, so a reset a few minutes on is past midnight; the clock the plugin
  # reads a rate limit's reset against (`:github_clock`) starts here and `tick/1` moves it.
  @clock_base DateTime.to_unix(~U[2026-09-01 23:58:30Z], :millisecond)
  # `@peer_publish_retries` of the plugin: how many times an automatic post a peer could
  # not answer for is retried, at most once per poll interval (`@poll_ms`).
  @peer_publish_retries 3
  @poll_ms 60 * 60_000
  @paused "code-review reports: Reviews are paused: the agent hit its usage limit. Queued reviews wait instead of failing one by one."

  setup_all do
    fx = Path.expand("../../tmp/prop/code-review-claims-fixtures-#{System.pid()}", __DIR__)
    File.rm_rf!(fx)
    File.mkdir_p!(Path.join(fx, "holds"))
    shas = remotes(fx)
    ssh = Path.join(fx, "fake-ssh")

    # Serves `git@github.com:acme/<repo>.git` from `remotes/`; while `fetch.hold`
    # exists a fetch waits, its git's pid in `holds/<pid of this script>`.
    File.write!(ssh, """
    #!/bin/sh
    for last; do :; done
    if [ -e #{sh(fx <> "/fetch.hold")} ]; then
      marker=#{sh(fx <> "/holds/")}$$
      echo $PPID > "$marker.tmp" && mv "$marker.tmp" "$marker"
      while [ -e #{sh(fx <> "/fetch.hold")} ] && [ -d #{sh(fx)} ]; do sleep 0.05; done
      rm -f "$marker"
    fi
    cd #{sh(fx <> "/remotes")} && exec sh -c "$last"
    """)

    File.chmod!(ssh, 0o755)
    bin = Path.join(fx, "bin")
    File.mkdir_p!(bin)
    File.ln_s!(Path.join(@support, "fake_gh.py"), Path.join(bin, "gh"))

    vars =
      ~w(PATH FAKE_GH_RULES FAKE_GH_LOG GIT_SSH_COMMAND HAL_C2_FAKE_REMOTES FAKE_CODEX_GATE
         GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0)

    previous_vars = Map.new(vars, &{&1, System.get_env(&1)})

    apps =
      ~w(gh_command codex_command settings_check_ms home cluster_transport cluster_listen github_clock
         code_review_poll_message code_review_take_ms code_review_untake_again_ms
         plugin_compile_cache)a

    previous_apps = Map.new(apps, &{&1, Application.fetch_env(:hal_c2, &1)})

    System.put_env("PATH", bin <> ":" <> System.get_env("PATH"))
    System.put_env("FAKE_GH_RULES", Path.join(fx, "rules.json"))
    System.put_env("FAKE_GH_LOG", Path.join(fx, "calls.jsonl"))
    System.put_env("GIT_SSH_COMMAND", ssh)
    System.put_env("HAL_C2_FAKE_REMOTES", Path.join(fx, "remotes"))
    # The plugin fetches GitHub over HTTPS, which the fake remote answers over SSH.
    System.put_env(%{
      "GIT_CONFIG_COUNT" => "1",
      "GIT_CONFIG_KEY_0" => "url.git@github.com:.insteadOf",
      "GIT_CONFIG_VALUE_0" => "https://github.com/"
    })

    Application.put_env(:hal_c2, :gh_command, "gh")

    Application.put_env(:hal_c2, :codex_command, [
      "python3",
      "-u",
      Path.join(@support, "fake_codex.py")
    ])

    Application.put_env(:hal_c2, :settings_check_ms, nil)
    # Every case loads the plugin afresh, whose source compiles once for the module.
    Application.put_env(:hal_c2, :plugin_compile_cache, true)
    # The cluster keeps its member table and leaves the connections to the test.
    Application.put_env(:hal_c2, :cluster_transport, HalC2.Test.ClusterTable)
    Application.put_env(:hal_c2, :cluster_listen, "127.0.0.1")
    started_distribution = distribute()
    laptop = start_laptop()
    tower = start_laptop("tower", [~c"-kernel", ~c"connect_all", ~c"false"])

    :persistent_term.put({__MODULE__, :fx}, %{
      dir: fx,
      shas: shas,
      laptop: laptop,
      tower: tower
    })

    on_exit(fn ->
      stop_laptop(laptop)
      stop_laptop(tower)
      if started_distribution, do: :net_kernel.stop()

      for {var, value} <- previous_vars,
          do: if(value, do: System.put_env(var, value), else: System.delete_env(var))

      for {key, value} <- previous_apps do
        case value do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end

      File.rm_rf!(fx)
    end)

    :ok
  end

  property "of two connected machines one reviews each commit, and it posts its review once",
    numtests: HalC2.Prop.numtests(60),
    max_size: 40 do
    forall {met, sandbox, auto, machine, tower} <-
             {frequency([{3, true}, {1, false}]), frequency([{3, false}, {1, true}]),
              frequency([{1, false}, {1, true}]), machines(), boolean()} do
      # The tower is connected only in some cases where every review needs a sandbox.
      tower = sandbox and tower

      forall cmds <- commands(__MODULE__, initial_state(met, sandbox, auto, tower)) do
        # A process linked to the case that exits is a problem of the step it exited in
        # (`take_messages/0`); one outside the steps, or anything the case raises, fails
        # it naming what (hal-c2/hal-c2#2719).
        trap_exit do
          HalC2.Prop.explain(
            fn ->
              begin_case(met, sandbox, auto, machine, tower)
              {history, state, result} = run_commands(__MODULE__, cmds)
              left = end_case()

              (result == :ok and left == [])
              |> when_fail(
                IO.puts(HalC2.Prop.report(cmds, history, state, result) <> after_case(left))
              )
              |> aggregate(command_names(cmds))
            end,
            fn -> %{commands: cmds, problems: Enum.reverse(Process.get(:cr_problems, []))} end
          )
        end
      end
    end
  end

  # From hal-c2/hal-c2#1408's merge queue: #1 steps back from the commit the laptop
  # published, and the next start, #2's at a head it had not reviewed, is over the
  # limit. The plugin read the laptop's claims again for the step back while #2 still
  # ran, so #2, held back, never showed the laptop had published its head.
  test "a review the limit holds back shows the head the laptop has" do
    replay([
      {:report, [{"acme/api#1", 1}]},
      {:push, ["acme/api#1"]},
      {:crash, []},
      {:report, [{"acme/api#2", 1}]},
      {:limited, [{"acme/api#1", 2}]},
      {:restarting, [true]},
      {:push, ["acme/api#2"]},
      {:start, ["acme/api#1"]},
      {:refresh, []},
      {:restarting, [false]},
      {:peer_set, ["acme/api#2", {1, {"published", true}, nil}]},
      {:refresh, []},
      {:peer_set, ["acme/api#1", {2, {"published", true}, "failed"}]},
      {:push, ["acme/api#2"]},
      {:start, ["acme/api#1"]},
      {:limited, [{"acme/api#2", 3}]},
      {:refresh, []},
      {:start, ["acme/api#2"]}
    ])
  end

  # From the main check (hal-c2/hal-c2#2149): paused at the usage limit, #2 queued
  # again is pushed to, and the user's start of #1 starts #2 first, at a head no look
  # read. It fails at the fetch, claiming nothing, and #1 runs.
  test "a run fails at a push no look read, and the next queued starts" do
    replay([
      {:report, [{"acme/api#1", 1}]},
      {:limited, [{"acme/api#2", 1}]},
      {:push, ["acme/api#2"]},
      {:start, ["acme/api#1"]}
    ])
  end

  # The usage limit #1 ran into holds #2, reviewed at its first commit, in the queue as
  # the laptop hands it here at its second. Withdrawn there, it never starts: the
  # checkout of its first run goes, as no run comes to replace it.
  test "a queued review the laptop withdraws leaves no checkout of the run before it" do
    replay([
      {:limited, [{"acme/api#1", 1}]},
      {:refresh, []},
      {:report, [{"acme/api#2", 1}]},
      {:push, ["acme/api#2"]},
      {:taken, ["acme/api#2"]},
      {:untaken, ["acme/api#2"]}
    ])
  end

  # #2579 (main check): withdrawn while it waited for #2's run, #1 lost the checkout of
  # its first run, and handing it here again brings none back.
  test "a review handed here again after it was withdrawn has no checkout until it runs" do
    replay(
      [
        {:push, ["acme/api#1"]},
        {:report, [{"acme/api#1", 1}]},
        {:taken, ["acme/api#1"]},
        {:untaken, ["acme/api#1"]},
        {:taken, ["acme/api#1"]}
      ],
      auto: true
    )
  end

  # A peer whose answer stays unsure across two looks a poll interval apart spends
  # only the one retry a single look would, however many looks come between.
  test "a peer restarting across two looks within a poll interval spends only one retry" do
    replay(
      [
        {:restarting, [true]},
        {:report, [{"acme/api#1", 1}]},
        {:refresh, []},
        {:refresh, []}
      ],
      auto: true
    )
  end

  # A post the user asked for is checked against what they saw; a peer unsure of it
  # waits for them, never retried on a later look the way an automatic one is.
  test "a manual post a peer is unsure of is never retried on a later look" do
    replay(
      [
        {:restarting, [true]},
        {:report, [{"acme/api#1", 1}]},
        {:publish, ["acme/api#1"]},
        {:refresh, []}
      ],
      auto: true
    )
  end

  # Four rate-limited looks in a row with no reset time double the backoff three
  # times, then hold at 8 times the poll interval.
  test "a rate limit with no reset caps the backoff at 8 times the poll interval" do
    replay([
      {:limit_look, [:no_reset]},
      {:limit_look, [:no_reset]},
      {:limit_look, [:no_reset]},
      {:limit_look, [:no_reset]}
    ])
  end

  # A peer that stays unsure every poll interval is retried up to the bound, then
  # left to the user: the bound caps retries, not just the interval between them.
  test "a peer unsure beyond the retry bound is left to the user" do
    replay(
      [
        {:restarting, [true]},
        {:report, [{"acme/api#1", 1}]},
        {:tick, [3600]},
        {:refresh, []},
        {:tick, [3600]},
        {:refresh, []},
        {:tick, [3600]},
        {:refresh, []},
        {:tick, [3600]},
        {:refresh, []}
      ],
      auto: true
    )
  end

  # From a flake of `HalC2.CodeReviewTest` (CI run 49038692912): a peer's error names
  # the machine, and one named with `429` in it read as a rate limit, so its post was
  # retried at every look, past the bound.
  test "a silent peer named like a rate limit is retried once per poll interval up to the bound" do
    replay(
      [
        {:silent, [true]},
        {:report, [{"acme/api#1", 1}]},
        {:refresh, []},
        {:refresh, []},
        {:tick, [3600]},
        {:refresh, []},
        {:tick, [3600]},
        {:refresh, []},
        {:tick, [3600]},
        {:refresh, []},
        {:refresh, []}
      ],
      auto: true,
      machine: "laptop429"
    )
  end

  # A look a rate limit cuts short retries no post, even one a peer has been
  # unsure of for over a poll interval.
  test "a review a peer is unsure of is not retried on a look a rate limit cuts short" do
    replay(
      [
        {:restarting, [true]},
        {:report, [{"acme/api#1", 1}]},
        {:tick, [3600]},
        {:limit_look, [:no_reset]}
      ],
      auto: true
    )
  end

  # #2727: GitHub's hiccup left an automatic post waiting for the user for good. A
  # retry posts one the hiccup lost, and finds one that landed though its answer was
  # cut off, posting it no second time.
  test "a post a GitHub hiccup lost is posted again by a later look" do
    replay(
      [
        {:hiccup, [:lost]},
        {:report, [{"acme/api#1", 1}]},
        {:refresh, []},
        {:hiccup, [nil]},
        {:refresh, []},
        {:tick, [3600]},
        {:refresh, []}
      ],
      auto: true
    )
  end

  test "a post that landed though GitHub's answer was cut off is not posted again" do
    replay(
      [
        {:hiccup, [:landed]},
        {:report, [{"acme/api#1", 1}]},
        {:hiccup, [nil]},
        {:refresh, []}
      ],
      auto: true
    )
  end

  # A GitHub that keeps failing is retried up to the bound, then left to the user.
  test "a post GitHub keeps failing is left to the user past the retry bound" do
    replay(
      [
        {:hiccup, [:lost]},
        {:report, [{"acme/api#1", 1}]},
        {:refresh, []},
        {:tick, [3600]},
        {:refresh, []},
        {:tick, [3600]},
        {:refresh, []},
        {:hiccup, [nil]},
        {:tick, [3600]},
        {:refresh, []}
      ],
      auto: true
    )
  end

  # The name the laptop goes by, which a peer's error names: an ordinary one, or one
  # holding what a rate limit says (as an MC's node name with `429` in it does).
  defp machines, do: frequency([{2, "laptop"}, {1, "laptop429"}, {1, "quota-mini"}])

  # `sandbox: true`: every review needs a sandbox this machine cannot open.
  # `auto: true`: the repository posts its reviews on its own. `machine`: the name the
  # laptop goes by. `tower: true`: the tower is connected (with `sandbox`). `met: false`:
  # the laptop was never yet in reach.
  defp replay(steps, opts \\ []) do
    {cmds, history, state, result, left} = run_replay(steps, opts)

    assert result == :ok and left == [],
           HalC2.Prop.report(cmds, history, state, result) <> after_case(left)
  end

  # `before`: run once the case has begun, before the first step.
  defp run_replay(steps, opts) do
    sandbox = Keyword.get(opts, :sandbox, false)
    auto = Keyword.get(opts, :auto, false)
    machine = Keyword.get(opts, :machine, "laptop")
    tower = Keyword.get(opts, :tower, false)
    met = Keyword.get(opts, :met, true)
    Process.flag(:trap_exit, true)
    Process.put(:cr_init_auto, auto)

    cmds =
      [{:init, initial_state(met, sandbox, auto, tower)}] ++
        for {{name, args}, i} <- Enum.with_index(steps, 1),
            do: {:set, {:var, i}, {:call, __MODULE__, name, args}}

    begin_case(met, sandbox, auto, machine, tower)
    Keyword.get(opts, :before, fn -> :ok end).()
    {history, state, result} = run_commands(__MODULE__, cmds)
    {cmds, history, state, result, end_case()}
  end

  defp after_case([]), do: ""
  defp after_case(left), do: "\nAfter the last step:\n" <> Enum.join(left, "\n") <> "\n"

  # #2579 (main check): #1's run stops at the agent's usage limit while the laptop is
  # silent, and the limits hold it back as ready with the checkout its run kept. The
  # host switch dropped it and left that checkout on disk.
  test "a host switch drops a held-back review's checkout with it" do
    replay(
      [
        {:silent, [true]},
        {:limited, [{"acme/api#1", 1}]},
        {:limit_look, [reset: [88, 22]]},
        {:host_change, []}
      ],
      auto: true
    )
  end

  # #2584, #2661: this machine's plugin crashes while the laptop holds the take of #1.
  # Its run had not claimed the commit, so the review is queued again and handed to
  # the laptop again, rather than failed; the laptop answers the run that is gone, then
  # the new one.
  test "a review whose take the laptop answers after this machine's plugin crashed is handed again" do
    replay(
      [
        {:hold_take, [true]},
        {:push, ["acme/api#1"]},
        {:refresh, []},
        {:crash, []},
        {:hold_take, [false]}
      ],
      sandbox: true
    )
  end

  # #2725: the user stops #1 while the laptop holds its take, and this machine's plugin
  # crashes before the take is answered. The plugin back withdraws the take, however
  # long it was gone, and the laptop answering it refuses it, so it has no review of #1.
  test "a review stopped while the laptop holds its take is withdrawn there after a crash" do
    replay(
      [
        {:hold_take, [true]},
        {:push, ["acme/api#1"]},
        {:refresh, []},
        {:stop, ["acme/api#1"]},
        {:crash, []},
        {:hold_take, [false]}
      ],
      sandbox: true
    )
  end

  # #3952 (main check): this machine's plugin crashed twice while the laptop held its
  # take of #2, the user stopping #2 in between. The first crash queued #2 again, which
  # was offered with an ask of its own, and nothing withdrew the first: the laptop, let
  # go, took the stopped review from it.
  for {name, steps} <- [
        {"let go by the laptop", [{:peer_set, ["acme/api#2", nil]}]},
        {"pushed", [{:push, ["acme/api#2"]}, {:refresh, []}]}
      ] do
    test "the take of a review #{name} is withdrawn when a crash cuts it short" do
      replay(
        [{:hold_take, [true]}] ++
          unquote(Macro.escape(steps)) ++
          [
            {:crash, []},
            {:stop, ["acme/api#2"]},
            {:crash, []},
            {:hold_take, [false]}
          ],
        sandbox: true
      )
    end
  end

  # Found by this property: the review handed to the laptop showed its row at the head
  # handed over as a plain row, so the laptop moving on to a newer head let it go, and
  # this machine, which cannot sandbox it, started it again.
  test "a review handed to the laptop stays there as the laptop moves on to a newer head" do
    replay([{:peer_set, ["acme/api#2", {2, {"running", true}, nil}]}], sandbox: true)
  end

  # hal-c2/hal-c2#2719: a process linked to the case that crashes fails the step it
  # crashed in, and the step's check names the process and its reason. The exit is
  # taken first and put back, so it is waiting when the first step looks.
  test "a process linked to the case that crashes fails the step, naming why" do
    crash = fn ->
      pid = spawn_link(fn -> exit(:claims_prop_crash) end)
      receive do: ({:EXIT, ^pid, _} = exit -> send(self(), exit))
    end

    {_cmds, history, _state, result, _left} =
      run_replay([{:peer_set, ["acme/api#2", {2, {"running", true}, nil}]}],
        sandbox: true,
        before: crash
      )

    refute result == :ok
    assert inspect(history, limit: :infinity) =~ "linked to the case, exited: :claims_prop_crash"
  end

  # #2754: the laptop is cut off holding the take of #1, so its answer is lost, and the
  # take lands there with no one asking. #1 fails here for want of a sandbox, and the
  # laptop back is offered it again (`reoffer`), so it has #1 queued as the lost take
  # left it, withdrawn or not: `withdraw/3` is the next replay's. (#2, which the laptop
  # gone leaves here, is discarded first: back, the laptop would take it while its
  # stale row of #1 still shows.)
  test "a take whose answer was lost is offered to the laptop again once it is back" do
    replay(
      [
        {:hold_take, [true]},
        {:push, ["acme/api#1"]},
        {:refresh, []},
        {:lose_take, []},
        {:discard, ["acme/api#2"]},
        {:reconnect, []}
      ],
      sandbox: true
    )
  end

  # #2754, #2773: as above, but the user discards #1 too before the laptop is back, so
  # nothing hands it there again. Only the withdrawal the run left when the take went
  # unanswered (`withdraw/3`), which the discard keeps, drops the row the take left.
  test "a take whose answer was lost is withdrawn from the laptop once it is back" do
    replay(
      [
        {:hold_take, [true]},
        {:push, ["acme/api#1"]},
        {:refresh, []},
        {:lose_take, []},
        {:discard, ["acme/api#2"]},
        {:discard, ["acme/api#1"]},
        {:reconnect, []}
      ],
      sandbox: true
    )
  end

  # #2579 (main check): the laptop's answer to the take of #1 is lost, and it comes back
  # not answering, so the withdrawal cannot reach it and the stale row of #1 stays
  # there (the plugin tells it again a while later, `untake_again`). Cut off again
  # and back answering, it is told, and the row is gone. (#2 is discarded first: back,
  # the laptop would take it while the stale row of #1 still shows.)
  test "a laptop back but not answering keeps the row of a take whose answer was lost" do
    replay(
      [
        {:disconnect, []},
        {:hold_take, [true]},
        {:reconnect, []},
        {:lose_take, []},
        {:silent, [true]},
        {:reconnect, []},
        {:silent, [false]},
        {:disconnect, []},
        {:discard, ["acme/api#2"]},
        {:reconnect, []}
      ],
      sandbox: true
    )
  end

  # #2751, #2754: the laptop's answer to the take of #1 is lost, the run goes on to the
  # tower, and the user stops it there (after discarding #2, which the laptop gone
  # leaves queued here). Both are told: the tower refuses the take, and
  # the laptop back drops the row its take left.
  test "a review stopped after an earlier machine's answer was lost is withdrawn there too" do
    replay(
      [
        {:hold_take, [true]},
        {:push, ["acme/api#1"]},
        {:refresh, []},
        {:lose_take, []},
        {:discard, ["acme/api#2"]},
        {:stop, ["acme/api#1"]},
        {:release_tower, []},
        {:reconnect, []}
      ],
      sandbox: true,
      tower: true
    )
  end

  # #2757: the review the laptop's lost take left behind is discarded before the laptop
  # is back. The withdrawal outlives it, so the laptop back still drops the row.
  test "a discarded review is still withdrawn from a laptop that lost its take" do
    replay(
      [
        {:hold_take, [true]},
        {:push, ["acme/api#1"]},
        {:refresh, []},
        {:lose_take, []},
        {:discard, ["acme/api#2"]},
        {:stop, ["acme/api#1"]},
        {:discard, ["acme/api#1"]},
        {:release_tower, []},
        {:reconnect, []}
      ],
      sandbox: true,
      tower: true
    )
  end

  # #2773: as below, but the laptop is cut off before it answers, so the run withdraws
  # a take whose review is gone (`{:withdrawn, ...}` with no review). The laptop takes
  # it while away, as it hears of a Stop only once it answers the take; back, it is
  # told and has no row of #1. (The run's withdrawal repeats the one the Stop kept.
  # #2 is discarded first: back, the laptop would take it while the stale row of #1
  # still shows.)
  test "a review discarded while the laptop holds a take it then loses is withdrawn there" do
    replay(
      [
        {:hold_take, [true]},
        {:push, ["acme/api#1"]},
        {:refresh, []},
        {:stop, ["acme/api#1"]},
        {:discard, ["acme/api#1"]},
        {:lose_take, []},
        {:discard, ["acme/api#2"]},
        {:reconnect, []}
      ],
      sandbox: true
    )
  end

  # #2773: the laptop's answer to the take of #1 is lost, and with the start it shared
  # and #2's here, this machine's half of the limit holds #1 back: it is ready, and
  # keeps the withdrawal the run left (`withdraw/3`). Then #1 closes, and the look
  # drops it, the withdrawal kept (`forget/2`): the laptop back drops the row the take
  # left.
  test "a review closed while the laptop lost its take is still withdrawn there" do
    replay(lost_take_held_back() ++ [{:close, ["acme/api#1"]}, {:reconnect, []}],
      sandbox: true
    )
  end

  # #2773: as above, but the user switches the host and back, which drops #1 (not
  # started) as a close does, the withdrawal kept.
  test "a review a host switch drops while the laptop lost its take is still withdrawn there" do
    replay(lost_take_held_back() ++ [{:host_change, []}, {:reconnect, []}], sandbox: true)
  end

  defp lost_take_held_back do
    [
      {:peer_started, [true]},
      {:takes, [false]},
      {:push, ["acme/api#2"]},
      {:refresh, []},
      {:takes, [true]},
      {:hold_take, [true]},
      {:push, ["acme/api#1"]},
      {:refresh, []},
      {:lose_take, []},
      {:discard, ["acme/api#2"]}
    ]
  end

  # #3417: with no laptop in reach, #1 (which the user asked for) and #2 fail at their
  # sandboxes, and #1 is pushed. The look on Forgejo still read #1, followed, on GitHub
  # and queued it at its new head, where the limit held it back as ready; the switch
  # back dropped it with the commit it reviewed and its claim, and ran it again.
  test "a host switch keeps a failed review's claim of the commit it reviewed" do
    replay(
      [{:start, ["acme/api#1"]}, {:refresh, []}, {:push, ["acme/api#1"]}, {:host_change, []}],
      sandbox: true,
      met: false
    )
  end

  # #2757: the user stops #1 while the laptop holds its take, and discards it before
  # the laptop answers, which then refuses the take.
  test "a review discarded while the laptop holds its take is refused there" do
    replay(
      [
        {:hold_take, [true]},
        {:push, ["acme/api#1"]},
        {:refresh, []},
        {:stop, ["acme/api#1"]},
        {:discard, ["acme/api#1"]},
        {:hold_take, [false]}
      ],
      sandbox: true
    )
  end

  # #2579 (main check): the user stops #2 while the laptop holds its take, and the
  # laptop is cut off before it answers. Stop tells the laptop only once the take is
  # answered, and that answer is lost, so the take lands there as an unstopped one
  # would: a stale row of #2, which the discard keeps the withdrawal of. The laptop,
  # still away when the tower lets #1 go, still has it.
  test "a stopped review whose take the laptop lost leaves a stale row there until it is back" do
    replay(
      [
        {:push, ["acme/api#2"]},
        {:hold_take, [true]},
        {:start, ["acme/api#2"]},
        {:stop, ["acme/api#2"]},
        {:lose_take, []},
        {:stop, ["acme/api#1"]},
        {:release_tower, []},
        {:discard, ["acme/api#2"]},
        {:hold_take, [false]}
      ],
      sandbox: true,
      tower: true
    )
  end

  # #2579 (main check): the user stops #2 on the laptop, which had handed it here. Its
  # run reaches its claim as the laptop's plugin starts again, and stands down for it;
  # the withdrawal the laptop then tells found nothing queued or running to stop, and
  # the look once the laptop was back queued #2 again.
  test "a review the laptop withdraws after its run stood down for it stays stopped" do
    replay([
      {:discard, ["acme/api#2"]},
      {:hold, [true]},
      {:taken, ["acme/api#2"]},
      {:report, [{"acme/api#1", 1}]},
      {:restarting, [true]},
      {:hold, [false]},
      {:untaken, ["acme/api#2"]},
      {:restarting, [false]},
      {:refresh, []}
    ])
  end

  # --- model ----------------------------------------------------------------------------

  # `prs`: key → its head (1 or 2). `reviews`: key → %{status, run (the run its thread
  # is, nil before the first), seen (the head the last look saw), trust (the head
  # whose suppliers were last read), reviewed, claimed,
  # elsewhere (`{status, claimed}` of the laptop's row where a look or a run left it
  # to the laptop),
  # publish_error, seq (order queued), held (`{reviewed, status}` of the commit it
  # still claims since it was queued again for another head)}. `runs`: key → whether
  # each run so far launched its thread. `posts`: every post that reached GitHub,
  # `{key, reviewed}`. `github`: the reviews on GitHub no post of this run made,
  # `{key, head, whether under the user's login}`. `laptop`: whether it is
  # connected; `restarting`: whether its plugin is restarting, so it cannot say what
  # it has; `silent`: whether, connected, it does not answer at all, so it cannot say
  # either and does not tell when it answers again; `rows`: key → `{head, status,
  # claimed, held}` it shares, `held` the status of a claim of the other head or nil.
  # `held` (of the model): runs held at the fetch. `paused`: stopped at the agent's
  # usage limit, until the user asks for a review. `starts`: the starts this machine
  # counted toward the review limits; `peer`: the laptop's, `{id, whether within the
  # last day}`; `merged`: the ids of those this machine took in, which it keeps;
  # `told`: how many of this machine's starts the laptop heard of. `sandbox`: whether
  # every review needs a sandbox, which this machine cannot open; `takes`: whether the
  # laptop takes such a review; `take_hold`: whether the laptop holds its answer to a
  # take until let go; `handing`: the key of the review whose take the laptop or the
  # tower holds, whether the user stopped it meanwhile, and which holds it
  # (`{key, stopped, :laptop | :tower}`), or nil; `tower`: whether the tower is
  # connected, which takes every review handed to it and holds its answer until let
  # go; `stale`: the keys of the laptop's rows its takes left while it was cut off,
  # which it drops once told; `failures`: the
  # runs that failed in a row, three of which pause the queue; `paused_by`: `:limit`
  # or `:failures`, why it is paused. `hiccup`: how GitHub fails a post, if it does:
  # `:lost` (a 502, the post never reached it) or `:landed` (the post reached it, the
  # answer was cut off). `asks`: key → the laptop's last ask for this machine to take
  # it, until withdrawn, and `ask` of a review the one that queued it; where reviews need
  # a sandbox, the tower's (`relayed`). `landed`: key → the run whose take the laptop
  # has, and `on` of a review the last of its runs the laptop took it from. `at` of a
  # failed review: the head it failed or was stopped at.
  #
  # The plugin reviews every new head of both pull requests on its own, one at a time,
  # and keeps reviews for the user to publish. Its first look finds both at head 1. The
  # laptop is a member of the cluster, connected at the start (`met`) or never yet in
  # reach, when this machine counts it out of reach all the same.
  # `run_commands/2` (used by `replay/2`, not the property) falls back to this; it
  # reads the `auto` setting `replay/2` stashes, so a replayed sequence sees the same
  # initial state its commands were set against.
  def initial_state, do: initial_state(true, false, Process.get(:cr_init_auto, false))

  def initial_state(met, sandbox \\ false, auto \\ false, tower \\ false) do
    look(%{
      prs: Map.new(@keys, &{&1, 1}),
      reviews: %{},
      runs: %{},
      posts: [],
      github: [],
      laptop: met,
      restarting: false,
      silent: false,
      rows: %{},
      hold: false,
      held: [],
      paused: false,
      seq: 0,
      crashes: 0,
      starts: 0,
      peer: [],
      merged: MapSet.new(),
      told: 0,
      sandbox: sandbox,
      takes: true,
      take_hold: false,
      handing: nil,
      tower: tower,
      stale: [],
      closed: [],
      failures: 0,
      paused_by: nil,
      auto: auto,
      clock: @clock_base,
      backoff: 1,
      until: nil,
      problem: nil,
      rate: false,
      hiccup: nil,
      asks: %{},
      asked: 0,
      landed: %{}
    })
  end

  # While the laptop holds a take, the user may stop that review and discard it once
  # stopped, the laptop lets go or is cut off holding it, or this machine's plugin
  # crashes, so the laptop answers a run that is gone.
  def command(%{handing: {key, stopped, :laptop}} = m) do
    frequency(
      [{2, {:call, __MODULE__, :hold_take, [false]}}, {2, {:call, __MODULE__, :lose_take, []}}] ++
        if(stopped,
          do: [{1, {:call, __MODULE__, :discard, [key]}}],
          else: stop_or_discard(m, key)
        ) ++
        if(callable_off?(m, key), do: [{2, {:call, __MODULE__, :called_off, [key]}}], else: []) ++
        if(crash_while_taken?(m), do: [{1, {:call, __MODULE__, :crash, []}}], else: [])
    )
  end

  # The tower lets go only of a take the user stopped, which may be discarded first.
  def command(%{handing: {key, false, :tower}} = m), do: frequency(stop_or_discard(m, key))

  def command(%{handing: {key, true, :tower}}) do
    frequency([
      {3, {:call, __MODULE__, :release_tower, []}},
      {1, {:call, __MODULE__, :discard, [key]}}
    ])
  end

  def command(m) do
    key = oneof(if @keys -- m.closed == [], do: @keys, else: @keys -- m.closed)
    row = {oneof([1, 2]), elements(@rows), oneof([nil, nil, "published", "failed"])}

    launched = for {key, runs} <- m.runs, {true, k} <- Enum.with_index(runs, 1), do: {key, k}

    current =
      for {key, %{run: k}} when k != nil <- m.reviews, Enum.at(m.runs[key], k - 1), do: {key, k}

    running =
      for {key, %{run: k, status: :running}} <- m.reviews, {key, k} in current, do: {key, k}

    run =
      if current == [],
        do: elements(launched),
        else: frequency([{4, elements(current)}, {1, elements(launched)}])

    # Mostly a review that can be published.
    waiting = for {key, %{status: :waiting}} <- m.reviews, do: key

    # A review its repository posts on its own, which a peer could not answer for or
    # GitHub failed: the next looks retry it, so the peer is made to answer, or not, and
    # GitHub to take it, or not.
    retrying =
      for {key, %{status: :waiting, auto: true, publish_error: true}} <- m.reviews, do: key

    published = if waiting == [], do: key, else: frequency([{3, elements(waiting)}, {1, key}])

    # The laptop claiming the commit a run here is about to claim, taking a head
    # this machine has yet to look at, publishing the commit this machine reviewed,
    # or holding any row at all.
    contested =
      for(
        {key, %{status: s}} <- m.reviews,
        s in [:queued, :running],
        do:
          {:call, __MODULE__, :peer_set,
           [
             key,
             oneof([
               {m.prs[key], {"running", true}, nil},
               {3 - m.prs[key], {"queued", false}, "running"}
             ])
           ]}
      ) ++
        for(
          {key, %{status: s, reviewed: r}} <- m.reviews,
          s not in [:queued, :running] and r != m.prs[key],
          do: {:call, __MODULE__, :peer_set, [key, {m.prs[key], elements(@rows), nil}]}
        ) ++
        for {key, %{reviewed: r}} when r != nil <- m.reviews,
            do:
              {:call, __MODULE__, :peer_set,
               [
                 key,
                 oneof([{r, {"published", true}, nil}, {3 - r, {"running", true}, "published"}])
               ]}

    # A review put on GitHub, mostly of the commit a review waiting to be published
    # reviewed.
    landed =
      [{1, {:call, __MODULE__, :on_github, [key, oneof([1, 2]), boolean()]}}] ++
        for {key, %{status: :waiting, reviewed: r}} <- m.reviews,
            do: {6, {:call, __MODULE__, :on_github, [key, r, boolean()]}}

    # The laptop letting go of, or moving on from, a review this machine left to it.
    released =
      for {key, %{elsewhere: e, seen: seen}} when e != nil <- m.reviews,
          row <- [nil, {3 - seen, {"running", true}, nil}],
          do: {:call, __MODULE__, :peer_set, [key, row]}

    peer =
      [{3, {:call, __MODULE__, :peer_set, [key, oneof([nil, row])]}}] ++
        if(contested == [],
          do: [],
          else: [{if(waiting == [], do: 2, else: 4), elements(contested)}]
        ) ++
        if released == [], do: [], else: [{5, elements(released)}]

    # The laptop handing this machine mostly a review its ask queues, and withdrawing it,
    # mostly once its run stood down as the laptop's plugin restarted.
    idle =
      for key <- @keys -- m.closed,
          r = m.reviews[key],
          r[:status] not in [:queued, :running] and (r == nil or r.reviewed != m.prs[key]),
          do: key

    handed = if idle == [], do: key, else: elements(idle)

    asked =
      for {key, ask} <- m.asks, m.reviews[key][:ask] == ask, do: {key, m.reviews[key].status}

    untaken =
      for {key, _} <- m.asks, not m.sandbox, m.reviews[key][:status] != :running do
        weight = if {key, :ready} in asked, do: 12, else: 1
        {weight, {:call, __MODULE__, :untaken, [key]}}
      end

    about_to_run? = Enum.any?(asked, &(elem(&1, 1) == :queued))

    # Mostly cut off once a look or a run left a review to the laptop.
    left? = released != []

    frequency(
      [
        {if(retrying == [], do: 3, else: 8), {:call, __MODULE__, :refresh, []}},
        {3, {:call, __MODULE__, :start, [key]}},
        {2, {:call, __MODULE__, :flow_review, [key, oneof(["opened", "pushed", "commented"])]}},
        {3, {:call, __MODULE__, :push, [key]}},
        {if(waiting == [], do: 2, else: 6), {:call, __MODULE__, :publish, [published]}},
        {2, {:call, __MODULE__, :hold, [boolean()]}},
        {1, {:call, __MODULE__, :peer_started, [frequency([{3, true}, {1, false}])]}},
        {if(retrying == [], do: 2, else: 4), {:call, __MODULE__, :limit_look, [limit_kind()]}},
        {if(retrying == [], do: 1, else: 4),
         {:call, __MODULE__, :tick, [oneof([integer(1, 900), integer(1_800, 5_400)])]}},
        {if(m.restarting or retrying != [] or about_to_run?, do: 4, else: 1),
         {:call, __MODULE__, :restarting, [not m.restarting]}},
        {if(m.silent or retrying != [], do: 4, else: 1),
         {:call, __MODULE__, :silent, [not m.silent]}},
        {if(m.hiccup != nil or retrying != [], do: 4, else: 1),
         {:call, __MODULE__, :hiccup, [if(m.hiccup, do: nil, else: oneof([:lost, :landed]))]}},
        {1, {:call, __MODULE__, :discard, [key]}},
        {1, {:call, __MODULE__, :host_change, []}},
        if(m.laptop,
          do: {if(left?, do: 6, else: 1), {:call, __MODULE__, :disconnect, []}},
          else: {if(m.stale == [], do: 4, else: 8), {:call, __MODULE__, :reconnect, []}}
        )
      ] ++
        peer ++
        landed ++
        untaken ++
        if(tells?(m) and not m.sandbox,
          do: [{if(idle == [], do: 1, else: 6), {:call, __MODULE__, :taken, [handed]}}],
          else: []
        ) ++
        if(launched != [], do: [{6, {:call, __MODULE__, :report, [run]}}], else: []) ++
        if(closable(m) != [],
          do: [{1, {:call, __MODULE__, :close, [elements(closable(m))]}}],
          else: []
        ) ++
        if(running != [],
          do: [{2, {:call, __MODULE__, :limited, [elements(running)]}}],
          else: []
        ) ++
        if(crash_while_taken?(m), do: [{1, {:call, __MODULE__, :crash, []}}], else: []) ++
        relays(m) ++
        if(m.sandbox,
          do: [
            {2, {:call, __MODULE__, :takes, [not m.takes]}},
            {2, {:call, __MODULE__, :hold_take, [not m.take_hold]}}
          ],
          else: []
        )
    )
  end

  # A review the tower hands this machine to hand on, and then withdraws, mostly while
  # the laptop has it or may have it still.
  defp relays(m) do
    for(key <- @keys, relayable?(m, key), do: {2, {:call, __MODULE__, :relayed, [key]}}) ++
      for key <- @keys, callable_off?(m, key) do
        {if(m.reviews[key][:on], do: 6, else: 1), {:call, __MODULE__, :called_off, [key]}}
      end
  end

  # The tower hands over a review this machine knows, at the head it last saw, and that is
  # not under way here.
  defp relayable?(m, key) do
    r = m.reviews[key]

    m.sandbox and key not in m.closed and r != nil and r.status not in [:queued, :running] and
      r.seen == m.prs[key]
  end

  # The tower withdraws a review it handed over. One whose take the laptop holds stops as
  # by the user's Stop: with nothing queued to start in its place.
  defp callable_off?(m, key) do
    m.sandbox and key not in m.closed and is_map_key(m.asks, key) and
      (m.handing == nil or
         (match?({^key, false, _}, m.handing) and
            not Enum.any?(m.reviews, &(elem(&1, 1).status == :queued))))
  end

  # Stopped, the review whose take is held would leave the next queued to start while
  # the take is still held, so the queued go first.
  defp stop_or_discard(m, key) do
    case for({key, %{status: :queued}} <- m.reviews, do: key) do
      [] -> [{3, {:call, __MODULE__, :stop, [key]}}]
      queued -> [{3, {:call, __MODULE__, :discard, [elements(queued)]}}]
    end
  end

  # A pull request once closed stays closed: no command names it again.
  def precondition(m, {:call, _, _, args} = call),
    do: not Enum.any?(m.closed, &names?(args, &1)) and allowed?(m, call)

  defp names?(term, key) when is_binary(term), do: term == key
  defp names?(term, key) when is_tuple(term), do: term |> Tuple.to_list() |> names?(key)
  defp names?(term, key) when is_list(term), do: Enum.any?(term, &names?(&1, key))
  defp names?(_term, _key), do: false

  # A pull request closes with no review of it started: none, or one that shows
  # elsewhere or that a limit holds back.
  defp closable(m),
    do: for(key <- @keys -- m.closed, m.reviews[key][:status] in [nil, :ready], do: key)

  # A take held, only its stop (with nothing queued to start in its place), its
  # discard once stopped or of one queued, or its end.
  defp allowed?(%{handing: {key, stopped, who}} = m, {:call, _, cmd, args}) do
    case {cmd, args} do
      {:discard, [other]} when other != key ->
        m.reviews[other][:status] == :queued

      {:hold_take, [false]} ->
        who == :laptop

      {:lose_take, []} ->
        who == :laptop

      {:release_tower, []} ->
        who == :tower and stopped

      {:called_off, [^key]} ->
        callable_off?(m, key)

      {:stop, [^key]} ->
        not stopped and not Enum.any?(m.reviews, &(elem(&1, 1).status == :queued))

      {:discard, [^key]} ->
        stopped

      {:crash, []} ->
        who == :laptop and crash_while_taken?(m)

      _ ->
        false
    end
  end

  defp allowed?(_m, {:call, _, cmd, _}) when cmd in [:lose_take, :release_tower], do: false

  defp allowed?(_m, {:call, _, :stop, _}), do: false

  defp allowed?(m, {:call, _, cmd, [{key, k}]}) when cmd in [:report, :limited],
    do: Enum.at(m.runs[key] || [], k - 1) == true

  # The laptop hands a review over while its plugin runs, to a machine that needs no
  # sandbox it cannot open. A Stop of a running review is `HalC2.CodeReviewPropTest`'s.
  defp allowed?(m, {:call, _, :taken, [_key]}), do: tells?(m) and not m.sandbox

  defp allowed?(m, {:call, _, :untaken, [key]}),
    do:
      not m.sandbox and m.laptop and is_map_key(m.asks, key) and
        m.reviews[key][:status] != :running

  defp allowed?(m, {:call, _, :relayed, [key]}), do: relayable?(m, key)
  defp allowed?(m, {:call, _, :called_off, [key]}), do: callable_off?(m, key)

  defp allowed?(m, {:call, _, :close, [key]}), do: key in closable(m)
  defp allowed?(m, {:call, _, :disconnect, []}), do: m.laptop
  defp allowed?(m, {:call, _, :reconnect, []}), do: not m.laptop and not reads_stale?(m)
  defp allowed?(m, {:call, _, :crash, []}), do: crash_while_taken?(m)
  defp allowed?(_m, _call), do: true

  # A crash while the laptop holds a take, of a review the user stopped or not. The
  # take of a stopped review outlives the run that asked for it, with nothing asking
  # again: the plugin back withdraws it, and the laptop refuses it once it answers
  # (#2725).
  defp crash_while_taken?(m), do: not m.hold and m.crashes < 2 and not stale_here?(m)

  # Whether the connected laptop, answering, still has stale rows (it came back not
  # answering). The plugin starting tells it of them while it hands it reviews, which
  # may read them first, so no crash then.
  defp stale_here?(m), do: m.laptop and not m.silent and m.stale != []

  # Whether the laptop connecting again would be handed a review other than one whose
  # stale row it is told to drop, and so read its claims while the stale rows may
  # still be there.
  defp reads_stale?(%{stale: []}), do: false

  defp reads_stale?(m) do
    back = reoffer(%{m | laptop: true, rows: Map.drop(m.rows, m.stale)})

    Enum.any?(back.reviews, fn {key, r} ->
      key not in m.stale and r[:handed] == true and m.reviews[key][:handed] != true
    end)
  end

  def next_state(m, _result, call), do: m |> step(call) |> elem(0)

  def postcondition(m, call, observed) do
    {m, reply} = step(m, call)

    expected = %{
      reply: reply,
      view: view(m),
      claims: for({key, r} <- m.reviews, row = shared(m, r), into: %{}, do: {key, row}),
      threads: for({key, runs} <- m.runs, runs != [], into: %{}, do: {key, runs}),
      checkouts: checkouts(m),
      orphans: [],
      posts: Enum.sort(m.posts),
      starts: m.starts + MapSet.size(m.merged),
      told: m.told,
      limit: {m.backoff, m.until},
      problems: problems(m)
    }

    if observed != expected do
      for {field, value} <- expected, observed[field] != value do
        IO.puts(
          "#{inspect(call)}: #{field} expected #{inspect(value, limit: :infinity)}, " <>
            "got #{inspect(observed[field], limit: :infinity)}"
        )
      end
    end

    observed == expected
  end

  # `{model after call, the reply it expects}`; nil is a step with no reply to check.
  # "Look now" is the user's ask too: it ends a pause before the look.
  defp step(m, {:call, _, :refresh, []}), do: {look(%{m | paused: false}), :ok}

  # The pull request closes, and the user's look finds it gone: a review of it not
  # started is dropped, as a discard drops it.
  defp step(m, {:call, _, :close, [key]}),
    do: step(%{m | closed: [key | m.closed]}, {:call, __MODULE__, :refresh, []})

  # The host switched to Forgejo and back: a switch drops the reviews not started, as
  # a discard does, and the look after it finds their pull requests again.
  defp step(m, {:call, _, :host_change, []}) do
    {look(%{m | reviews: Map.reject(m.reviews, fn {_, r} -> r.status == :ready end)}), :ok}
  end

  # The user's ask ends a pause and runs whatever a look left to the laptop: only a
  # claim of the laptop's on the commit checked out keeps it from running.
  defp step(m, {:call, _, :start, [key]}) do
    m = %{m | paused: false}

    # A queued review the user asks for is theirs from then on: the limits no longer
    # hold it back.
    case m.reviews[key] do
      %{status: :queued} = r ->
        r = Map.put(%{r | asked: true}, :asked_at, m.seq)
        {%{m | seq: m.seq + 1} |> put_review(key, r) |> pump(), :ok}

      %{status: :running} ->
        {pump(m), :ok}

      # It reads who supplied the head there is now, as a look does; one the user
      # discarded starts afresh.
      r ->
        r = r || fresh(m.prs[key])
        m = put_review(m, key, %{r | trust: m.prs[key]})
        {m |> queue(key, true) |> pump(), :ok}
    end
  end

  # The laptop hands the pull request over as its user asked for it (`take/1`): it is
  # read afresh, head and suppliers, and queued with the laptop's ask, unless this
  # machine has it queued or running already, or reviewed that head.
  defp step(m, {:call, _, :taken, [key]}) do
    head = m.prs[key]
    ask = m.asked + 1
    m = %{m | asked: ask, asks: Map.put(m.asks, key, ask)}

    case m.reviews[key] do
      _ when m.paused ->
        {m, :error}

      %{claimed: true, reviewed: ^head, status: s} when s in [:waiting, :published] ->
        {m, :ok}

      %{status: s} when s in [:queued, :running] ->
        step(m, {:call, __MODULE__, :start, [key]})

      r ->
        r = Map.put(%{(r || fresh(head)) | seen: head, trust: head}, :ask, ask)
        {m |> put_review(key, r) |> queue(key, true) |> pump(), :ok}
    end
  end

  # The laptop withdraws it (`untake/1`): stopped if that ask queued it and it is still
  # queued, or its run stood down for the laptop. It has no thread to report from.
  defp step(m, {:call, _, :untaken, [key]}) do
    {ask, asks} = Map.pop(m.asks, key)
    m = %{m | asks: asks}

    case m.reviews[key] do
      %{ask: ^ask, status: s} = r when s in [:queued, :ready] ->
        {put_review(m, key, untaken_review(r)), :ok}

      _ ->
        {m, :ok}
    end
  end

  # Withdrawn, a review has no thread to report from, and the checkout its last run kept
  # goes for good: handed here again, it waits in the queue without one.
  defp untaken_review(r), do: r |> stopped() |> Map.merge(%{untaken: true, dropped: r.run})

  # The tower hands this machine a review, whose sandboxes are gone as its run starts:
  # queued with the tower's ask as the user's own, it goes on to the next machine.
  defp step(%{paused: true} = m, {:call, _, :relayed, [key]}),
    do: {%{m | asked: m.asked + 1, asks: Map.put(m.asks, key, m.asked + 1)}, :error}

  defp step(m, {:call, _, :relayed, [key]}) do
    ask = m.asked + 1
    m = %{m | asked: ask, asks: Map.put(m.asks, key, ask)}
    {m |> put_review(key, Map.put(m.reviews[key], :ask, ask)) |> queue(key, true) |> pump(), :ok}
  end

  # The tower withdraws it, and the laptop hears of it in turn. The reply is the
  # laptop's rows once that settled.
  defp step(m, {:call, _, :called_off, [key]}) do
    {ask, asks} = Map.pop(m.asks, key)
    m = %{m | asks: asks}

    m =
      case m.reviews[key] do
        %{ask: ^ask, status: :running} = r ->
          m = %{m | handing: put_elem(m.handing, 1, true)}
          m |> put_review(key, stopped(r)) |> take_back(key) |> pump()

        %{ask: ^ask, status: s} = r when s in [:queued, :ready] ->
          m |> put_review(key, untaken_review(r)) |> take_back(key)

        # Back here, it failed for want of a sandbox: offered to no one again.
        %{ask: ^ask} = r ->
          m |> put_review(key, Map.delete(r, :unboxed)) |> take_back(key)

        _ ->
          m
      end

    {m, m.rows}
  end

  # A flow hands in the pull request (`review_from_flow/3`): it is looked at alone, as
  # a look would, and a review it queues starts, or steps back from the laptop's claim,
  # as the watch's own does. It ends no pause and no rate limit's wait.
  # Handed in for a comment it queues nothing, as no one trusted wrote any.
  defp step(m, {:call, _, :flow_review, [key, "commented"]}),
    do: {m |> look_at(key, :comment) |> pump(), :ok}

  defp step(m, {:call, _, :flow_review, [key, _kind]}),
    do: {m |> look_at(key, :flow) |> pump(), :ok}

  defp step(m, {:call, _, :push, [key]}),
    do: {%{m | prs: Map.update!(m.prs, key, &(3 - &1))}, :ok}

  defp step(m, {:call, _, :peer_set, [key, row]}) do
    rows =
      case row do
        nil -> Map.delete(m.rows, key)
        {head, {status, claimed}, held} -> Map.put(m.rows, key, {head, status, claimed, held})
      end

    m = %{m | rows: rows}
    {if(tells?(m), do: peer_claims(m), else: m), :ok}
  end

  # A plugin restarting answers that it cannot say; once back, it tells this machine.
  defp step(m, {:call, _, :restarting, [on]}) do
    m = %{m | restarting: on}
    {if(tells?(m), do: peer_claims(m), else: m), :ok}
  end

  # A laptop that does not answer says nothing when it answers again.
  defp step(m, {:call, _, :silent, [on]}), do: {%{m | silent: on}, :ok}

  defp step(m, {:call, _, :hiccup, [kind]}), do: {%{m | hiccup: kind}, :ok}

  # What a look had left to the laptop and the laptop had not started is looked at
  # again once it is gone; a commit it started stays its own.
  defp step(m, {:call, _, :disconnect, []}) do
    m = %{m | laptop: false}

    soft =
      for {key, %{elsewhere: {_, false}} = r} <- m.reviews,
          into: %{},
          do: {key, %{r | elsewhere: nil}}

    if soft != %{},
      do: {look(%{m | reviews: Map.merge(m.reviews, soft)}), :ok},
      else: {m, :ok}
  end

  # Back, the laptop is told of the takes withdrawn from it while it was away, and
  # drops the stale rows they left. One back not answering cannot be told: it keeps
  # them until it connects again, as the plugin tells it again only a while later
  # (`untake_again`). The reply is its rows once that settled.
  defp step(m, {:call, _, :reconnect, []}) do
    m = %{m | laptop: true}

    m =
      if m.silent,
        do: reoffer(m),
        else: reoffer(told(m, m.stale))

    {m, m.rows}
  end

  defp step(m, {:call, _, :hold, [true]}), do: {%{m | hold: true}, :ok}

  defp step(m, {:call, _, :hold, [false]}) do
    held = m.held
    m = %{m | hold: false, held: []}
    {Enum.reduce(held, m, fn {key, k}, m -> resolve(m, key, k) end), :ok}
  end

  defp step(m, {:call, _, :report, [{key, k}]}) do
    case m.reviews[key] do
      # A run's first report is final: one waiting has reported.
      %{run: ^k, status: s} = r when s in [:running, :failed] and not is_map_key(r, :untaken) ->
        m = %{m | failures: 0}

        r = %{
          r
          | status: :waiting,
            publish_error: false,
            auto: m.auto,
            retries: 0,
            retried_at: nil
        }

        m = m |> put_review(key, r) |> pump()
        # A repository that posts on its own does, before the agent hears of it.
        {if(m.auto, do: m |> attempt(key) |> elem(0), else: m), :ok}

      _ ->
        {m, :error}
    end
  end

  # The run waits in the queue again, and nothing starts until the user asks.
  defp step(m, {:call, _, :limited, [{key, k}]}) do
    case m.reviews[key] do
      %{run: ^k, status: :running} ->
        m = queue(m, key, m.reviews[key].asked)
        {%{m | paused: true, paused_by: :limit, failures: 0}, nil}

      _ ->
        {m, nil}
    end
  end

  defp step(m, {:call, _, :publish, [key]}) do
    case m.reviews[key] do
      # The user's post is never retried on a later look.
      %{status: :waiting} = r -> attempt(put_review(m, key, %{r | auto: false, retries: 0}), key)
      _ -> {m, :error}
    end
  end

  # A look at GitHub that read nothing of the pull requests but had `kind` to say: a
  # rate limit with the time it resets (one or two), one without, or another problem.
  defp step(m, {:call, _, :limit_look, [kind]}) do
    {backoff, until, rate} =
      case kind do
        {:reset, offsets} -> {1, Enum.min(for o <- offsets, do: m.clock + o * 1_000), true}
        :no_reset -> {min(m.backoff * 2, 8), nil, true}
        :plain -> {1, nil, false}
      end

    timer =
      cond do
        {backoff, until} == {m.backoff, m.until} -> :kept
        until -> :reset
        true -> :backoff
      end

    m = %{m | paused: false, backoff: backoff, until: until, rate: rate}
    m = %{m | problem: limit_text(kind, m.clock)}
    # A look the rate limit cut short retries no post.
    {m |> pump() |> republish(), {:ok, timer}}
  end

  defp step(m, {:call, _, :tick, [seconds]}), do: {%{m | clock: m.clock + seconds * 1_000}, :ok}

  # The laptop started a review, today or (`recent` false) over a day ago.
  defp step(m, {:call, _, :peer_started, [recent]}),
    do: {%{m | peer: m.peer ++ [{"laptop-#{length(m.peer) + 1}", recent}]}, :ok}

  defp step(m, {:call, _, :on_github, [key, head, mine]}),
    do: {%{m | github: m.github ++ [{key, head, mine}]}, :ok}

  defp step(m, {:call, _, :takes, [on]}), do: {%{m | takes: on}, :ok}

  defp step(m, {:call, _, :hold_take, [true]}), do: {%{m | take_hold: true}, :ok}

  # Let go, the laptop takes the review it held: this machine shows it there, or, the
  # user having stopped it, tells the laptop, which then has none. Its reply is the
  # laptop's rows once all that is settled.
  defp step(%{handing: {key, stopped, :laptop}} = m, {:call, _, :hold_take, [false]}) do
    m = %{m | take_hold: false, handing: nil}

    m =
      if stopped,
        do: %{m | rows: Map.delete(m.rows, key), landed: Map.delete(m.landed, key)},
        else: handed(m, key, m.reviews[key])

    {m, m.rows}
  end

  defp step(m, {:call, _, :hold_take, [false]}), do: {%{m | take_hold: false}, m.rows}

  # The laptop is cut off holding the take, which it lets go while away: it has the
  # review queued at the head there is now, a stale row this machine cannot read. The
  # run withdraws the take, which the laptop is told of once back (`reconnect`), and
  # goes on, unless the user stopped it: to the tower, or with none, it runs here, its
  # thread id the one it had for the take. One the user stopped leaves the same row:
  # the run tells the laptop of a Stop only once the take is answered (`{:handed,
  # ...}`), and that answer is lost, so the review keeps the withdrawal (a discard
  # too) until the laptop is back.
  defp step(%{handing: {key, stopped, :laptop}} = m, {:call, _, :lose_take, []}) do
    row = {m.prs[key], "queued", false, nil}
    run = length(m.runs[key])

    m = %{
      m
      | handing: nil,
        take_hold: false,
        rows: Map.put(m.rows, key, row),
        landed: Map.put(m.landed, key, run),
        stale: Enum.uniq(m.stale ++ [key])
    }

    {m, :ok} = step(m, {:call, __MODULE__, :disconnect, []})
    {if(stopped, do: m, else: carry_on(m, key)), :ok}
  end

  # The tower lets go of the take of a review the user stopped, and is told the review
  # was withdrawn: it has none. The reply is its rows once that settled.
  defp step(%{handing: {_key, true, :tower}} = m, {:call, _, :release_tower, []}),
    do: {%{m | handing: nil}, %{}}

  # The user discards a review not running: it is gone, and the next queued starts. A
  # look finds its pull request afresh.
  defp step(m, {:call, _, :discard, [key]}) do
    case m.reviews[key] do
      %{status: status} when status != :running ->
        {pump(%{m | reviews: Map.delete(m.reviews, key)}), :ok}

      _ ->
        {m, :error}
    end
  end

  # The user stops the review the laptop or the tower is taking: it failed here,
  # stopped.
  defp step(%{handing: {key, false, who}} = m, {:call, _, :stop, [key]}) do
    m = %{m | handing: {key, true, who}}
    {m |> put_review(key, stopped(m.reviews[key])) |> take_back(key) |> pump(), :ok}
  end

  # The plugin starts again from what it saved, and looks. A run past its claim goes on
  # with its agent (#3618); one offered again failed as it was; one that had not claimed
  # its commit yet, as one the laptop holds the take of, is queued again (#2661), and
  # whatever the laptop answers that run goes nowhere. The take of one the user stopped
  # is withdrawn from the laptop, which then refuses it, its rows as they were (#2725).
  # It counts failures in a row afresh.
  defp step(m, {:call, _, :crash, []}) do
    m =
      Enum.reduce(m.reviews, %{m | handing: nil}, fn {key, r}, m ->
        r = Map.delete(%{r | elsewhere: nil}, :handed)

        cond do
          r.status == :running and r[:reoffer] != nil -> put_review(m, key, unoffered(r))
          r.status == :running and not r.claimed -> m |> put_review(key, r) |> queue(key, r.asked)
          true -> put_review(m, key, r)
        end
      end)

    m = %{m | crashes: m.crashes + 1, failures: 0}
    {look(if m.laptop, do: reoffer(m), else: m), nil}
  end

  # Posting the waiting review of `key`: the laptop's and GitHub's say of its commit
  # decides, as when the user publishes it.
  defp attempt(m, key) do
    %{reviewed: reviewed} = r = m.reviews[key]

    cond do
      {reviewed, "published"} in Enum.map(laptop_rows(m, key), &Tuple.delete_at(&1, 2)) ->
        {put_review(m, key, %{r | status: :published, publish_error: false, retries: 0}),
         :refused}

      # The laptop cannot say whether it posted, so the post waits for it.
      m.laptop and m.silent ->
        {put_review(m, key, %{r | publish_error: true}), :silent}

      m.laptop and m.restarting ->
        {put_review(m, key, %{r | publish_error: true}), :restarting}

      {key, reviewed} in m.posts or {key, reviewed, true} in m.github ->
        {put_review(m, key, %{r | status: :published, publish_error: false, retries: 0}),
         :on_github}

      # GitHub's hiccup: the post waits, though one whose answer was cut off landed.
      m.hiccup == :lost ->
        {put_review(m, key, %{r | publish_error: true}), :error}

      m.hiccup == :landed ->
        m = put_review(m, key, %{r | publish_error: true})
        {%{m | posts: m.posts ++ [{key, reviewed}]}, :error}

      true ->
        m = put_review(m, key, %{r | status: :published, publish_error: false, retries: 0})
        {%{m | posts: m.posts ++ [{key, reviewed}]}, :ok}
    end
  end

  # Every look but one a rate limit cut short tries again the post of a review its
  # repository publishes on its own that a peer could not answer for or GitHub failed
  # with a hiccup, up to `@peer_publish_retries` times and once per poll interval, so a
  # burst of looks spends one retry; one the user published is left to the user.
  defp republish(%{rate: true} = m), do: m

  defp republish(m) do
    Enum.reduce(@keys, m, fn key, m ->
      case m.reviews[key] do
        %{status: :waiting, publish_error: true, auto: true, retries: n, retried_at: at} = r
        when n < @peer_publish_retries ->
          if at == nil or m.clock - at >= @poll_ms,
            do:
              m
              |> put_review(key, %{r | retries: n + 1, retried_at: m.clock})
              |> attempt(key)
              |> elem(0),
            else: m

        _ ->
          m
      end
    end)
  end

  defp limit_kind do
    offset = integer(-40, 150)

    frequency([
      {4, {:reset, oneof([vector(1, offset), vector(2, offset)])}},
      {2, :no_reset},
      {1, :plain}
    ])
  end

  # What the plugin says of a look of `kind` at `clock` (a reset is a time of day, UTC).
  defp limit_text({:reset, offsets}, clock) do
    Enum.map_join(offsets, " ", fn offset ->
      time =
        (clock + offset * 1_000)
        |> DateTime.from_unix!(:millisecond)
        |> Calendar.strftime("%H:%M:%S")

      "github.com's rate limit was reached; calls are paused until it resets at #{time} UTC."
    end)
  end

  defp limit_text(:no_reset, _clock),
    do: "forgejo.example's rate limit was reached. Try again in a few minutes."

  defp limit_text(:plain, _clock), do: "github.com did not answer."

  defp problems(m) do
    paused = String.replace_prefix(paused_text(m.paused_by), "code-review reports: ", "")

    case Enum.reject([m.problem, m.paused && paused], &(&1 in [nil, false])) do
      [] -> []
      problems -> ["code-review reports: " <> Enum.join(problems, " ")]
    end
  end

  defp put_review(m, key, review), do: %{m | reviews: Map.put(m.reviews, key, review)}

  # Stopped at the head whose suppliers this machine read last, which its run checks out.
  defp stopped(r), do: r |> Map.delete(:reoffer) |> Map.merge(%{status: :failed, at: r.trust})

  # The review of `key` ends here, and so does the last take of it the laptop answered
  # (`on`), if the laptop took none since: its row goes, or is stale until the laptop
  # connects again answering.
  defp take_back(m, key) do
    {on, r} = Map.pop(m.reviews[key], :on)
    m = put_review(m, key, r)

    cond do
      on == nil or m.landed[key] != on -> m
      m.laptop and not m.silent -> told(m, [key])
      true -> %{m | stale: Enum.uniq(m.stale ++ [key])}
    end
  end

  # The laptop hears the takes of `keys` were withdrawn, and drops what they left.
  defp told(m, keys) do
    %{
      m
      | rows: Map.drop(m.rows, keys),
        landed: Map.drop(m.landed, keys),
        stale: m.stale -- keys
    }
  end

  # Whether the laptop tells this machine its claims changed: it does when connected,
  # answering, and its plugin runs.
  defp tells?(m), do: m.laptop and not m.restarting and not m.silent

  # Whether the connected laptop cannot say what it has: its plugin is restarting, or
  # it does not answer.
  defp unsure?(m), do: m.laptop and (m.restarting or m.silent)

  # A limit holds a review back for the day, or for the half of it this machine had
  # while the laptop could not say, until the laptop is connected again.
  defp held_back?(m, r), do: r.limited == :day or (r.limited == :apart and not m.laptop)

  # This machine read the laptop's claims again, told by the laptop or after a run
  # stepped back: each review this machine has not taken up at the head it saw shows
  # where the laptop has it now, and one the laptop let go of is looked at again at
  # once. A laptop restarting its plugin, or not answering, still has what it had.
  defp peer_claims(m) do
    changed =
      for {key, r} <- m.reviews,
          r.status not in [:queued, :running] and r.reviewed != r.seen,
          other <-
            [
              laptop_status(m, key, r.seen) || away(m, r, r.seen) ||
                handed_there(m, key, r, r.seen)
            ],
          other != r.elsewhere,
          other != nil or not unsure?(m),
          into: %{},
          do:
            {key,
             Map.put(%{r | elsewhere: other}, :handed, other != nil and still_handed?(r, r.seen))}

    m = %{m | reviews: Map.merge(m.reviews, changed)}
    if Enum.any?(changed, fn {_, r} -> r.elsewhere == nil end), do: look(m), else: m
  end

  # What a review handed to the laptop at `head` (`handed/3`) shows, while the laptop
  # has the pull request queued or running at any head: one still running an earlier
  # head has the handed one queued behind that run. Nothing once it has neither.
  defp handed_there(m, key, %{handed: true, seen: head, elsewhere: other}, head)
       when other != nil do
    case laptop_rows(m, key) do
      [{_, status, _} | _] when status in ["queued", "running"] -> other
      _ -> nil
    end
  end

  defp handed_there(_m, _key, _review, _head), do: nil

  # The laptop's row at the head a review was handed to it at keeps it handed.
  defp still_handed?(review, head),
    do: match?(%{handed: true, seen: ^head}, review)

  # The laptop's `{status, claimed}` of `key` at `head`, a claim over a queued one.
  defp laptop_status(m, key, head) do
    rows = for {^head, _, _} = row <- laptop_rows(m, key), do: row

    case Enum.sort_by(rows, &elem(&1, 2)) do
      [] -> nil
      rows -> rows |> List.last() |> Tuple.delete_at(0)
    end
  end

  # What `review` showed of a commit the laptop started at `head`, while the laptop
  # is cut off: it has it still.
  defp away(%{laptop: false}, %{elsewhere: {_, true} = other, seen: head}, head), do: other
  defp away(_m, _review, _head), do: nil

  # The laptop's rows of `key` as this machine reads them, `{head, status, claimed}`,
  # a commit it holds behind a review queued again among them. One cut off, restarting
  # its plugin or not answering, has none.
  defp laptop_rows(%{laptop: true, restarting: false, silent: false, rows: rows}, key) do
    case rows[key] do
      nil -> []
      {head, status, claimed, nil} -> [{head, status, claimed}]
      {head, status, claimed, held} -> [{head, status, claimed}, {3 - head, held, true}]
    end
  end

  defp laptop_rows(_m, _key), do: []

  defp fresh(head) do
    %{
      status: :ready,
      run: nil,
      seen: head,
      trust: head,
      reviewed: nil,
      claimed: false,
      elsewhere: nil,
      publish_error: false,
      # `autoPost` and `publishRetries` of a waiting review: whether the repository
      # posts it on its own, and how many looks retried a post a peer could not answer for.
      auto: false,
      retries: 0,
      # The clock when the last retry was spent: the next waits a poll interval.
      retried_at: nil,
      seq: nil,
      held: nil,
      # Whether the user asked for its run, which the review limits count but never
      # hold back, and whether a limit held its start back: false, `:day` for the
      # whole limit, `:apart` for this machine's half while the laptop could not say.
      asked: false,
      limited: false
    }
  end

  # Queued for a head other than the one it reviewed, a review still holds that commit,
  # and what became of it.
  defp queue(m, key, asked) do
    r = m.reviews[key]

    held =
      if r.claimed and r.reviewed != nil and r.reviewed != r.seen,
        do: {r.reviewed, Atom.to_string(r.status)},
        else: r.held

    review = %{
      r
      | status: :queued,
        asked: asked,
        limited: false,
        held: held,
        seq: m.seq + 1,
        claimed: false,
        elsewhere: nil,
        publish_error: false
    }

    %{
      put_review(m, key, Map.drop(review, [:unboxed, :reoffer, :handed, :untaken, :at]))
      | seq: m.seq + 1
    }
  end

  # A look at both open pull requests, in the listing's order. Any row of the laptop's
  # at the head seen now leaves the review to it, unless this machine reviewed that head.
  defp look(m) do
    # A look that read the pull requests ends a rate limit's wait and backoff.
    m = %{m | backoff: 1, until: nil, problem: nil, rate: false}
    # A closed pull request is listed no longer: a review of it not started goes.
    gone = fn {key, r} -> key in m.closed and r.status == :ready end
    m = %{m | reviews: Map.reject(m.reviews, gone)}

    Enum.reduce(@keys -- m.closed, m, &look_at(&2, &1, :look))
    |> pump()
    |> republish()
  end

  # What a look (`:look`), or a flow handing in the pull request (`:flow`, or `:comment`
  # for a comment on it), makes of
  # `key` at its head now. A flow's review is the watch's own, held by the limits. A
  # review stopped or failed at that head (`at`) waits for another or the user's start.
  defp look_at(m, key, how) do
    head = m.prs[key]
    known = m.reviews[key]
    reviewed = known && known.reviewed

    kept = handed_there(m, key, known, head)
    other = laptop_status(m, key, head) || away(m, known, head)

    {other, kept} =
      if other, do: {other, still_handed?(known, head)}, else: {kept, kept != nil}

    seen = %{(known || fresh(head)) | seen: head, trust: head, elsewhere: nil}
    seen = Map.put(seen, :handed, kept)

    cond do
      known && known.status in [:queued, :running] ->
        put_review(m, key, seen)

      other && reviewed != head ->
        put_review(m, key, %{seen | elsewhere: other})

      known && known.status == :failed && known.at == head ->
        put_review(m, key, seen)

      reviewed == head ->
        put_review(m, key, seen)

      how == :comment ->
        put_review(m, key, seen)

      # A review a limit held back today waits for the user's ask, or one held for the
      # laptop until the laptop is back.
      held_back?(m, seen) ->
        put_review(m, key, seen)

      true ->
        m |> put_review(key, seen) |> queue(key, false)
    end
  end

  # Starts the oldest queued review while none runs and the queue is not paused, unless
  # it goes to the laptop or the tower first (`hand_off/4`); held at the fetch while the hold is on.
  defp pump(%{paused: true} = m), do: m

  defp pump(m) do
    running = Enum.any?(m.reviews, fn {_, r} -> r.status == :running end)

    queued =
      m.reviews
      |> Enum.filter(fn {_, r} -> r.status == :queued end)
      # One the user asked to start now goes first, the rest oldest first.
      |> Enum.sort_by(fn {_, r} -> {r[:asked_at] == nil, r[:asked_at], r.seq} end)

    case {running, queued} do
      {false, [{key, r} | _]} ->
        cond do
          m.sandbox and m.takes and tells?(m) -> hand_off(m, key, r, :laptop)
          m.sandbox and m.tower -> hand_off(m, key, r, :tower)
          m.sandbox and r[:reoffer] -> unoffer(m, key, r)
          true -> budget(m, key, Map.delete(r, :reoffer))
        end

      _ ->
        m
    end
  end

  # A review that needs a sandbox goes to the laptop that takes it, before the limits
  # count it: queued there, it shows so here, and its thread id here never launches;
  # the checkout of the run before is gone, as when a run starts. The laptop's row of
  # it is a queued one at the head there is now. While the laptop holds its take, the
  # review runs here until it answers.
  # The tower holds every take until let go.
  defp hand_off(m, key, r, who) do
    runs = (m.runs[key] || []) ++ [false]
    r = Map.delete(%{r | run: length(runs)}, :asked_at)
    m = %{m | runs: Map.put(m.runs, key, runs)}

    if who == :tower or m.take_hold,
      do: %{m | handing: {key, false, who}} |> put_review(key, %{r | status: :running}),
      else: handed(m, key, r)
  end

  # The run of a take the laptop did not answer goes on: to the tower, or with none, as
  # one no machine took, its thread id the one it had for the take.
  defp carry_on(%{tower: true} = m, key), do: %{m | handing: {key, false, :tower}}

  defp carry_on(m, key) do
    m = %{m | runs: Map.update!(m.runs, key, &Enum.drop(&1, -1))}
    r = m.reviews[key]
    if r[:reoffer], do: unoffer(m, key, r), else: budget(m, key, Map.delete(r, :reoffer))
  end

  # A take that lands where a stale row of the review shows replaces that row, and the
  # withdrawal of the take before it no longer drops it.
  defp handed(m, key, r) do
    # One offered again never reviewed the head it failed at.
    r = if r[:reoffer], do: %{r | reviewed: nil}, else: r
    r = Map.delete(r, :reoffer)

    %{
      m
      | rows: Map.put(m.rows, key, {m.prs[key], "queued", false, nil}),
        landed: Map.put(m.landed, key, r.run),
        stale: List.delete(m.stale, key)
    }
    |> put_review(
      key,
      Map.merge(%{r | status: :ready, elsewhere: {"queued", false}}, %{handed: true, on: r.run})
    )
    |> pump()
    |> peer_claims()
  end

  # The reviews that failed here for want of a sandbox, at the head they saw, are
  # queued again when the laptop connects, or this plugin starts with it connected, to
  # be handed to it; unless the queue is paused.
  defp reoffer(%{paused: true} = m), do: m

  defp reoffer(m) do
    offered = for {key, %{unboxed: true} = r} <- m.reviews, r.reviewed == r.seen, do: {key, r}

    if offered == [],
      do: m,
      else:
        offered
        |> Enum.reduce(m, fn {key, r}, m ->
          m = queue(m, key, r.asked)
          put_review(m, key, Map.put(m.reviews[key], :reoffer, r))
        end)
        |> pump()
  end

  # A review offered again that the laptop does not take fails again as it was,
  # without its claim and without counting as a failure, never launching the thread id
  # it had for the offer; the next queued starts.
  defp unoffer(m, key, r) do
    runs = (m.runs[key] || []) ++ [false]

    %{m | runs: Map.put(m.runs, key, runs)}
    |> put_review(key, unoffered(r))
    |> pump()
  end

  defp unoffered(%{reoffer: failed} = r) do
    back =
      Map.merge(
        Map.delete(r, :reoffer),
        Map.take(failed, ~w(status run reviewed elsewhere limited held unboxed publish_error at)a)
      )

    %{back | claimed: false}
  end

  # The start is counted with the laptop's of the last day, if it can say them; one
  # the watch would start over the limit goes back to ready, and if it has not reviewed
  # the head it saw, reads the laptop's claims again, as a run stepping back does. It
  # had a thread id of its own, which never launches, and the checkout of the run
  # before stays.
  defp budget(m, key, r) do
    m =
      if tells?(m),
        do: %{m | merged: MapSet.union(m.merged, MapSet.new(for {id, true} <- m.peer, do: id))},
        else: m

    limit = if tells?(m), do: @per_repository, else: div(@per_repository, 2)

    if not r.asked and m.starts + MapSet.size(m.merged) >= limit,
      do:
        %{m | runs: Map.update(m.runs, key, [false], &(&1 ++ [false]))}
        |> put_review(key, %{r | status: :ready, limited: if(tells?(m), do: :day, else: :apart)})
        |> pump()
        |> then(&if(r.reviewed != r.seen, do: peer_claims(&1), else: &1)),
      else:
        launch(
          %{m | starts: m.starts + 1, told: m.told + if(tells?(m), do: 1, else: 0)},
          key,
          r
        )
  end

  defp launch(m, key, r) do
    runs = (m.runs[key] || []) ++ [false]

    # `trusted`: the head whose suppliers were read when it started.
    r = %{r | status: :running, run: length(runs)} |> Map.delete(:asked_at)
    m = %{put_review(m, key, Map.put(r, :trusted, r.trust)) | runs: Map.put(m.runs, key, runs)}

    if m.hold,
      do: %{m | held: m.held ++ [{key, length(runs)}]},
      else: resolve(m, key, length(runs))
  end

  # Run `k` of `key` checks out the head there is now and claims it, unless the
  # connected laptop claimed that commit, or cannot say (restarting its plugin, or not
  # answering):
  # then it steps back, the next queued starts, and it reads the laptop's claims again.
  # A head whose suppliers were not read, at the start or since, fails it before all
  # that.
  defp resolve(m, key, k) do
    case m.reviews[key] do
      %{status: :running, run: ^k} = r ->
        head = m.prs[key]

        other =
          Enum.find_value(laptop_rows(m, key), fn
            {^head, status, true} -> {status, true}
            _ -> nil
          end) || if(unsure?(m), do: {"queued", false})

        cond do
          head not in [r.trust, r.trusted] ->
            m |> put_review(key, stopped(r)) |> failed_run() |> pump()

          other != nil ->
            m
            |> put_review(key, %{r | status: :ready, claimed: false, elsewhere: other})
            |> pump()
            |> peer_claims()

          # Claimed, its sandbox cannot open here: it fails, launching nothing, and
          # the next queued starts.
          m.sandbox ->
            m
            |> put_review(
              key,
              Map.merge(
                %{r | status: :failed, reviewed: head, claimed: true},
                %{unboxed: true, at: head}
              )
            )
            |> failed_run()
            |> pump()

          true ->
            m = put_review(m, key, %{r | reviewed: head, claimed: true})
            %{m | runs: Map.update!(m.runs, key, &List.replace_at(&1, k - 1, true))}
        end

      _ ->
        m
    end
  end

  # Three failures in a row pause the queue, and the count starts again.
  defp failed_run(%{failures: 2} = m), do: %{m | failures: 0, paused: true, paused_by: :failures}
  defp failed_run(m), do: %{m | failures: m.failures + 1}

  defp paused_text(:failures),
    do: "code-review reports: Reviews are paused after repeated failures."

  defp paused_text(_), do: @paused

  # What this machine shares of a review, `{head, status, claimed, held}`: the commit
  # it started on, or the head it is about to start or has queued (unless paused, when
  # what waits is left to others), with any commit it holds from before it was queued
  # again; with neither, the commit it holds.
  defp shared(m, r) do
    status = Atom.to_string(r.status)

    row =
      cond do
        r.claimed and r.reviewed != nil -> {r.reviewed, status, true}
        r.status == :running or (r.status == :queued and not m.paused) -> {r.seen, status, false}
        true -> nil
      end

    case {row, r.held} do
      {nil, nil} ->
        nil

      {nil, {sha, held}} ->
        {sha, held, true, nil}

      {{sha, status, claimed}, {other, held}}
      when {other, held, true} != {sha, status, claimed} ->
        {sha, status, claimed, {other, held, true}}

      {{sha, status, claimed}, _} ->
        {sha, status, claimed, nil}
    end
  end

  defp view(m) do
    m.reviews
    |> Enum.sort_by(fn {key, r} ->
      {Enum.find_index(@order, &(&1 == r.status)), -@numbers[key]}
    end)
    |> Enum.map(fn {key, r} ->
      run = if r.status in [:queued, :ready] or r[:untaken], do: nil, else: r.run

      {key, r.status, run, r.seen, r.reviewed, r.elsewhere, r.publish_error, held_back?(m, r),
       if(r.status == :waiting, do: {r.auto, r.retries})}
    end)
  end

  # A review's checkout stays from its run's launch until its next run starts, or the
  # laptop withdraws it.
  defp checkouts(m) do
    Enum.count(m.reviews, fn {key, r} ->
      r.run != nil and r[:dropped] != r.run and Enum.at(m.runs[key], r.run - 1)
    end)
  end

  # --- commands ---------------------------------------------------------------------------

  def refresh, do: observe(reply(call("refresh", %{})))

  def start(key),
    do: observe(reply(call("start", %{"repository" => "acme/api", "number" => @numbers[key]})))

  # A flow's `code-review.review` node handing in the pull request on `kind`.
  def flow_review(key, kind),
    do:
      observe(
        reply(apply(@server, :review_from_flow, ["acme/api", @numbers[key], [event_kind: kind]]))
      )

  # The laptop hands this machine the review of `key`, which its user asked for.
  def taken(key) do
    ask = Process.get(:cr_ask, 0) + 1
    Process.put(:cr_ask, ask)
    Process.put({:cr_ask, key}, ask)
    from = to_string(laptop().node)

    observe(
      reply(apply(@server, :take, [Map.merge(ask(key), %{"trigger" => "user", "from" => from})]))
    )
  end

  # The laptop withdraws the last review of `key` it handed this machine.
  def untaken(key), do: observe(reply(apply(@server, :untake, [ask(key)])))

  # The tower hands this machine the review of `key`, whose sandboxes are gone as its run
  # starts: past `take/1`, which found them, it is as the take queues it.
  def relayed(key) do
    ask = Process.get(:cr_ask, 0) + 1
    Process.put(:cr_ask, ask)
    Process.put({:cr_ask, key}, ask)
    {:ok, state} = get_state(Process.whereis(@server))

    pr =
      Map.merge(state.reviews[key], %{
        "ask" => "laptop-#{ask}",
        "from" => to_string(tower().node),
        "sandbox" => true,
        "sandboxTier" => "os"
      })

    observe(reply(GenServer.call(@server, {:take, pr, "user"})))
  end

  # The tower withdraws the last review of `key` it handed this machine. The reply is
  # the laptop's rows once this machine settled, telling it included.
  def called_off(key) do
    {:ok, _} = apply(@server, :untake, [ask(key)])
    observed = observe(:ok)
    %{observed | reply: peer_rows()}
  end

  defp ask(key),
    do: %{
      "repository" => "acme/api",
      "number" => @numbers[key],
      "ask" => "laptop-#{Process.get({:cr_ask, key})}"
    }

  def push(key) do
    world = Process.get(:cr_world)
    head = 3 - world[key]

    git!(fx_dir(), [
      "--git-dir",
      bare(),
      "update-ref",
      "refs/pull/#{@numbers[key]}/head",
      sha(key, head)
    ])

    put_world(Map.put(world, key, head))
    observe(:ok)
  end

  def peer_set(key, row) do
    rows = :peer.call(laptop().pid, :persistent_term, :get, [:cr_peer_rows, %{}])

    rows =
      case row do
        nil ->
          Map.delete(rows, key)

        {head, {status, claimed}, held} ->
          row = %{"sha" => sha(key, head), "status" => status, "claimed" => claimed}

          held =
            held && %{"sha" => sha(key, 3 - head), "status" => held, "claimed" => true}

          Map.put(rows, key, if(held, do: Map.put(row, "held", held), else: row))
      end

    :ok = :peer.call(laptop().pid, :persistent_term, :put, [:cr_peer_rows, rows])
    tell()
    observe(:ok)
  end

  # The laptop shares a review it started an hour ago, or (`recent` false) two days ago.
  def peer_started(recent) do
    starts = :peer.call(laptop().pid, :persistent_term, :get, [:cr_peer_starts, []])
    hours = if recent, do: 1, else: 48

    row = %{
      "id" => "laptop-#{length(starts) + 1}",
      "at" => DateTime.utc_now() |> DateTime.add(-hours * 3600, :second) |> DateTime.to_iso8601(),
      "repository" => "acme/api",
      "author" => "octocat"
    }

    :ok = :peer.call(laptop().pid, :persistent_term, :put, [:cr_peer_starts, starts ++ [row]])
    observe(:ok)
  end

  # The laptop's plugin restarting, so it answers that it cannot say what it has, and
  # back, when it tells this machine.
  def restarting(on) do
    :ok = :peer.call(laptop().pid, :persistent_term, :put, [:cr_peer_restarting, on])
    if not on, do: tell()
    observe(:ok)
  end

  # The laptop able to open review sandboxes, so it takes the reviews this machine
  # hands it, or (`on` false) not, so it refuses them.
  def takes(on) do
    :ok = :peer.call(laptop().pid, :persistent_term, :put, [:cr_peer_takes, on])
    observe(:ok)
  end

  # The laptop holds its answer to the next take until let go (`on` false), when it
  # answers the one it holds.
  def hold_take(true) do
    :ok = :peer.call(laptop().pid, :persistent_term, :put, [:cr_peer_take_hold, true])
    observe(:ok)
  end

  # The reply is the laptop's rows, read once the take it held has written its row and
  # this machine has settled, telling the laptop of a Stop included.
  def hold_take(false) do
    release_take()
    observed = observe(:ok)
    %{observed | reply: peer_rows()}
  end

  # Back once the take the laptop held has answered.
  defp release_take do
    :ok = :peer.call(laptop().pid, :persistent_term, :put, [:cr_peer_take_hold, false])
    let_go(laptop().pid)
  end

  # On the peer, over its own channel: one cut off from this machine still gets it.
  defp let_go(peer), do: :ok = :peer.call(peer, HalC2.Plugins.Host, :let_go, [])

  # The laptop's (or `peer`'s) rows as the model has them, `{head, status, claimed, held
  # status}`.
  defp peer_rows(peer \\ laptop().pid) do
    for {key, row} <- :peer.call(peer, :persistent_term, :get, [:cr_peer_rows, %{}]),
        into: %{},
        do: {key, {head(row["sha"]), row["status"], row["claimed"], row["held"]["status"]}}
  end

  # The user's Stop of the review of `key`.
  def stop(key), do: observe(reply(call("stop", %{"key" => key})))

  # The laptop connected but not answering (as one too busy to, within the time
  # `Host.peers/4` gives it), so this machine cannot tell what it has; answering
  # again, it tells no one.
  def silent(on) do
    :ok = :peer.call(laptop().pid, :persistent_term, :put, [:cr_peer_silent, on])
    observe(:ok)
  end

  # Told as a real peer's `Host.peers/4` tells it; one cut off, not answering, or whose
  # plugin is restarting, tells no one. The plugin has the message by the time the call
  # returns.
  defp tell do
    %{pid: peer, node: node} = laptop()

    if node in Node.list() and
         not :peer.call(peer, :persistent_term, :get, [:cr_peer_restarting, false]) and
         not :peer.call(peer, :persistent_term, :get, [:cr_peer_silent, false]) do
      case :peer.call(peer, :erpc, :call, [
             node(),
             HalC2.Plugins.Host,
             :peer,
             [@id, :claims_changed, []]
           ]) do
        {:ok, %{"result" => :ok}} -> :ok
        other -> problem("claims_changed answered #{inspect(other)}")
      end
    end
  end

  # Cut off: once the plugin heard, by what it publishes when it had left a review to
  # the laptop (one the laptop had not started gone, the rest shown out of reach) or
  # held one while the laptop was apart before (shown held again), and by the laptop's
  # own nodedown here otherwise.
  def disconnect do
    cut_off()
    observe(:ok)
  end

  defp cut_off do
    node = laptop().node
    gone = to_string(node)
    on? = &match?(%{"node" => ^gone}, &1["elsewhere"])
    apart? = &(gone in List.wrap(&1["limited"]["apart"]))
    {:ok, state} = get_state(Process.whereis(@server))
    left? = Enum.any?(state.reviews, fn {_, r} -> on?.(r) or apart?.(r) end)
    held = for {key, r} <- state.reviews, apart?.(r), do: key
    true = Node.disconnect(node)

    receive do
      {:nodedown, ^node} -> :ok
    after
      10_000 -> problem("#{gone} never went down")
    end

    shown? =
      &((not on?.(&1) or
           (&1["elsewhere"]["claimed"] == true and &1["elsewhere"]["away"] == true)) and
          (&1["key"] not in held or apart?.(&1)))

    if left?, do: await_topic(&Enum.all?(&1["reviews"], shown?))
  end

  # The laptop cut off while it holds a take, and kept out of reach until `reconnect`,
  # so nothing this machine tells it lands before then; away, it lets the take go.
  def lose_take do
    HalC2.Prop.Epmd.put(HalC2.Cluster.host(laptop().id), {127, 0, 0, 1}, 1)
    cut_off()
    release_take()
    observe(:ok)
  end

  # The tower lets go of the take it holds. The reply is its rows once this machine
  # settled.
  def release_tower do
    let_go(tower().pid)
    observed = observe(:ok)
    %{observed | reply: peer_rows(tower().pid)}
  end

  # The pull request `key` closes on GitHub, and the user asks for a look.
  def close(key) do
    Process.put(:cr_closed, [key | Process.get(:cr_closed)])
    put_world(Process.get(:cr_world))
    refresh()
  end

  # The user switches the host to Forgejo and back, each switch's look over before
  # the next.
  def host_change do
    for host <- ["forgejo", "github"] do
      {:ok, _} =
        HalC2.Plugins.handle("saveSettings", %{
          "id" => @id,
          "settings" => Map.put(Process.get(:cr_settings), "host", host)
        })

      drain()
    end

    observe(:ok)
  end

  # The user's discard of the review of `key`, naming the run the list shows.
  def discard(key) do
    shown = Enum.find(GenServer.call(@server, :snapshot)["reviews"], &(&1["key"] == key))
    observe(reply(call("discard", %{"key" => key, "threadId" => shown["threadId"]})))
  end

  # Back: once the plugin heard, by what it publishes when it had left a review to the
  # laptop, no longer shown out of reach, or held one while the laptop was apart, no
  # longer shown held, and by the laptop's own nodeup here otherwise. The reply is the
  # laptop's rows once this machine settled, telling it of the takes withdrawn included.
  def reconnect do
    node = laptop().node
    back = to_string(node)

    on? =
      &(match?(%{"node" => ^back}, &1["elsewhere"]) or back in List.wrap(&1["limited"]["apart"]))

    {:ok, state} = get_state(Process.whereis(@server))
    left? = Enum.any?(state.reviews, fn {_, r} -> on?.(r) end)
    reach_laptop()
    true = Node.connect(node)

    receive do
      {:nodeup, ^node} -> :ok
    after
      10_000 -> problem("#{node} never came up")
    end

    if left?,
      do:
        await_topic(
          &Enum.all?(&1["reviews"], fn r ->
            not on?.(r) or
              (r["elsewhere"]["away"] in [nil, false] and r["limited"]["apart"] == nil)
          end)
        )

    :global.sync([node])
    observed = observe(:ok)
    %{observed | reply: peer_rows()}
  end

  def hold(true) do
    File.write!(fx_path("fetch.hold"), "")
    observe(:ok)
  end

  def hold(false) do
    File.rm(fx_path("fetch.hold"))
    observe(:ok)
  end

  def report({key, k}) do
    arguments = %{"verdict" => "approve", "summary" => "Looks right.", "comments" => []}

    case HalC2.Plugins.call_tool("code_review_report", arguments, tid(key, k)) do
      {:ok, _} -> observe(:ok)
      _ -> observe(:error)
    end
  end

  # The provider's usage limit ends run `k`'s turn; the limit resets long after any case.
  def limited({key, k}) do
    event = %{
      "type" => "turn.finished",
      "threadId" => tid(key, k),
      "status" => "failed",
      "errorClass" => "usage_limit",
      "error" => "Subscription quota exhausted.",
      "resetAt" => "2999-01-01T00:00:00Z"
    }

    apply(@server, :handle_event, [event, %{}])
    observe(nil)
  end

  # A review of `key` at `head` posted with the plugin's marker, under the user's login
  # when `mine` and another user's otherwise.
  def on_github(key, head, mine) do
    Process.put(:cr_github, Process.get(:cr_github) ++ [{key, head, mine}])
    observe(:ok)
  end

  def publish(key) do
    # GitHub answers with what has been posted by now.
    put_world(Process.get(:cr_world))

    shown = Enum.find(GenServer.call(@server, :snapshot)["reviews"], &(&1["key"] == key))

    preview =
      with {:ok, preview} <- call("preview", %{"key" => key}), do: preview, else: (_ -> %{})

    case call("publish", %{
           "key" => key,
           "version" => shown && shown["version"],
           "verdict" => preview["verdict"]
         }) do
      {:ok, snapshot} ->
        note = Enum.find_value(snapshot["reviews"], &(&1["key"] == key && &1["publishNote"]))

        observe(
          cond do
            note == nil -> :ok
            note =~ "#{machine()} already posted its review of this commit." -> :refused
            note =~ "The review of this commit is already on the pull request." -> :on_github
            true -> :error
          end
        )

      {:error, %{"message" => message}} ->
        observe(
          cond do
            message =~ "#{machine()} already posted its review of this commit." ->
              :refused

            message =~ "#{machine()} is restarting code review; try again." ->
              :restarting

            message =~ "#{machine()} did not answer whether it posted this review; try again." ->
              :silent

            message =~ "The review of this commit is already on the pull request." ->
              :on_github

            true ->
              :error
          end
        )
    end
  end

  # A look that read nothing of the pull requests but `kind` of GitHub, as the user's
  # "Look now" ends: the plugin's poll state and the timer it armed are read before the
  # plugin settles other work.
  def limit_look(kind) do
    pid = Process.whereis(@server)
    {:ok, before} = get_state(pid)
    clock = :atomics.get(Process.get(:cr_clock), 1)

    found = %{
      at: System.monotonic_time(),
      entries: [],
      read: [],
      closed: [],
      problem: limit_text(kind, clock),
      unwatched: [],
      unknown_sizes: []
    }

    :ok = GenServer.call(@server, {:looked, found, :asked})
    {:ok, now} = get_state(pid)
    observe({:ok, timer_class(before, now, clock)})
  end

  # How the timer the plugin holds after a look differs from before it: kept, or armed
  # anew just past the reset (`:reset`) or at the backoff of the poll interval.
  defp timer_class(%{timer: timer}, %{timer: timer}, _clock), do: :kept

  defp timer_class(_before, %{timer: timer} = now, clock) do
    remaining = is_reference(timer) && Process.read_timer(timer)

    case now.poll_until do
      until when is_integer(until) ->
        wait = max(until - clock, 0)
        if remaining in (wait + 1_000)..(wait + 5_000), do: :reset, else: {:armed, remaining}

      nil ->
        wait = @poll_ms * now.poll_backoff
        if remaining in (wait - 5_000)..wait, do: :backoff, else: {:armed, remaining}
    end
  end

  # Time passing, for the reset the plugin reads a rate limit against.
  def tick(seconds) do
    :atomics.add(Process.get(:cr_clock), 1, seconds * 1_000)
    observe(:ok)
  end

  def crash do
    pid = Process.whereis(@server)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    receive do: ({:DOWN, ^ref, :process, _, _} -> :ok)
    await_restart(pid)
    observe(nil, :restarted)
  end

  defp call(method, input),
    do: HalC2.Plugins.handle("call", %{"id" => @id, "method" => method, "input" => input})

  defp reply({:ok, _}), do: :ok
  defp reply({:error, _}), do: :error

  # GitHub failing every post from now on: `:lost` with a 502, the post never reaching
  # it; `:landed` with an answer cut off, the post on it; nil not at all. The posts made
  # so far are sorted into those GitHub has and those it lost first.
  def hiccup(kind) do
    calls()
    Process.put(:cr_hiccup, kind)
    observe(:ok)
  end

  defp tid(key, k), do: Enum.at(Process.get(:cr_tids)[key] || [], k - 1)

  # --- observing --------------------------------------------------------------------------

  # Waits for the plugin to settle, then reads what the model checks. `restarts` says
  # whether the step replaces the plugin process (`:restarted`) or keeps it (`:same`).
  defp observe(reply, restarts \\ :same) do
    drain()
    # The plugin host is done with what it had in hand, however loaded the machine.
    :sys.get_state(HalC2.Plugins, :infinity)
    take_messages()
    pid = Process.whereis(@server)
    before = Process.get(:cr_pid)

    case restarts do
      :same when pid != before ->
        problem("code-review's process changed: #{inspect(before)} → #{inspect(pid)}")

      :restarted when pid == before ->
        problem("code-review was not restarted")

      _ ->
        :ok
    end

    Process.put(:cr_pid, pid)
    snapshot = GenServer.call(@server, :snapshot)
    if snapshot["problem"], do: problem("code-review reports: #{snapshot["problem"]}")
    published = snapshot |> JSON.encode!() |> JSON.decode!()

    if Process.get(:cr_topic) != published,
      do: problem("the reviews topic is behind: #{inspect(Process.get(:cr_topic))}")

    # Compiled when the plugin starts, so unknown to the compiler here.
    claims =
      for {key, row} <- apply(@server, :claims, [@keys]),
          into: %{},
          do: {key, {head(row["sha"]), row["status"], row["claimed"], held(row["held"])}}

    # GitHub answers the next step with what has been posted by now.
    put_world(Process.get(:cr_world))

    %{
      reply: reply,
      view: Enum.map(snapshot["reviews"], &review_view/1),
      claims: claims,
      threads: threads(),
      checkouts: length(checkout_dirs()),
      orphans: orphans(),
      posts: Enum.sort(posts()),
      starts: length(apply(@server, :starts, [])),
      told: length(:peer.call(laptop().pid, :persistent_term, :get, [:cr_peer_told, []])),
      limit: limit_state(pid),
      problems: Process.put(:cr_problems, []) |> Enum.reverse()
    }
  end

  # The plugin's poll backoff and the instant it waits for a rate limit's reset.
  defp limit_state(pid) do
    case get_state(pid) do
      {:ok, state} -> {state.poll_backoff, state.poll_until}
      other -> other
    end
  end

  defp review_view(r) do
    key = r["key"]
    machine = machine()
    gone = to_string(laptop().node)
    # Shown out of reach exactly while the laptop is cut off.
    away = gone not in Enum.map(Node.list(), &to_string/1)

    elsewhere =
      case r["elsewhere"] do
        nil ->
          nil

        %{"machine" => ^machine, "node" => ^gone, "status" => status, "away" => ^away} = other ->
          {status, other["claimed"] == true}

        other ->
          {:unexpected, other}
      end

    {key, @statuses[r["status"]], run(key, r["threadId"]), head(r["headSha"]),
     head(r["reviewedSha"]), elsewhere, r["publishError"] != nil, r["limited"] != nil,
     if(r["status"] == "waiting", do: {r["autoPost"] == true, r["publishRetries"]})}
  end

  # The run a thread id is: its place among the thread ids seen for the review, in
  # every snapshot the plugin published, so a run that stepped back counts too.
  defp run(_key, nil), do: nil

  defp run(key, tid) do
    tids = Process.get(:cr_tids)
    seen = tids[key] || []

    case Enum.find_index(seen, &(&1 == tid)) do
      nil ->
        Process.put(:cr_tids, Map.put(tids, key, seen ++ [tid]))
        length(seen) + 1

      i ->
        i + 1
    end
  end

  defp held(nil), do: nil
  defp held(row), do: {head(row["sha"]), row["status"], row["claimed"]}

  defp head(nil), do: nil
  defp head(sha), do: Map.get(fx().heads, sha, {:unknown, sha})

  # Whether each run seen launched its thread.
  defp threads do
    for {key, tids} <- Process.get(:cr_tids), into: %{}, do: {key, Enum.map(tids, &thread?/1)}
  end

  defp thread?(tid) do
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(tid))
    HalC2.StreamState.get(state, "thread")[tid] != nil
  end

  defp checkout_dirs,
    do: Path.wildcard(Path.join([data_dir(), "checkouts", "*", "pr-*", "*"]))

  # Checkouts on disk that no saved review points at.
  defp orphans do
    saved =
      case File.read(Path.join(data_dir(), "reviews.json")) do
        {:ok, text} ->
          for {_, r} <- JSON.decode!(text)["reviews"],
              r["checkout"],
              do: Path.expand(r["checkout"])

        _ ->
          []
      end

    Enum.reject(checkout_dirs(), &(Path.expand(&1) in saved))
  end

  defp data_dir, do: Path.join([HalC2.Paths.data_dir(), "plugin-data", @id])

  # Every review posted to the fake GitHub: `{key, head}`.
  defp posts do
    calls()
    |> Enum.flat_map(fn call ->
      args = Enum.join(call["args"] || [], " ")

      case Regex.run(~r{--method POST .*repos/acme/api/pulls/(\d+)/reviews}, args) do
        [_, number] -> [{"acme/api##{number}", head(JSON.decode!(call["stdin"])["commit_id"])}]
        nil -> []
      end
    end)
  end

  # The body of every review posted to the fake GitHub: `{key, body}`.
  defp posted_bodies do
    for call <- calls(),
        [_, number] <-
          [
            Regex.run(
              ~r{--method POST .*repos/acme/api/pulls/(\d+)/reviews},
              Enum.join(call["args"] || [], " ")
            )
          ],
        do: {"acme/api##{number}", JSON.decode!(call["stdin"])["body"]}
  end

  # The calls made to the fake GitHub, but those `hiccup(:lost)` lost: each call logged
  # since the last read was made under the hiccup there is now.
  defp calls do
    lines = fx_path("calls.jsonl") |> File.read!() |> String.split("\n", trim: true)
    seen = Process.get(:cr_lines, 0)

    lost =
      if Process.get(:cr_hiccup) == :lost,
        do: MapSet.union(Process.get(:cr_lost), MapSet.new(seen..(length(lines) - 1)//1)),
        else: Process.get(:cr_lost)

    Process.put(:cr_lost, lost)
    Process.put(:cr_lines, length(lines))
    for {line, i} <- Enum.with_index(lines), i not in lost, do: JSON.decode!(line)
  end

  defp take_messages do
    receive do
      {:hal_c2_plugin_topic, _, @id, "reviews", value} ->
        topic(value)
        take_messages()

      # A process linked to the case (a task a call made here, say) that crashed.
      {:EXIT, pid, reason} when reason != :normal ->
        problem(
          "#{inspect(pid)}, linked to the case, exited: #{inspect(reason, limit: :infinity)}"
        )

        take_messages()

      _ ->
        take_messages()
    after
      0 -> :ok
    end
  end

  # Every snapshot published names the runs started by then.
  defp topic(value) do
    Process.put(:cr_topic, value)
    for r <- value["reviews"] || [], do: run(r["key"], r["threadId"])
  end

  # Takes what the plugin publishes until a snapshot satisfies `done?`.
  defp await_topic(done?) do
    receive do
      {:hal_c2_plugin_topic, _, @id, "reviews", value} ->
        topic(value)
        if not done?.(value), do: await_topic(done?)
    after
      10_000 -> problem("code-review never published what was awaited")
    end
  end

  defp problem(text), do: Process.put(:cr_problems, [text | Process.get(:cr_problems, [])])

  # --- settling -------------------------------------------------------------------------

  # Returns once the plugin has nothing in flight but runs held at the fetch, and has
  # heard from everything that ended. It waits on what it is waiting for, not a clock:
  # only `@hang_ms` with nothing changing makes it give up, naming where each process is.
  defp drain, do: drain(nil, System.monotonic_time(:millisecond), false)

  defp drain(seen, since, settled_once) do
    with pid when is_pid(pid) <- Process.whereis(@server),
         before = watched(pid),
         {:ok, state} <- get_state(pid) do
      kids = kids(pid)
      held = parked(state)
      now = {Enum.sort(kids), held, state.polling}
      since = if now == seen, do: since, else: System.monotonic_time(:millisecond)
      settled? = state.polling == nil and length(kids) == held

      cond do
        settled? and settled_once ->
          :ok

        # Once more, for what the processes that just ended told it.
        settled? ->
          drain(now, since, true)

        await_any(Enum.uniq(before ++ kids), holding?(), since + @hang_ms) == :stuck and
            unchanged?(pid, now) ->
          problem(
            "code-review stuck: nothing changed for #{div(@hang_ms, 1000)} s, #{length(kids)} processes, #{held} held, polling: #{state.polling != nil}" <>
              Enum.map_join([pid | kids], &whereabouts/1)
          )

        true ->
          drain(now, since, false)
      end
    else
      _ -> :ok
    end
  end

  # A wait that ran out looks once more before calling it a stall: what changed in its
  # last stretch (polling cleared, a process ended) is progress, and the wait starts over.
  defp unchanged?(pid, seen) do
    case get_state(pid) do
      {:ok, state} ->
        kids = kids(pid)
        {Enum.sort(kids), parked(state), state.polling} == seen

      _ ->
        false
    end
  end

  # `:gone` for a server that ended. One that does not answer is stuck, and says where.
  defp get_state(pid) do
    {:ok, :sys.get_state(pid, @hang_ms)}
  catch
    :exit, {:timeout, _} ->
      problem("code-review did not answer for #{div(@hang_ms, 1000)} s" <> whereabouts(pid))

    :exit, _ ->
      :gone
  end

  defp kids(pid) do
    {:parent, parent} = Process.info(pid, :parent)
    {:links, links} = Process.info(pid, :links)
    Enum.filter(links, &(is_pid(&1) and &1 != parent))
  end

  # What drain/3 waits on, taken before it reads the state: the processes code-review
  # links and those it monitors. A look that ended is gone from its links before the
  # server hears it ended, and a state read meanwhile still shows it polling; while the
  # server has not heard, it still monitors the look, so waiting on that wakes on it.
  defp watched(pid) do
    case Process.info(pid, :monitors) do
      {:monitors, monitors} -> kids(pid) ++ for({:process, p} <- monitors, is_pid(p), do: p)
      nil -> []
    end
  end

  # Back on one of `pids` ending (one that already has wakes it at once), or `:stuck`
  # at `until`. A run reaching a hold ends nothing and sends nothing: fake-ssh writes a
  # file, the laptop keeps its take in a persistent term, and the tower, while on, holds
  # every take it gets. So while a hold is set it also
  # looks again every 20 ms, as it does with nothing to wait on: a look that ended
  # between the state read and `kids/1` leaves the server polling until it hears, and
  # nothing to wake on.
  defp await_any(pids, holding?, until) do
    refs = Enum.map(pids, &Process.monitor/1)
    left = max(until - System.monotonic_time(:millisecond), 0)
    wait = if holding? or pids == [], do: min(20, left), else: left

    woke =
      receive do
        {:DOWN, ref, :process, _, _} when is_reference(ref) -> :ok
      after
        wait -> if wait == left, do: :stuck, else: :ok
      end

    for ref <- refs, do: Process.demonitor(ref, [:flush])
    woke
  end

  defp holding? do
    File.exists?(fx_path("fetch.hold")) or
      :peer.call(laptop().pid, :persistent_term, :get, [:cr_peer_take_hold, false]) or
      Process.get(:cr_tower_on, false)
  end

  # Where a process of code-review is, for a wait that gave up on it.
  defp whereabouts(pid) do
    case Process.info(pid, [:current_function, :current_stacktrace]) do
      [current_function: {m, f, a}, current_stacktrace: trace] ->
        "\n  #{inspect(pid)} in #{Exception.format_mfa(m, f, a)}\n" <>
          Exception.format_stacktrace(trace)

      nil ->
        "\n  #{inspect(pid)} ended"
    end
  end

  # Runs held at the fetch: the git pid of each fetch the hold keeps waiting; and the
  # run whose take the laptop holds, or that waits behind it. A take released is not
  # held, though its name stays until it has written the row: drain/3 waits for that.
  # Nor is one whose run is gone (a crash), with none asking after it.
  defp parked(state) do
    fetches =
      if File.exists?(fx_path("fetch.hold")) do
        holds = fx_path("holds")
        Enum.count(File.ls!(holds), &(&1 =~ ~r/^\d+$/))
      else
        0
      end

    taking = :peer.call(laptop().pid, :erlang, :whereis, [:cr_peer_take])
    holding = :peer.call(laptop().pid, :persistent_term, :get, [:cr_peer_take_hold, false])

    fetches + if(is_pid(taking) and holding and asking?(state, laptop()), do: 1, else: 0) +
      if(
        Process.get(:cr_tower_on) and asking?(state, tower()) and
          is_pid(:peer.call(tower().pid, :erlang, :whereis, [:cr_peer_take])),
        do: 1,
        else: 0
      )
  end

  defp asking?(state, %{node: node}) do
    node = to_string(node)
    threads = for {_pid, run} <- state.runs, do: run.review["threadId"]

    # The take a run is out for is with its review, and withdrawn once a Stop ended it.
    held = Map.values(state.reviews) ++ Map.values(state.discarded)

    takes =
      Enum.flat_map(held, fn review ->
        if review["status"] == "running",
          do: List.wrap(review["offer"]),
          else: review["untakes"] || []
      end)

    # A run from before an upgrade in place holds its take itself.
    Enum.any?(state.runs, fn {_pid, run} -> Map.get(run, :offer) == node end) or
      Enum.any?(takes, &(&1["node"] == node and &1["ask"] in threads))
  end

  # Back once the process replacing `old` publishes, as it does on starting. The
  # supervisor hears of the crash a moment after this process does, so asking it
  # straight away can still name `old`.
  defp await_restart(old) do
    await_topic(fn _ -> Process.whereis(@server) not in [nil, old] end)
  end

  # --- the laptop -----------------------------------------------------------------------

  defp distribute do
    if :erlang.is_alive() do
      false
    else
      {_, 0} = System.cmd("epmd", ["-daemon"])
      name = :"hal_c2_prop_cr#{System.unique_integer([:positive])}@127.0.0.1"
      {:ok, _} = :net_kernel.start(name, %{name_domain: :longnames})
      true
    end
  end

  # A bare node: no MC, only a `HalC2.Plugins.Host` whose `peer/3` answers the rows
  # in its `:cr_peer_rows`, and takes a review handed to it while `:cr_peer_takes`,
  # queued at its head in `:cr_peer_heads`; a withdrawal with another ask leaves it. It is named as the cluster's member `id` is
  # (`HalC2.Cluster.mc_name/1`), and reached as members are, without a port mapper
  # (`HalC2.Prop.Epmd`). Its control runs over standard io, so cutting the
  # distribution connection leaves it running. It stops with a process of its own,
  # as ExUnit's `setup_all` process ends before the tests run.
  # The tower is one too, never connecting to other machines on its own
  # (`connect_all` false), so the laptop never reaches it.
  defp start_laptop(kind \\ "laptop", args \\ []) do
    driver = self()
    id = "#{kind}#{System.unique_integer([:positive])}"
    epmd = :code.which(HalC2.Cluster.Epmd) |> Path.dirname() |> to_charlist()
    elixir = :code.which(Kernel) |> Path.dirname() |> to_charlist()

    owner =
      spawn(fn ->
        {:ok, pid, node} =
          :peer.start(%{
            name: :hal_c2,
            host: to_charlist(HalC2.Cluster.host(id)),
            longnames: true,
            connection: :standard_io,
            args:
              [
                ~c"-setcookie",
                Atom.to_charlist(Node.get_cookie()),
                ~c"-epmd_module",
                ~c"Elixir.HalC2.Cluster.Epmd",
                ~c"-pa",
                epmd,
                ~c"-pa",
                elixir
              ] ++ args
          })

        send(driver, {:laptop, self(), pid, node})
        receive do: (:stop -> :peer.stop(pid))
      end)

    receive do
      {:laptop, ^owner, pid, node} ->
        {:module, _} =
          :peer.call(pid, :code, :load_binary, [HalC2.Plugins.Host, ~c"laptop", host_stub()])

        port = :peer.call(pid, HalC2.Cluster.Epmd, :listen_port, [])
        HalC2.Prop.Epmd.put(HalC2.Cluster.host(id), {127, 0, 0, 1}, port)
        %{owner: owner, pid: pid, node: node, id: id}
    after
      60_000 -> raise "the laptop never started"
    end
  end

  defp stop_laptop(%{owner: owner}) do
    ref = Process.monitor(owner)
    send(owner, :stop)
    receive do: ({:DOWN, ^ref, :process, _, _} -> :ok)
  end

  defp host_stub do
    source = """
    -module('Elixir.HalC2.Plugins.Host').
    -export([peer/3, let_go/0]).
    %% Lets go of the take held, once it has answered.
    let_go() ->
        case whereis(cr_peer_take) of
            undefined -> ok;
            Pid ->
                Ref = monitor(process, Pid),
                Pid ! release,
                receive {'DOWN', Ref, process, _, _} -> ok end
        end.
    peer(Id, Function, Args) ->
        Tower = persistent_term:get(cr_peer_tower, false) andalso Function =/= take andalso Function =/= untake,
        case {persistent_term:get(cr_peer_silent, false), Tower} of
            {true, _} -> exit(busy);
            {false, true} -> none;
            {false, false} -> answer(Id, Function, Args)
        end.
    answer(<<"code-review">>, claims, [Keys]) ->
        Result = case persistent_term:get(cr_peer_restarting, false) of
            true -> restarting;
            false -> maps:with(Keys, persistent_term:get(cr_peer_rows, \#{}))
        end,
        {ok, \#{<<"machine">> => persistent_term:get(cr_peer_machine), <<"result">> => Result}};
    answer(<<"code-review">>, starts, []) ->
        Result = case persistent_term:get(cr_peer_restarting, false) of
            true -> restarting;
            false -> persistent_term:get(cr_peer_starts, []) ++ persistent_term:get(cr_peer_told, [])
        end,
        {ok, \#{<<"machine">> => persistent_term:get(cr_peer_machine), <<"result">> => Result}};
    answer(<<"code-review">>, count_start, [Row]) ->
        Result = case persistent_term:get(cr_peer_restarting, false) of
            true -> restarting;
            false ->
                persistent_term:put(cr_peer_told, persistent_term:get(cr_peer_told, []) ++ [Row]),
                persistent_term:get(cr_peer_starts, []) ++ persistent_term:get(cr_peer_told, [])
        end,
        {ok, \#{<<"machine">> => persistent_term:get(cr_peer_machine), <<"result">> => Result}};
    answer(<<"code-review">>, take, [Ask]) ->
        Result = case {persistent_term:get(cr_peer_restarting, false), persistent_term:get(cr_peer_takes, false)} of
            {true, _} -> {error, <<"Code review is not running on this machine.">>};
            {false, false} -> {error, <<"Review sandboxes can't run on this machine either.">>};
            {false, true} ->
                case persistent_term:get(cr_peer_take_hold, false) of
                    true ->
                        %% A take held is held by a process of its own, as the laptop's
                        %% server holds it, so it lands even once the machine asking is
                        %% cut off. It lines up the next behind it, as that server
                        %% answers them one at a time: the one of a run that is gone first.
                        Caller = self(),
                        Taker = spawn(fun() ->
                            Ahead = persistent_term:get(cr_peer_take_last, undefined),
                            persistent_term:put(cr_peer_take_last, self()),
                            case is_pid(Ahead) andalso is_process_alive(Ahead) of
                                true ->
                                    Ref = monitor(process, Ahead),
                                    receive {'DOWN', Ref, process, _, _} -> ok end;
                                false ->
                                    register(cr_peer_take, self()), receive release -> ok end
                            end,
                            Caller ! {cr_peer_took, self(), take(Ask)}
                        end),
                        Ref = monitor(process, Taker),
                        receive
                            {cr_peer_took, Taker, Took} -> demonitor(Ref, [flush]), Took;
                            {'DOWN', Ref, process, _, Why} -> exit(Why)
                        end;
                    false -> take(Ask)
                end
        end,
        {ok, \#{<<"machine">> => persistent_term:get(cr_peer_machine), <<"result">> => Result}};
    answer(<<"code-review">>, untake, [Ask]) ->
        serially(fun() -> untake(Ask) end),
        {ok, \#{<<"machine">> => persistent_term:get(cr_peer_machine), <<"result">> => {ok, nil}}};
    answer(_, _, _) ->
        none.
    %% A take and a withdrawal each read the rows and asks, then write them, and each
    %% comes in a call of its own: one at a time, as the laptop's server answers them,
    %% or a withdrawal of an older take that read before a newer take landed drops the
    %% newer one's row once it writes.
    serially(Fun) -> global:trans({cr_peer_rows, self()}, Fun, [node()]).
    untake(Ask) ->
        Key = <<(maps:get(<<"repository">>, Ask))/binary, "#", (integer_to_binary(maps:get(<<"number">>, Ask)))/binary>>,
        Asks = persistent_term:get(cr_peer_asks, \#{}),
        Taken = maps:get(Key, Asks, none),
        case maps:find(<<"ask">>, Ask) of
            {ok, Id} when Id =/= Taken ->
                persistent_term:put(cr_peer_withdrawn, [Id | persistent_term:get(cr_peer_withdrawn, [])]);
            _ ->
                persistent_term:put(cr_peer_asks, maps:remove(Key, Asks)),
                persistent_term:put(cr_peer_rows, maps:remove(Key, persistent_term:get(cr_peer_rows, \#{})))
        end.
    %% A take withdrawn before it landed is refused, as the laptop's server remembers
    %% the ask it was told of.
    take(Ask) -> serially(fun() -> take_now(Ask) end).
    take_now(Ask) ->
        case lists:member(maps:get(<<"ask">>, Ask, nil), persistent_term:get(cr_peer_withdrawn, [])) of
            true -> {error, <<"The machine that asked stopped waiting for this answer.">>};
            false ->
                Key = <<(maps:get(<<"repository">>, Ask))/binary, "#", (integer_to_binary(maps:get(<<"number">>, Ask)))/binary>>,
                Row = \#{<<"sha">> => maps:get(Key, persistent_term:get(cr_peer_heads)), <<"status">> => <<"queued">>, <<"claimed">> => false},
                persistent_term:put(cr_peer_rows, maps:put(Key, Row, persistent_term:get(cr_peer_rows, \#{}))),
                persistent_term:put(cr_peer_asks, maps:put(Key, maps:get(<<"ask">>, Ask, nil), persistent_term:get(cr_peer_asks, \#{}))),
                {ok, nil}
        end.
    """

    {:ok, tokens, _} = :erl_scan.string(String.to_charlist(source))

    forms =
      tokens
      |> Enum.chunk_while(
        [],
        fn
          {:dot, _} = dot, acc -> {:cont, Enum.reverse([dot | acc]), []}
          token, acc -> {:cont, [token | acc]}
        end,
        fn [] -> {:cont, []} end
      )
      |> Enum.map(fn form ->
        {:ok, parsed} = :erl_parse.parse_form(form)
        parsed
      end)

    {:ok, _, binary} = :compile.forms(forms, [:binary, :return_errors])
    binary
  end

  defp laptop, do: fx().laptop
  defp tower, do: fx().tower

  # The laptop in reach again, where `lose_take/0` put it out of reach.
  defp reach_laptop do
    %{pid: peer, id: id} = laptop()
    port = :peer.call(peer, HalC2.Cluster.Epmd, :listen_port, [])
    HalC2.Prop.Epmd.put(HalC2.Cluster.host(id), {127, 0, 0, 1}, port)
  end

  # The name the laptop goes by in this case, as its cluster label and its answers.
  defp machine, do: Process.get(:cr_machine)

  # --- one case ----------------------------------------------------------------------------

  @doc false
  def admit_laptop(machine) do
    {:ok, _} =
      HalC2.Cluster.admit(%{
        "id" => laptop().id,
        "fingerprint" => String.duplicate("a", 64),
        "label" => machine,
        "version" => HalC2.Upgrade.version()
      })

    :ignore
  end

  # `sandbox`: every review needs a sandbox, which this machine cannot open. `machine`:
  # the name the laptop goes by.
  defp begin_case(met, sandbox, auto, machine, tower) do
    Process.put(:cr_machine, machine)
    # A take is unanswered only when its machine is cut off.
    Application.put_env(:hal_c2, :code_review_take_ms, @hang_ms)
    # A withdrawal the connected laptop did not answer, not answering, is told again
    # only by what the steps do (it connecting, the plugin starting), never by the
    # timer, which would land between steps on a slow machine.
    Application.put_env(:hal_c2, :code_review_untake_again_ms, :timer.hours(24))
    # The clock the plugin reads a rate limit's reset against, which only `tick/1` moves.
    clock = :atomics.new(1, signed: true)
    :atomics.put(clock, 1, @clock_base)
    Process.put(:cr_clock, clock)
    Application.put_env(:hal_c2, :github_clock, fn -> :atomics.get(clock, 1) end)
    # The waits the plugin arms (a reset's is two to five seconds) are read, never
    # delivered: a look beginning on its own would depend on the machine's speed.
    Application.put_env(:hal_c2, :code_review_poll_message, :poll_held)
    home = HalC2.Prop.scratch_home("code-review-claims")
    fx = fx_dir()
    File.write!(fx_path("calls.jsonl"), "")
    File.rm(fx_path("fetch.hold"))
    File.rm_rf!(fx_path("holds"))
    File.mkdir_p!(fx_path("holds"))
    codex_gate = Path.join(home, "codex-gate")
    File.mkdir_p!(codex_gate)
    System.put_env("FAKE_CODEX_GATE", codex_gate)

    for key <- @keys,
        do:
          git!(fx, [
            "--git-dir",
            bare(),
            "update-ref",
            "refs/pull/#{@numbers[key]}/head",
            sha(key, 1)
          ])

    root = Path.join([home, "roots", "api"])
    File.mkdir_p!(Path.dirname(root))
    git!(home, ["clone", "-q", bare(), root])
    git!(root, ["remote", "set-url", "origin", "git@github.com:acme/api.git"])

    # The laptop starts connected, or (`met` false) never yet in reach, with nothing of
    # the pull requests in hand.
    %{pid: peer, node: node} = laptop()
    :ok = :peer.call(peer, :persistent_term, :put, [:cr_peer_machine, machine])
    :ok = :peer.call(peer, :persistent_term, :put, [:cr_peer_rows, %{}])
    :ok = :peer.call(peer, :persistent_term, :put, [:cr_peer_restarting, false])
    :ok = :peer.call(peer, :persistent_term, :put, [:cr_peer_silent, false])
    :ok = :peer.call(peer, :persistent_term, :put, [:cr_peer_starts, []])
    :ok = :peer.call(peer, :persistent_term, :put, [:cr_peer_told, []])
    :ok = :peer.call(peer, :persistent_term, :put, [:cr_peer_takes, true])
    :ok = :peer.call(peer, :persistent_term, :put, [:cr_peer_take_hold, false])
    :ok = :peer.call(peer, :persistent_term, :put, [:cr_peer_withdrawn, []])
    :ok = :peer.call(peer, :persistent_term, :put, [:cr_peer_asks, %{}])
    :peer.call(peer, :persistent_term, :erase, [:cr_peer_take_last])
    reach_laptop()
    :net_kernel.monitor_nodes(true)

    cond do
      met and node not in Node.list() ->
        true = Node.connect(node)
        :global.sync([node])

      not met and node in Node.list() ->
        true = Node.disconnect(node)

        receive do
          {:nodedown, ^node} -> :ok
        after
          10_000 -> raise "#{node} never went down"
        end

      true ->
        :ok
    end

    # The tower, connected or not, holds every take until let go, and answers nothing
    # else.
    %{pid: tower_peer, node: tower_node} = tower()
    Process.put(:cr_tower_on, tower)

    for {term, value} <- [
          cr_peer_machine: "tower",
          cr_peer_tower: true,
          cr_peer_rows: %{},
          cr_peer_asks: %{},
          cr_peer_withdrawn: [],
          cr_peer_takes: true,
          cr_peer_take_hold: true
        ],
        do: :ok = :peer.call(tower_peer, :persistent_term, :put, [term, value])

    :peer.call(tower_peer, :persistent_term, :erase, [:cr_peer_take_last])

    cond do
      tower and tower_node not in Node.list() ->
        true = Node.connect(tower_node)

      not tower and tower_node in Node.list() ->
        true = Node.disconnect(tower_node)

        receive do
          {:nodedown, ^tower_node} -> :ok
        after
          10_000 -> raise "#{tower_node} never went down"
        end

      true ->
        :ok
    end

    Process.put(:cr_tids, %{})
    Process.put(:cr_problems, [])
    Process.put(:cr_github, [])
    Process.put(:cr_hiccup, nil)
    Process.put(:cr_lost, MapSet.new())
    Process.put(:cr_lines, 0)
    Process.put(:cr_closed, [])
    put_world(Map.new(@keys, &{&1, 1}))

    HalC2.Prop.start_services([
      # The cluster, which has the laptop as a member whether it was ever in reach, before
      # the plugin's first look counts the machines.
      HalC2.Cluster,
      %{id: :admit_laptop, start: {__MODULE__, :admit_laptop, [machine]}, restart: :temporary},
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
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
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Pi.Registry}, id: :pi_registry),
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
      HalC2.Mcp,
      {Registry, keys: :unique, name: HalC2.Vcs.Registry},
      {DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one},
      HalC2.PullRequests.Refreshes,
      HalC2.Plugins
    ])

    # The first case's start compiles the plugin, which a loaded machine takes its time over.
    :sys.get_state(HalC2.Plugins, :infinity)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => "api",
        "title" => "api",
        "workspaceRoot" => root
      })

    HalC2.Streams.flush_shell("api")
    :sys.get_state(HalC2.Shell)
    File.mkdir_p!(Path.join(HalC2.Paths.data_dir(), "plugins"))
    File.cp_r!(@package, Path.join([HalC2.Paths.data_dir(), "plugins", @id]))
    {:ok, _} = HalC2.Plugins.handle("rescan", %{})
    # Subscribed first, so every run the plugin starts is seen.
    {:ok, _} = HalC2.Plugins.subscribe_topic(self(), @id, "reviews")

    {:ok, _} =
      HalC2.Plugins.handle("enable", %{"id" => @id, "acceptPermissions" => permissions()})

    settings = %{
      "provider" => "codex",
      "model" => "fake/one",
      "prompt" => @prompt,
      "pollMinutes" => 60,
      "command" => "",
      "repositories" => ["acme/api"],
      "activation" => "automatic",
      "publishing" => if(auto, do: "automatic", else: "draft"),
      "concurrency" => 1,
      "reviewNewPushes" => true,
      "readReviewMd" => false,
      "reviewsPerAuthorPerDay" => 0,
      "reviewsPerRepositoryPerDay" => @per_repository,
      # The fake agents run here, unless every review needs a sandbox.
      "reviewTrustedOnThisMachine" => not sandbox
    }

    Process.put(:cr_settings, settings)
    {:ok, _} = HalC2.Plugins.handle("saveSettings", %{"id" => @id, "settings" => settings})

    HalC2.PullRequests.invalidate(%{})
    # The look the plugin started with is over, and one sees the repository saved.
    drain()
    {:ok, _} = HalC2.Plugins.handle("call", %{"id" => @id, "method" => "refresh", "input" => %{}})
    drain()
    # The plugin host is done with what it had in hand, however loaded the machine.
    :sys.get_state(HalC2.Plugins, :infinity)
    take_messages()
    Process.put(:cr_pid, Process.whereis(@server))
  end

  defp end_case do
    File.rm(fx_path("fetch.hold"))
    release_take()
    let_go(tower().pid)
    HalC2.Prop.stop_services()
    # The fake Codex turns still open end, and their processes with them.
    File.write(Path.join(System.get_env("FAKE_CODEX_GATE"), "answer"), "")
    take_messages()
    # What went wrong after the last step's check.
    Process.put(:cr_problems, []) |> Enum.reverse()
  end

  defp permissions do
    {:ok, %{"plugins" => plugins}} = HalC2.Plugins.handle("list", %{})
    Enum.find(plugins, &(&1["id"] == @id))["permissions"] |> Enum.map(& &1["id"])
  end

  # --- the fake GitHub -------------------------------------------------------------------

  # `world`: key → its head.
  defp put_world(world) do
    Process.put(:cr_world, world)
    heads = Map.new(world, fn {key, head} -> {key, sha(key, head)} end)
    :ok = :peer.call(laptop().pid, :persistent_term, :put, [:cr_peer_heads, heads])
    :ok = :peer.call(tower().pid, :persistent_term, :put, [:cr_peer_heads, heads])

    details =
      for key <- @keys do
        pr =
          Map.merge(pr_entry(world, key), %{
            "body" => "",
            "changedFiles" => 1,
            "isCrossRepository" => false,
            "baseRef" => %{"compare" => %{"behindBy" => 0}},
            "labels" => %{"nodes" => []},
            "reviewRequests" => %{"nodes" => []},
            "commits" => %{"nodes" => []}
          })

        %{
          "args" => ["api graphql"],
          "stdin" => ["viewerCanUpdateBranch", ~s("name":"api"), ~s("number":#{@numbers[key]})],
          "stdout" => %{
            "data" => %{"repository" => %{"viewerPermission" => "WRITE", "pullRequest" => pr}}
          }
        }
      end

    permissions = %{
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
    }

    # Each pull request's reviews: the posts so far, and the reviews put on GitHub.
    posted = posted_bodies()

    activity =
      for key <- @keys do
        reviews =
          for({^key, body} <- posted, do: {"monalisa", body}) ++
            for {^key, head, mine} <- Process.get(:cr_github, []),
                do:
                  {if(mine, do: "monalisa", else: "octocat"),
                   "Looks good.\n\n<!-- hal-c2-code-review:#{key}@#{sha(key, head)} -->"}

        %{
          "args" => ["pr view #{@numbers[key]} ", "author,comments,reviews,commits"],
          "stdout" => %{
            "author" => %{"login" => "octocat"},
            "comments" => [],
            "commits" => [],
            "reviews" =>
              for {{login, body}, i} <- Enum.with_index(reviews) do
                %{
                  "id" => "PRR_#{i}",
                  "author" => %{"login" => login},
                  "state" => "COMMENTED",
                  "body" => body,
                  "submittedAt" => "2026-09-04T00:00:00Z"
                }
              end
          }
        }
      end

    rules =
      [
        %{"args" => ["api user"], "stdout" => %{"id" => 7, "login" => "monalisa"}},
        %{
          "args" => ["api graphql"],
          "repository" => "acme/api",
          "pulls" => Enum.map(@keys -- Process.get(:cr_closed), &pr_entry(world, &1))
        }
      ] ++
        details ++
        [permission_rule() | trust(world)] ++
        activity ++
        [permissions, post_rule(Process.get(:cr_hiccup))]

    path = fx_path("rules.json")
    File.write!(path <> ".tmp", JSON.encode!(rules))
    File.rename!(path <> ".tmp", path)
  end

  # A post to GitHub, which a hiccup fails: lost at a gateway, or cut off on its way back.
  defp post_rule(nil), do: %{"args" => ["--method POST", "pulls/"], "stdout" => "{}"}

  defp post_rule(:lost),
    do: %{
      "args" => ["--method POST", "pulls/"],
      "exit" => 1,
      "stderr" => "gh: HTTP 502: Bad Gateway (https://api.github.com/repos/acme/api/pulls)\n"
    }

  defp post_rule(:landed),
    do: %{
      "args" => ["--method POST", "pulls/"],
      "exit" => 1,
      "stderr" => "gh: unexpected end of JSON input\n"
    }

  # octocat can write to the repository, so its pull requests may be reviewed here.
  defp permission_rule do
    %{
      "args" => ["collaborators/octocat/permission"],
      "stdout" => %{
        "permission" => "write",
        "role_name" => "write",
        "user" => %{"node_id" => "id-octocat"}
      }
    }
  end

  # Who stands behind each pull request: octocat, a member of the repository, who
  # also supplied its commits. Each trust read compares the base with the head too,
  # answered with the merge-base the fixture's bare clone computes.
  defp trust(world) do
    author = %{"__typename" => "User", "login" => "octocat", "id" => "id-octocat"}

    Enum.flat_map(@keys, fn key ->
      head = pr_entry(world, key)["headRefOid"]
      merge_base = git!(bare(), ["merge-base", "main", head])

      [
        %{
          "args" => ["compare/", "...#{head}"],
          "stdout" => %{"merge_base_commit" => %{"sha" => merge_base}}
        },
        %{
          "args" => ["api graphql"],
          "stdin" => ["PullRequestTrust", ~s("number":#{@numbers[key]},)],
          "stdout" => %{
            "data" => %{
              "viewer" => %{"login" => "monalisa", "id" => "id-monalisa"},
              "repository" => %{
                "pullRequest" => %{
                  "author" => author,
                  "authorAssociation" => "MEMBER",
                  "isCrossRepository" => false,
                  "headRefOid" => head,
                  "baseRefName" => "main",
                  "baseRef" => %{"target" => %{"oid" => git!(bare(), ["rev-parse", "main"])}},
                  "headRepositoryOwner" => %{
                    "__typename" => "Organization",
                    "login" => "acme",
                    "id" => "id-acme"
                  },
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
                  "comments" => %{"nodes" => []},
                  "timelineItems" => %{"nodes" => []}
                }
              }
            }
          }
        }
      ]
    end)
  end

  defp pr_entry(world, key) do
    number = @numbers[key]

    %{
      "number" => number,
      "title" => "Pull request #{number}",
      "url" => "https://github.com/acme/api/pull/#{number}",
      "author" => %{"login" => "octocat"},
      "headRefName" => "feature/#{number}",
      "baseRefName" => "main",
      "state" => if(key in Process.get(:cr_closed), do: "CLOSED", else: "OPEN"),
      "isDraft" => false,
      "createdAt" => "2026-09-01T00:00:00Z",
      "updatedAt" => @updated[key],
      "reviewRequests" => [],
      "latestReviews" => [],
      "labels" => [],
      "statusCheckRollup" => [],
      "headRefOid" => sha(key, world[key]),
      "additions" => 5,
      "deletions" => 0
    }
  end

  # The fake remote `acme/api`, each pull request with two head commits off `main`.
  # Returns `{key, i}` → sha.
  defp remotes(fx) do
    bare = Path.join([fx, "remotes", "acme", "api.git"])
    File.mkdir_p!(Path.dirname(bare))
    git!(fx, ["init", "-q", "--bare", "-b", "main", bare])
    seed = Path.join(fx, "seed-api")
    git!(fx, ["init", "-q", "-b", "main", seed])
    File.write!(Path.join(seed, "README.md"), "# api\n")
    git!(seed, ["add", "README.md"])
    git!(seed, ["commit", "-q", "-m", "Start"])
    git!(seed, ["push", "-q", bare, "main:main"])

    for {key, number} <- @numbers, i <- 1..2, into: %{} do
      git!(seed, ["checkout", "-q", "--detach", "main"])
      File.mkdir_p!(Path.join(seed, "src"))
      File.write!(Path.join(seed, "src/limits.ts"), "export const limit = #{number}#{i};\n")
      git!(seed, ["add", "src/limits.ts"])
      git!(seed, ["commit", "-q", "-m", "#{key} at #{i}"])
      sha = git!(seed, ["rev-parse", "HEAD"])
      git!(seed, ["push", "-q", bare, "HEAD:refs/fixtures/#{number}/#{i}"])
      {{key, i}, sha}
    end
  end

  defp git!(dir, args) do
    config = ~w(-c user.name=Prop -c user.email=prop@example.com -c commit.gpgsign=false)

    case System.cmd("git", config ++ args, cd: dir, stderr_to_stdout: true) do
      {out, 0} -> String.trim(out)
      {out, code} -> raise "git #{Enum.join(args, " ")} exited #{code}: #{out}"
    end
  end

  defp fx do
    case Process.get(:cr_fx) do
      nil ->
        fx = :persistent_term.get({__MODULE__, :fx})
        fx = Map.put(fx, :heads, Map.new(fx.shas, fn {{_key, i}, sha} -> {sha, i} end))
        Process.put(:cr_fx, fx)
        fx

      fx ->
        fx
    end
  end

  defp fx_dir, do: fx().dir
  defp fx_path(name), do: Path.join(fx_dir(), name)
  defp sha(key, i), do: fx().shas[{key, i}]
  defp bare, do: Path.join([fx_dir(), "remotes", "acme", "api.git"])
end
