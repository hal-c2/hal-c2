defmodule HalC2.CodeReviewPropTest do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  A state machine model of the code-review plugin's MC process
  (`plugins/code-review/mc`), loaded and enabled through `HalC2.Plugins` as a user
  installs it, against a fake GitHub (`test/support/fake_gh.py`), fake remotes served
  over a fake `GIT_SSH_COMMAND`, and the fake Codex, whose review turns stay open.

  Three pull requests (`acme/api#1`, `acme/api#2`, `acme/web#1`) each have two head
  commits to push between, and the same two rebased onto a newer `main`. The commands
  open and close them, push, rebase, break a head so its
  pull ref is gone, let a pull ref lag behind the head GitHub lists, turn Codex off so a review's thread is refused once it is checked
  out, keep every review in a sandbox or review trusted pull requests here (the
  sandbox, which this MC whose OpenShell is not running cannot open, fails the review
  once it is checked out and never runs it here), give the review agent a key a sandbox
  can use and take it away (#4046), hold checkouts at the fetch and posts at
  GitHub, end a run held at its fetch (it exits, or runs past its start's deadline,
  which a run that began already ignores, or is killed inside its claim's lock, or has
  its claim run out as the plugin's server is held up), refuse
  posts, refuse comments on a file too large to diff (they go into the body), look
  for pull requests, start, retry, stop (once as a run reads the pull request), report,
  dismiss, discard (naming the run the list shows, none, or an earlier one, which
  is refused) and publish reviews, end turns (one of them stopped by the
  provider's usage limit, which parks its review in the queue and starts nothing else
  until the limit resets, restarts included, unless the user asks for a review, looks,
  resumes the queue, picks another model or signs in to another account of the instance
  reviews run on; a limit a run of the old model hits after
  that only queues it; a queued review the user asks to start now starts next; one
  whose provider connection dropped, by its class or its words, or whose sandbox was
  lost, or its claim ran out (#4029), before its agent started (#3924), runs again three
  times, restarts included, and then fails, until a new push or ask counts afresh; one
  whose agent finished without its report (#4224) runs again once, likewise),
  answer a superseded post late, comment the review command and label pull requests,
  change settings (also while a look reads GitHub), turn the plugin off and on, hand
  this machine a running review to be sandboxed (refused, as it runs outside one, and
  sandboxed from its next run on), and crash it, also while the MC takes the agent of a
  running review along (`cut_off/1`), or as its turn ends in any of those ways
  (`ended/3`): before the plugin is back, the word of it lost or late, or once it is, a
  look finding the end before or after that word. After every step:

  - one review runs per pull request: each run has a thread of its own once it starts
    and none before, and a retry replaces a run rather than adding one;
  - every post is the one the model expects, on the commit its run reviewed and opening
    with the count and severities of the findings kept, and a late answer to a
    superseded post leaves the newer run alone; a commit whose review GitHub already
    took is not posted again, but one it refused or never got is;
  - a post waits behind one of its pull request still with GitHub, so a second run's
    post of the same commit never goes beside it, and one whose run was replaced as it
    waited posts nothing;
  - a review the user stopped, or whose run could not start, stays failed at that commit
    at every later look, whatever was reviewed before it, until a push, the user's retry
    or a comment made after the stop;
  - a report with nothing to post goes back to the agent as an error, and one posted
    automatically is answered once GitHub has, with how the post went;
  - a review stopped while its checkout is fetched, or once claimed as it reads the
    pull request, gets no thread and keeps no checkout, and its fetch ends with the
    Stop, nor does one whose thread
    Codex, turned off, refused, and one stopped later keeps
    its thread but not its checkout nor a turn running, and its agent's report is
    refused;
  - a run that ends before it begins, or runs past its deadline, fails its review, which
    can be retried, frees its place among the `concurrency` runs and keeps no
    checkout; its deadline once it began, or after a restart, changes nothing;
  - a new run stops the thread it replaces before its checkout goes, and a report from
    a thread the review moved past, or whose review is published, is refused;
  - turning the plugin off or restarting it calls off the checkouts and posts in flight,
    and the look for pull requests, and leaves no checkout no review points at;
  - a review running when the plugin restarts runs on while its agent does, and one
    the MC took the agent of, or which it cut short at its fetch and so started none
    (#2661), is queued again, counted with its dropped connections and failed once
    there were three (#3618), while one whose turn ended is settled once, by how it
    ended, as if the plugin had heard it (#3756);
  - a look that finds a pull request closed takes the checkout its last run kept,
    unless the review is queued, running or posting, and a sweep (`sweep/0`) takes
    every checkout no review owns and the folders it leaves empty, never one a run is
    preparing or a review was claimed with;
  - a settings save keeps them going, and starts queued reviews when it makes room;
  - while the agent has no key a sandbox can use, a review to be sandboxed is not run:
    the queue says why once, the review keeps its place there, counted neither as a
    failed run nor toward a limit, and starts once there is a key, while one the user
    asked for fails with the reason and reviews on this machine go on (#4046);
  - a review the look found starts only while its author and repository are under
    their daily limits, restarts included, and waits as ready, limited, otherwise, until
    enough of the starts it counted are a day old, which need not be the oldest when the
    user's own asks went past a limit; one the user asked for starts anyway and counts
    toward them. Steps whose outcome would hang on which of two reviews reached the
    limit first are not generated;
  - a trusted login's review command, or the trigger label added by someone trusted,
    starts a review, judged under the settings as the look ends: a login taken off the
    trusted ones while GitHub is read asks for nothing, and who added the label the look
    began with says nothing of another trigger label saved meanwhile;
  - an automatic review of a pull request nobody trusted waits for the user, as a draft
    does, and so does one whose author is trusted but whose commits a stranger
    supplied (`supply/1`), and one whose reviewed commit was either, whatever was read
    of a push since (`vouched?/2`); a trusted one is checked out only at a head whose suppliers
    a look read, so a push no look read since it started fails its run; one with
    unsigned commits on its author's own fork (`guessed?/1`), where others may push, is
    reviewed without asking, but in a sandbox whatever the settings, and waits for the
    user as a draft does; a pull ref that
    lags is no push, and its run is checked out at the head GitHub lists under the same
    rule (#3714);
  - a review runs outside a sandbox only while everyone behind its commit can write to
    the repository, as last read (`grant/2` changes what the author can do there): a
    member who cannot, or whose role GitHub will not tell, is reviewed as before, in a
    sandbox. Over every shape of who stands behind it, `sandboxed?/2` has a property of
    its own;
  - the agent of a review outside a sandbox is told what its author, a member and a
    stranger said on the lines of its pull request only as far as each can write to the
    repository as the run starts (`grant_member/2` changes what the member can do);
  - a new push that only rebased the change a review published or kept, under settings
    that review new pushes but not rebases, carries that review to the new head: no
    thread, no post, and no start the review limits count; a push that changes it is
    reviewed again, as is a rebase while rebases are reviewed;
  - a draft saved before reports were made safe (`age/1`) is shown with its mentions,
    images and markup neutralised once the plugin loads it, and is neither previewed
    nor posted until it is reviewed again;
  - each review's thread is listed with the threads as the display last saved says,
    and a discarded review's stays out of the list, even when the display was saved
    just before and its listing is still under way;
  - the `reviews` snapshot, and the topic clients follow, match the model;
  - the plugin process is only replaced when the step restarts it.
  """
  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  @moduletag timeout: :infinity

  @id "code-review"
  @server HalC2Plugins.CodeReview
  # How long drain/0 sees nothing change before it calls code-review stuck. Not a
  # deadline for settling: a process ending, or one more held, starts it again.
  @hang_ms 300_000
  @package Path.expand("../../../../plugins/code-review", __DIR__)
  @support Path.expand("../../test/support", __DIR__)
  @prompt "Review \#{{pr.number}} {{pr.title}} in {{repository}}. answer from gate"
  @keys ["acme/api#1", "acme/api#2", "acme/web#1"]
  @prs %{"acme/api#1" => {"api", 1}, "acme/api#2" => {"api", 2}, "acme/web#1" => {"web", 1}}
  # Distinct, so the listing (newest first) comes in the order of `@keys`.
  @updated %{
    "acme/api#1" => "2026-09-03T00:00:00Z",
    "acme/api#2" => "2026-09-02T00:00:00Z",
    "acme/web#1" => "2026-09-01T00:00:00Z"
  }
  @order ~w(running queued publishing waiting failed kept ready published)a
  @events %{
    "approve" => "APPROVE",
    "request-changes" => "REQUEST_CHANGES",
    "comment" => "COMMENT"
  }
  @statuses Map.new(@order, &{Atom.to_string(&1), &1})
  @headings ["Agentic code review", "Custom heading", ""]
  # Why a sandboxed review cannot start without a key (`key/1`).
  @keyless "A review sandbox needs OPENAI_API_KEY for Codex: a sign-in on this machine does not reach the sandbox."

  setup_all do
    # `behind_a_post?/1` looks for `run/2` under a process's backoff; the default
    # depth of 8 frames could cut it off and count a run as a held post.
    depth = :erlang.system_flag(:backtrace_depth, 64)
    fx = Path.expand("../../tmp/prop/code-review-fixtures-#{System.pid()}", __DIR__)
    File.rm_rf!(fx)
    File.mkdir_p!(Path.join(fx, "holds"))
    shas = remotes(fx)

    ssh = Path.join(fx, "fake-ssh")

    # Serves `git@github.com:acme/<repo>.git` from `remotes/`; while `fetch.hold`
    # exists a fetch waits, its git's pid in `holds/<pid of this script>`, until the
    # hold goes or the test lets that git go with `holds/go-<git pid>` (a fetch may
    # connect more than once).
    File.write!(ssh, """
    #!/bin/sh
    for last; do :; done
    # The submodule acme/lib is not held: a hold is on the fetch of a pull request.
    if [ -e #{sh(fx <> "/fetch.hold")} ] && ! echo "$last" | grep -q 'acme/lib'; then
      marker=#{sh(fx <> "/holds/")}$$
      echo $PPID > "$marker.tmp" && mv "$marker.tmp" "$marker"
      while [ -e #{sh(fx <> "/fetch.hold")} ] && [ ! -e #{sh(fx <> "/holds/go-")}$PPID ] && [ -d #{sh(fx)} ]; do sleep 0.05; done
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
         OPENAI_API_KEY
         GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_KEY_1
         GIT_CONFIG_VALUE_1)

    previous_vars = Map.new(vars, &{&1, System.get_env(&1)})
    apps = ~w(gh_command codex_command settings_check_ms home plugin_compile_cache)a
    previous_apps = Map.new(apps, &{&1, Application.fetch_env(:hal_c2, &1)})

    # Codex has a key only from its instance (`key/1`).
    System.delete_env("OPENAI_API_KEY")
    System.put_env("PATH", bin <> ":" <> System.get_env("PATH"))
    System.put_env("FAKE_GH_RULES", Path.join(fx, "rules.json"))
    System.put_env("FAKE_GH_LOG", Path.join(fx, "calls.jsonl"))
    System.put_env("GIT_SSH_COMMAND", ssh)
    System.put_env("HAL_C2_FAKE_REMOTES", Path.join(fx, "remotes"))
    # The plugin fetches GitHub over HTTPS, which the fake remote answers over SSH.
    # Beside it, an include with an empty value, as the MC's GitHub config starts
    # with `helper =` (#1774): the submodules `unchecked/0` looks for still arrive.
    included = Path.join(fx, "github.gitconfig")
    File.write!(included, "[credential \"https://example.invalid\"]\n\thelper =\n")

    System.put_env(%{
      "GIT_CONFIG_COUNT" => "2",
      "GIT_CONFIG_KEY_0" => "url.git@github.com:.insteadOf",
      "GIT_CONFIG_VALUE_0" => "https://github.com/",
      "GIT_CONFIG_KEY_1" => "include.path",
      "GIT_CONFIG_VALUE_1" => included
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
    :persistent_term.put({__MODULE__, :fx}, %{dir: fx, shas: shas})

    on_exit(fn ->
      :erlang.system_flag(:backtrace_depth, depth)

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

  property "code review runs one review per head, posts it once and leaves nothing behind when turned off",
    numtests: HalC2.Prop.numtests(30),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            begin_case()
            {history, state, result} = run_commands(__MODULE__, cmds)
            end_case()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
            |> aggregate(reached(cmds, history, state))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  @writes ~w(write maintain admin)
  @roles @writes ++ ~w(triage read none unreadable)

  # With reviews of trusted pull requests on this machine, one runs outside a sandbox
  # exactly when everyone who stands behind its commit can write to the repository.
  property "a review runs outside a sandbox only when everyone behind its commit can write" do
    # The plugin's module is there once a case has enabled it.
    begin_case()
    end_case()

    forall trust <- behind() do
      settings = %{
        "reviewTrustedOnThisMachine" => true,
        "trustedLogins" => ["named"],
        "trustedBindings" => %{"github.com" => %{"named" => %{"id" => "id-named"}}}
      }

      fork =
        if trust["isCrossRepository"] and trust["headOwner"] != trust["author"]["login"] do
          Enum.find(trust["committers"], &(&1["id"] == trust["headOwnerId"])) ||
            %{"id" => trust["headOwnerId"]}
        end

      pushers = if p = trust["pusher"], do: [p | p["tied"]], else: []

      write? =
        [trust["author"] | trust["committers"]]
        |> Enum.concat(pushers)
        |> Enum.concat(List.wrap(fork))
        |> Enum.all?(
          &(&1["id"] in ["id-me", "id-named"] or &1["association"] == "OWNER" or
              &1["role"] in @writes)
        )

      known? = trust["committersComplete"] and not trust["committersInferred"]
      here? = not apply(@server, :sandboxed?, [settings, %{"trust" => trust}])

      (here? == (write? and known?))
      |> when_fail(IO.inspect(trust, label: "here? #{here?}"))
      |> aggregate([if(here?, do: :here, else: :sandboxed)])
    end
  end

  # Who stands behind a pull request, mostly people who can write, so that both answers
  # come up.
  defp behind do
    let {author, committers, pusher, tied, fork, complete, inferred} <-
          {person(), resize(3, list(person())), oneof([nil, person()]), resize(2, list(person())),
           oneof([nil, person()]), often(true), often(false)} do
      %{
        "host" => "github.com",
        "viewer" => "me",
        "viewerId" => "id-me",
        "author" => author,
        "isCrossRepository" => fork != nil,
        "headOwner" => (fork || %{"login" => "acme"})["login"],
        "headOwnerId" => (fork || %{"id" => "id-acme"})["id"],
        "headOwnerType" => "User",
        "committers" => committers,
        "committersComplete" => complete,
        "committersInferred" => inferred,
        "pusher" => pusher && Map.put(pusher, "tied", tied)
      }
    end
  end

  defp often(value), do: frequency([{9, value}, {1, not value}])

  defp person do
    let {login, association, role} <-
          {oneof(~w(ann bob cid me named)),
           oneof([nil, "OWNER", "MEMBER", "COLLABORATOR", "CONTRIBUTOR", "NONE"]),
           frequency([{8, oneof(@writes)}, {1, oneof([nil, "triage", "read", "none"])}])} do
      %{
        "login" => login,
        "id" => "id-" <> login,
        "type" => "User",
        "isUser" => true,
        "isBot" => false,
        "association" => association,
        "role" => role
      }
    end
  end

  # Which run-ending paths a case reached, for the `aggregate` table of a verbose run
  # (`PROPCHECK_VERBOSE=1 mix prop`): a usage limit hitting a running run (which is
  # requeued), and the queue paused by a usage limit or by three failed runs in a row.
  # A table where these never show means the generator no longer gets there.
  defp reached(cmds, history, state) do
    commands = for {:set, _, {:call, _, name, args}} <- cmds, do: {name, args}
    models = Enum.map(history, &elem(&1, 0)) ++ [state]

    requeued =
      commands
      |> Enum.zip(models)
      |> Enum.any?(fn
        {{:limited, [{key, k}]}, %{reviews: reviews}} ->
          match?(%{run: ^k, status: :running}, reviews[key])

        _ ->
          false
      end)

    pauses = for %{pause_text: text} when is_binary(text) <- models, do: text

    [
      if(requeued, do: :limit_requeued),
      if(Enum.any?(pauses, &(&1 =~ "usage limit")), do: :paused_by_limit),
      if(Enum.any?(pauses, &(&1 =~ "repeated failures")), do: :paused_by_failures),
      if(Enum.any?(models, &(problems(&1) |> Enum.join() =~ @keyless)), do: :held_for_key)
    ]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> [:none]
      reached -> reached
    end
  end

  # From hal-c2/hal-c2#1423: hubot, trusted when a look began and not once it ends,
  # asks for nothing with its command.
  test "a command from a login taken off the trusted ones while GitHub is read asks nothing" do
    replay([
      {:save, [{"trustedLogins", ["hubot"]}]},
      {:comment, ["acme/api#1"]},
      {:save_mid_read, [{"trustedLogins", []}]}
    ])
  end

  # From hal-c2/hal-c2#2093: a trusted login nobody held binds to the account that
  # takes it, whose command then asks.
  test "a trusted login that named no account binds once an account holds it" do
    replay([
      {:hand_login, [:nobody]},
      {:save, [{"trustedLogins", ["hubot"]}]},
      {:refresh, []},
      {:hand_login, [:hubot]},
      {:comment, ["acme/api#1"]},
      {:refresh, []}
    ])
  end

  # Also from hal-c2/hal-c2#2093: an impostor holding the bound login is warned of and
  # asks nothing; the warning goes once hubot has its login back, or nobody holds it.
  test "a taken trusted login is warned of until it is its account's again or nobody's" do
    replay([
      {:save, [{"trustedLogins", ["hubot"]}]},
      {:refresh, []},
      {:hand_login, [:impostor]},
      {:comment, ["acme/api#1"]},
      {:refresh, []},
      {:refresh, []},
      {:hand_login, [:hubot]},
      {:refresh, []},
      {:hand_login, [:impostor]},
      {:comment, ["acme/web#1"]},
      {:refresh, []},
      {:hand_login, [:nobody]},
      {:refresh, []}
    ])
  end

  # Also from hal-c2/hal-c2#1423: who added agent-review says nothing of ship-it, saved as
  # the trigger label while the look read GitHub.
  test "who added the old trigger label, read as the label changed, starts no review" do
    replay([{:label, ["acme/api#1"]}, {:save_mid_read, [{"label", "ship-it"}]}])
  end

  # Also from hal-c2/hal-c2#1423: ship-it, added by monalisa and the untrusted hubot in
  # the same second, starts no review on monalisa's say-so.
  test "a trigger label added by someone trusted and someone untrusted at once starts no review" do
    replay([{:save, [{"label", "ship-it"}]}, {:label, ["acme/api#1"]}, {:refresh, []}])
  end

  # Also from hal-c2/hal-c2#1423: the user's asks took the author past the limit, so the
  # review the watch holds back, once a run is done and makes room, has room once the
  # newer start is a day old.
  test "a review held back past the limit has room once enough starts are a day old" do
    replay([
      {:save, [{"reviewsPerAuthorPerDay", 1}]},
      {:start, ["acme/api#1"]},
      {:start, ["acme/api#2"]},
      {:report, [{"acme/api#1", 1}, :findings]},
      {:save, [{"activation", "automatic"}]},
      {:refresh, []}
    ])
  end

  # From hal-c2/hal-c2#1408's CI: the model took a dismissal on a review kept under
  # local publishing, which the plugin refuses.
  test "a comment of a review kept under local publishing cannot be dismissed" do
    replay([
      {:save, [{"publishing", "local"}]},
      {:start, ["acme/web#1"]},
      {:report, [{"acme/web#1", 1}, :findings]},
      {:dismiss, ["acme/web#1", 2, false]}
    ])
  end

  # From hal-c2/hal-c2#1713: two pull requests of one repository, let go of their
  # fetches at once, make the clone's store of submodules and both check theirs out.
  # Placing their worktrees spaces them out, so the race to make the store is
  # `HalC2.CodeReviewTest`'s, which holds git midway.
  test "two reviews of one repository let go at once both get its submodules" do
    replay([
      {:hold, [true]},
      {:start, ["acme/api#1"]},
      {:start, ["acme/api#2"]},
      {:hold, [false]}
    ])
  end

  # A push that only rebased a kept review carries it with no thread and no start the
  # limits count, so the push after it, which changes the change, still has room under
  # a limit of two a repository and is reviewed.
  test "a rebase carries a kept review, and a push after it is reviewed" do
    replay(carried_then_pushed([]))
  end

  # The same with the carried run held at its fetch, where a snapshot showed its thread
  # id before the carry gave the review its old thread back.
  test "a rebase held at its fetch carries the review too" do
    replay(carried_then_pushed(hold: true))
  end

  # The same with the plugin restarted while the carried run is held at its fetch: the
  # run queued again still came from the new push, so it carries the review (#2720).
  # With no review limits, which would hold back the run queued again as a third start.
  test "a rebase held at its fetch when the plugin restarts carries the review" do
    replay(
      [
        {:save, [{"reviewsPerAuthorPerDay", 0}]},
        {:save, [{"reviewsPerRepositoryPerDay", 0}]}
      ] ++ carried_then_pushed(hold: true, crash: true)
    )
  end

  defp carried_then_pushed(opts) do
    crash = if opts[:crash], do: [{:crash, []}], else: []

    {hold, release} =
      if opts[:hold], do: {[{:hold, [true]}], crash ++ [{:hold, [false]}]}, else: {[], []}

    [
      {:save, [{"reviewNewPushes", true}]},
      {:save, [{"publishing", "local"}]},
      {:start, ["acme/api#1"]},
      {:report, [{"acme/api#1", 1}, :approve]},
      {:rebase, ["acme/api#1"]}
    ] ++
      hold ++
      [{:refresh, []}] ++
      release ++
      [
        {:push, ["acme/api#1"]},
        {:refresh, []}
      ]
  end

  defp replay(steps) do
    Process.flag(:trap_exit, true)

    cmds =
      for {{name, args}, i} <- Enum.with_index(steps, 1),
          do: {:set, {:var, i}, {:call, __MODULE__, name, args}}

    begin_case()
    {history, state, result} = run_commands(__MODULE__, cmds)
    end_case()

    assert result == :ok, HalC2.Prop.report(cmds, history, state, result)
  end

  # #4046: without a key a sandbox can use, the watch's reviews wait for one, one the user
  # starts says why it cannot, and one on this machine goes on.
  test "sandboxed reviews wait while their agent has no key, and start once it has" do
    replay([
      {:save, [{"reviewTrustedOnThisMachine", false}]},
      {:key, [false]},
      {:save, [{"activation", "automatic"}]},
      {:refresh, []},
      {:start, ["acme/api#1"]},
      {:crash, []},
      {:save, [{"reviewTrustedOnThisMachine", true}]},
      {:distrust, ["acme/web#1"]},
      {:key, [true]}
    ])
  end

  # Also from #4046: a run whose key goes as it fetches waits as well, its start not
  # counted toward the review limits.
  test "a review whose key goes while it is checked out waits for one" do
    replay([
      {:save, [{"reviewTrustedOnThisMachine", false}]},
      {:save, [{"activation", "automatic"}]},
      {:hold, [true]},
      {:refresh, []},
      {:key, [false]},
      {:hold, [false]},
      {:key, [true]}
    ])
  end

  # #3509: a review whose provider connection dropped runs again. The third drop in a
  # row pauses the queue, the plugin restarts with the review queued and its drops
  # still counted, so the next drop fails it; a new push counts them afresh.
  test "a review whose connection keeps dropping runs again three times, restarts included" do
    replay([
      {:save, [{"reviewsPerAuthorPerDay", 0}]},
      {:save, [{"reviewsPerRepositoryPerDay", 0}]},
      {:save, [{"reviewNewPushes", true}]},
      {:start, ["acme/api#1"]},
      {:dropped, [{"acme/api#1", 1}, :class]},
      {:dropped, [{"acme/api#1", 2}, :words]},
      {:dropped, [{"acme/api#1", 3}, :words]},
      {:crash, []},
      {:resume, []},
      {:dropped, [{"acme/api#1", 4}, :words]},
      {:push, ["acme/api#1"]},
      {:refresh, []},
      {:dropped, [{"acme/api#1", 5}, :class]}
    ])
  end

  # #4224: a review whose agent finished without its report runs again once, also when a
  # restart or a dropped connection comes between; a push or an ask gives it another
  # second run, and one that reported is not run again.
  test "a review whose agent never reports runs again once, restarts included" do
    replay([
      {:save, [{"reviewsPerAuthorPerDay", 0}]},
      {:save, [{"reviewsPerRepositoryPerDay", 0}]},
      {:start, ["acme/api#1"]},
      {:turn_finished, [{"acme/api#1", 1}, "completed"]},
      {:crash, []},
      {:dropped, [{"acme/api#1", 2}, :class]},
      {:turn_finished, [{"acme/api#1", 3}, "completed"]},
      {:resume, []},
      {:retry, ["acme/api#1"]},
      {:turn_finished, [{"acme/api#1", 4}, "completed"]},
      {:report, [{"acme/api#1", 5}, :findings]},
      {:turn_finished, [{"acme/api#1", 5}, "completed"]}
    ])
  end

  # #3924: a review whose sandbox was lost before its agent started runs again, counted
  # with its dropped connections; the word of it says nothing of a review the user
  # stopped, or of the run after.
  test "a review whose sandbox keeps being lost runs again three times, unless it was stopped" do
    replay([
      {:save, [{"reviewsPerAuthorPerDay", 0}]},
      {:save, [{"reviewsPerRepositoryPerDay", 0}]},
      {:start, ["acme/api#1"]},
      {:dropped, [{"acme/api#1", 1}, :lost]},
      {:dropped, [{"acme/api#1", 1}, :lost]},
      {:dropped, [{"acme/api#1", 2}, :class]},
      {:dropped, [{"acme/api#1", 3}, :lost]},
      {:resume, []},
      {:dropped, [{"acme/api#1", 4}, :lost]},
      {:retry, ["acme/api#1"]},
      {:stop, ["acme/api#1"]},
      {:dropped, [{"acme/api#1", 5}, :lost]}
    ])
  end

  # From hal-c2/hal-c2#1439: Stop came once the run had claimed its commit, as it read
  # the pull request, and the run went on to start the agent of a stopped review.
  test "a review stopped between its claim and its thread gets no thread" do
    replay([{:start_stop, ["acme/api#1"]}])
  end

  # From the main check on cdbb619e95: the run took its git down before it ended, and
  # the view was read while that git still showed as held, so the run counted as parked.
  test "a run held at its fetch that exits fails its review" do
    replay([{:hold, [true]}, {:start, ["acme/api#2"]}, {:end_start, ["acme/api#2", :exit]}])
  end

  # From hal-c2/hal-c2#3494: GitHub never wrote refs/pull/N/head, so the run fetches the
  # head by its commit and reviews it instead of failing.
  test "a head GitHub wrote no pull ref for is fetched by its commit and reviewed" do
    replay([{:break, ["acme/api#1"]}, {:start, ["acme/api#1"]}, {:refresh, []}])
  end

  # It fetched the head the list still showed instead of the pushed one it had read, and
  # failed as one with new commits.
  test "a pushed head GitHub wrote no pull ref for is reviewed at a start before the next look" do
    replay([{:push, ["acme/web#1"]}, {:break, ["acme/web#1"]}, {:start, ["acme/web#1"]}])
  end

  # #3618: a restart failed every running review. One whose agent works on runs on, and
  # is settled by its report or the end of its turn as if nothing had happened.
  test "reviews running when the plugin restarts run on, and are settled by their agents" do
    replay([
      {:start, ["acme/api#1"]},
      {:start, ["acme/web#1"]},
      {:crash, []},
      {:report, [{"acme/api#1", 1}, :findings]},
      {:turn_finished, [{"acme/web#1", 1}, "failed"]}
    ])
  end

  # Also from #3618: one whose agent ended while the plugin was away runs again, beside
  # one whose agent works on, and its old agent's report and turn count for nothing.
  test "a review whose agent ended while the plugin was away runs again" do
    replay([
      {:start, ["acme/api#1"]},
      {:start, ["acme/web#1"]},
      {:cut_off, [{"acme/api#1", 1}]},
      {:report, [{"acme/api#1", 1}, :findings]},
      {:turn_finished, [{"acme/api#1", 1}, "failed"]},
      {:report, [{"acme/api#1", 2}, :findings]}
    ])
  end

  # Also from #3618: not for ever, as a review may be what brings the plugin down. A
  # retry of the user's counts afresh.
  test "a review cut short again and again fails, until it is asked for again" do
    replay([
      {:save, [{"reviewsPerAuthorPerDay", 0}]},
      {:save, [{"reviewsPerRepositoryPerDay", 0}]},
      {:start, ["acme/api#1"]},
      {:cut_off, [{"acme/api#1", 1}]},
      {:cut_off, [{"acme/api#1", 2}]},
      {:disable, [:plain]},
      {:enable, []},
      {:dropped, [{"acme/api#1", 3}, :class]},
      {:cut_off, [{"acme/api#1", 4}]},
      {:retry, ["acme/api#1"]},
      {:cut_off, [{"acme/api#1", 5}]}
    ])
  end

  # #3756: a review whose turn had ended when the plugin came back ran again whatever
  # ended it, before the plugin heard. It is settled by how it ended, once.
  test "a review whose turn ended around a restart is settled by how it ended" do
    for how <- ~w(completed failed interrupted) ++ [:limited, :class, :words],
        point <- [:lost, :late, :look, :word] do
      replay([
        {:start, ["acme/api#1"]},
        {:start, ["acme/web#1"]},
        {:ended, [{"acme/api#1", 1}, how, point]},
        {:poll, []}
      ])
    end
  end

  # From hal-c2/hal-c2#3954: with a commit before it reviewed, a review stopped at a push
  # started again at the next look, and one that could not start at every look, until
  # three failures paused the queue. A comment made after the stop asks anew.
  test "a review stopped, or failed to start, at a push stays so at the next look" do
    reviewed = [
      {:save, [{"reviewNewPushes", true}]},
      {:start, ["acme/api#1"]},
      {:report, [{"acme/api#1", 1}, :findings]},
      {:push, ["acme/api#1"]}
    ]

    # Stopped at its fetch, before it claims the commit pushed.
    replay(
      reviewed ++
        [
          {:hold, [true]},
          {:refresh, []},
          {:stop, ["acme/api#1"]},
          {:hold, [false]},
          {:refresh, []},
          {:poll, []}
        ]
    )

    replay(
      reviewed ++
        [
          {:hold, [true]},
          {:refresh, []},
          {:end_start, ["acme/api#1", :exit]},
          {:refresh, []},
          {:poll, []},
          {:hold, [false]},
          {:retry, ["acme/api#1"]}
        ]
    )

    replay([
      {:save, [{"trustedLogins", ["hubot"]}]},
      {:start, ["acme/api#1"]},
      {:comment, ["acme/api#1"]},
      {:stop, ["acme/api#1"]},
      {:refresh, []},
      {:comment, ["acme/api#1"]},
      {:refresh, []}
    ])
  end

  # From hal-c2/hal-c2#3714: GitHub left refs/pull/N/head behind the branch, and each
  # review failed as one with new commits. The head GitHub lists is reviewed instead,
  # also under an approval, unless it moved past what was read or approved as well.
  test "a head whose pull ref lags behind it is reviewed, and one that moved is not" do
    replay([{:lag, ["acme/api#1"]}, {:start, ["acme/api#1"]}, {:refresh, []}])

    replay([
      {:distrust, ["acme/api#1"]},
      {:lag, ["acme/api#1"]},
      {:refresh, []},
      {:approve, ["acme/api#1", true]},
      {:refresh, []}
    ])

    replay([
      {:lag, ["acme/api#1"]},
      {:lag, ["acme/api#1"]},
      {:hold, [true]},
      {:start, ["acme/api#1"]},
      {:push, ["acme/api#1"]},
      {:lag, ["acme/api#1"]},
      {:rebase, ["acme/api#1"]},
      {:lag, ["acme/api#1"]},
      {:hold, [false]}
    ])
  end

  # #2584 (#2333's fix): a review handed over to be sandboxed while it runs here
  # outside one is refused, the run going on, and its next run is sandboxed. Found by
  # this property: the refusal kept that mark unsaved, and a restart lost it.
  test "a review handed over to be sandboxed while it runs here unsandboxed is refused" do
    replay([
      {:start, ["acme/api#1"]},
      {:take, ["acme/api#1"]},
      {:report, [{"acme/api#1", 1}, :findings]},
      {:retry, ["acme/api#1"]}
    ])

    replay([
      {:start, ["acme/api#1"]},
      {:take, ["acme/api#1"]},
      {:crash, []},
      {:report, [{"acme/api#1", 1}, :findings]},
      {:retry, ["acme/api#1"]}
    ])
  end

  # #2588: GitHub refused the whole review over a comment on a file too large to diff.
  # The comments go into the body, of a post held at GitHub or refused as well.
  test "comments on a file GitHub will not diff go into the body of the post" do
    replay([
      {:too_large, [true]},
      {:start, ["acme/api#1"]},
      {:report, [{"acme/api#1", 1}, :findings]},
      {:publish, ["acme/api#1", true]},
      {:start, ["acme/api#2"]},
      {:report, [{"acme/api#2", 1}, :findings]},
      {:gate, [:closed]},
      {:publish, ["acme/api#2", true]},
      {:refuse, [true]},
      {:gate, [:open]}
    ])
  end

  # A member counts as trusted whatever they can do: one who can only read is reviewed
  # without asking, in a sandbox (which fails on this MC, which has none), also when a
  # look reads so while its run fetches.
  test "a member who cannot write is never reviewed here" do
    for role <- ~w(triage read unreadable) do
      replay([{:grant, ["api", role]}, {:start, ["acme/api#1"]}, {:refresh, []}])
    end

    replay([
      {:hold, [true]},
      {:start, ["acme/api#1"]},
      {:grant, ["api", "read"]},
      {:push, ["acme/api#1"]},
      {:refresh, []},
      {:hold, [false]},
      {:grant, ["api", "maintain"]},
      {:retry, ["acme/api#1"]}
    ])
  end

  # A member who may only read says what they like on a pull request: an agent outside a
  # sandbox is not told it, as their role is when its run starts.
  test "a review here is told a member's words only while they can write" do
    for role <- ["read", "triage", "unreadable", "maintain"] do
      replay([
        {:grant_member, ["api", role]},
        {:start, ["acme/api#1"]},
        {:hold, [true]},
        {:start, ["acme/api#2"]},
        {:grant_member, ["api", if(role == "maintain", do: "read", else: "write")]},
        {:hold, [false]}
      ])
    end
  end

  # hal-c2/hal-c2#1855: a run stopped at its fetch fetched on to its deadline.
  test "a run held at its fetch that is stopped ends its fetch" do
    replay([{:hold, [true]}, {:start, ["acme/api#2"]}, {:stop, ["acme/api#2"]}])
  end

  # #2661: a run the plugin restarted in the middle of, at its fetch, started no agent:
  # it is queued again and runs, rather than failed with nothing to report.
  test "a run held at its fetch when the plugin restarts runs again" do
    replay([{:hold, [true]}, {:start, ["acme/api#2"]}, {:crash, []}, {:hold, [false]}])
  end

  # A run behind another on its clone's fetch lock holds no fetch: stopping it leaves
  # the other's fetch held.
  test "a run stopped behind another's held fetch leaves that fetch" do
    replay([
      {:hold, [true]},
      {:start, ["acme/api#1"]},
      {:start, ["acme/api#2"]},
      {:stop, ["acme/api#2"]}
    ])
  end

  # From the main check on 2d99163fa0: the Stop freed a slot, the queued acme/web#1
  # started and held at its own fetch before Stop returned, and that fetch was taken for
  # the stopped review's.
  test "a review queued behind a stopped one may hold its own fetch as the Stop returns" do
    replay([
      {:save, [{"activation", "automatic"}]},
      {:save_mid_read, [{"trustedLogins", :relisted}]},
      {:hold, [true]},
      {:stop, ["acme/api#2"]}
    ])
  end

  # hal-c2/hal-c2#2139: a run killed while the server held its claim was taken for one
  # that began, and its review stayed running with no agent.
  test "a run killed inside the lock of its claim fails its review" do
    replay([{:hold, [true]}, {:start, ["acme/api#2"]}, {:end_start, ["acme/api#2", :claim]}])
  end

  # hal-c2/hal-c2#4029: a review whose claim ran out as the server was held up failed for
  # good. It runs again three times, with no pause and none of the limits used up.
  test "a review whose claim runs out runs again three times" do
    stall = {:end_start, ["acme/api#2", :stall]}

    replay(
      [{:hold, [true]}, {:start, ["acme/api#2"]}] ++
        List.duplicate(stall, 4) ++
        [{:retry, ["acme/api#2"]}, stall, {:stop, ["acme/api#2"]}, {:hold, [false]}]
    )
  end

  # From hal-c2/hal-c2#1423: the run of a pull request nobody trusted stops after its
  # commit was checked out; the user takes the approval back and gives it again, and
  # nothing has reviewed the commit yet. Its run stopped at a usage limit then; on this
  # MC, which has no OpenShell, it stops at its sandbox (#1412), and the usage limit is
  # `HalC2.CodeReviewTest`'s, whose gateway is a fake.
  test "an approval given again after the run of its commit stopped runs the review again" do
    replay([
      {:distrust, ["acme/api#1"]},
      {:refresh, []},
      {:approve, ["acme/api#1", true]},
      {:unapprove, ["acme/api#1"]},
      {:approve, ["acme/api#1", true]}
    ])
  end

  # #1796: a head a stranger supplied waits for the user like a stranger's own pull
  # request, and the approval runs it.
  test "a head supplied by a stranger waits for the user's approval" do
    replay([
      {:supply, ["acme/api#1"]},
      {:refresh, []},
      {:approve, ["acme/api#1", true]}
    ])
  end

  # #2207: two edits make GitHub show the head's commit signed by GitHub with no
  # committer linked, as it shows a bot's, on a branch of the repository. Its writers
  # supplied it, so the trusted author's pull request is reviewed on its own.
  test "a GitHub-signed commit linking no committer is supplied by the head's writers" do
    replay([
      {:comment, ["acme/api#1"]},
      {:comment, ["acme/api#1"]},
      {:save, [{"activation", "automatic"}]},
      {:refresh, []}
    ])
  end

  # Four edits make GitHub show the head unsigned on its author's own fork, where anyone
  # the author lets push may have made it: its review starts, in a sandbox (which fails
  # on this MC, which has none). One already running when a look reads so is not posted.
  test "unsigned commits on the author's fork are never reviewed here nor posted" do
    edits = List.duplicate({:comment, ["acme/api#1"]}, 4)

    replay(edits ++ [{:start, ["acme/api#1"]}, {:refresh, []}])

    replay(
      [{:save, [{"publishing", "automatic"}]}, {:start, ["acme/api#1"]}] ++
        edits ++ [{:refresh, []}, {:report, [{"acme/api#1", 1}, :findings]}, {:refresh, []}]
    )

    replay(
      [{:hold, [true]}, {:start, ["acme/api#1"]}, {:push, ["acme/api#1"]}] ++
        edits ++ [{:refresh, []}, {:hold, [false]}]
    )

    # Read as unsigned while its run fetched it, and as signed again only at the head
    # after it: the review is still of the unsigned one.
    replay(
      [
        {:save, [{"publishing", "automatic"}]},
        {:hold, [true]},
        {:start, ["acme/api#1"]}
      ] ++
        edits ++
        [{:refresh, []}, {:hold, [false]}, {:push, ["acme/api#1"]}] ++
        Enum.take(edits, 2) ++
        [{:refresh, []}, {:report, [{"acme/api#1", 1}, :findings]}, {:refresh, []}]
    )
  end

  # #2732: one repository reviews every new pull request under a selective default,
  # and the other waits to be asked.
  test "a repository's own choice of when reviews start overrides the default" do
    replay([
      {:save, [{"activationByRepository", %{"acme/web" => "automatic"}}]},
      {:refresh, []},
      {:save, [{"activation", "automatic"}]},
      {:save, [{"activationByRepository", %{"acme/web" => "selective"}}]},
      {:refresh, []}
    ])
  end

  # From hal-c2/hal-c2#990: two reviews start with the gate closed.
  test "two reviews started with the gate closed both get a checkout and a thread" do
    Process.flag(:trap_exit, true)

    cmds = [
      {:set, {:var, 1}, {:call, __MODULE__, :save, [{"activation", "automatic"}]}},
      {:set, {:var, 2}, {:call, __MODULE__, :push, ["acme/api#1"]}},
      {:set, {:var, 3}, {:call, __MODULE__, :publish, ["acme/web#1", true]}},
      {:set, {:var, 4}, {:call, __MODULE__, :publish, ["acme/api#1", true]}},
      {:set, {:var, 5}, {:call, __MODULE__, :gate, [:closed]}},
      {:set, {:var, 6}, {:call, __MODULE__, :refresh, []}},
      {:set, {:var, 7}, {:call, __MODULE__, :report, [{"acme/api#2", 1}, :findings]}}
    ]

    begin_case()
    {history, state, result} = run_commands(__MODULE__, cmds)
    end_case()

    assert result == :ok, HalC2.Prop.report(cmds, history, state, result)
  end

  # The counterexample of hal-c2/hal-c2#446, replayed every run: a review stopped by the
  # usage limit pauses the queue, the plugin is turned off and on again.
  test "a paused plugin turned off reports nothing, and the pause again once it is on" do
    Process.flag(:trap_exit, true)

    cmds = [
      {:set, {:var, 1}, {:call, __MODULE__, :start, ["acme/api#1"]}},
      {:set, {:var, 2}, {:call, __MODULE__, :limited, [{"acme/api#1", 1}]}},
      {:set, {:var, 3}, {:call, __MODULE__, :disable, [:plain]}},
      {:set, {:var, 4}, {:call, __MODULE__, :enable, []}}
    ]

    begin_case()
    {history, state, result} = run_commands(__MODULE__, cmds)
    end_case()

    assert result == :ok, HalC2.Prop.report(cmds, history, state, result)
  end

  # Also from hal-c2/hal-c2#446: a look that finds a followed pull request closed stops
  # following it, so reopening it and pushing starts no review of its own.
  test "a followed pull request found closed is not reviewed again when it reopens" do
    Process.flag(:trap_exit, true)

    cmds = [
      {:set, {:var, 1}, {:call, __MODULE__, :toggle_open, ["acme/api#1"]}},
      {:set, {:var, 2}, {:call, __MODULE__, :hold, [true]}},
      {:set, {:var, 3}, {:call, __MODULE__, :retry, ["acme/api#1"]}},
      {:set, {:var, 4}, {:call, __MODULE__, :refresh, []}},
      {:set, {:var, 5}, {:call, __MODULE__, :disable, [:plain]}},
      {:set, {:var, 6}, {:call, __MODULE__, :toggle_open, ["acme/api#1"]}},
      {:set, {:var, 7}, {:call, __MODULE__, :push, ["acme/api#1"]}},
      {:set, {:var, 8}, {:call, __MODULE__, :enable, []}}
    ]

    begin_case()
    {history, state, result} = run_commands(__MODULE__, cmds)
    end_case()

    assert result == :ok, HalC2.Prop.report(cmds, history, state, result)
  end

  # From hal-c2/hal-c2#688: a second run's post of a commit whose first post GitHub still
  # holds waits for it, then finds the commit on the pull request and posts nothing.
  test "a second post of a commit waits behind the first and is not made" do
    Process.flag(:trap_exit, true)

    cmds = [
      {:set, {:var, 1}, {:call, __MODULE__, :gate, [:closed]}},
      {:set, {:var, 2}, {:call, __MODULE__, :start, ["acme/web#1"]}},
      {:set, {:var, 3}, {:call, __MODULE__, :report, [{"acme/web#1", 1}, :findings]}},
      {:set, {:var, 4}, {:call, __MODULE__, :publish, ["acme/web#1", true]}},
      {:set, {:var, 5}, {:call, __MODULE__, :start, ["acme/web#1"]}},
      {:set, {:var, 6}, {:call, __MODULE__, :report, [{"acme/web#1", 2}, :findings]}},
      {:set, {:var, 7}, {:call, __MODULE__, :publish, ["acme/web#1", true]}},
      {:set, {:var, 8}, {:call, __MODULE__, :gate, [:open]}}
    ]

    begin_case()
    {history, state, result} = run_commands(__MODULE__, cmds)
    end_case()

    assert result == :ok, HalC2.Prop.report(cmds, history, state, result)
  end

  # Also from hal-c2/hal-c2#688: a post waiting behind another, whose run is replaced before
  # its turn, posts nothing even when the first post is refused.
  test "a post whose run is replaced as it waits behind another is not made" do
    Process.flag(:trap_exit, true)

    cmds = [
      {:set, {:var, 1}, {:call, __MODULE__, :gate, [:closed]}},
      {:set, {:var, 2}, {:call, __MODULE__, :refuse, [true]}},
      {:set, {:var, 3}, {:call, __MODULE__, :start, ["acme/web#1"]}},
      {:set, {:var, 4}, {:call, __MODULE__, :report, [{"acme/web#1", 1}, :findings]}},
      {:set, {:var, 5}, {:call, __MODULE__, :publish, ["acme/web#1", true]}},
      {:set, {:var, 6}, {:call, __MODULE__, :start, ["acme/web#1"]}},
      {:set, {:var, 7}, {:call, __MODULE__, :report, [{"acme/web#1", 2}, :findings]}},
      {:set, {:var, 8}, {:call, __MODULE__, :publish, ["acme/web#1", true]}},
      {:set, {:var, 9}, {:call, __MODULE__, :start, ["acme/web#1"]}},
      {:set, {:var, 10}, {:call, __MODULE__, :gate, [:open]}}
    ]

    begin_case()
    {history, state, result} = run_commands(__MODULE__, cmds)
    end_case()

    assert result == :ok, HalC2.Prop.report(cmds, history, state, result)
  end

  # --- model ----------------------------------------------------------------------------

  # `reviews`: key → %{status, run (the run its thread is, nil before the first), seen
  # (the head the last look saw, 1 or 2), reviewed, changed, verdict, comments (one
  # dismissed flag each), publish_error, seq (order queued)}. `runs`: key → whether
  # each run so far got its thread and checkout, kept when a review is discarded.
  # `posts`: every post that reached GitHub, `{key, reviewed, comments, event, heading, headline}`;
  # `github`: the `{key, reviewed}` of those GitHub took.
  # `held_runs`/`held_pubs`: checkouts held at the fetch and posts held at GitHub.
  # `waiting_pubs`: posts behind a held post of their pull request, `{key, run, reviewed, sent}`.
  # Every pull request starts open, so the first look finds them all ready.
  def initial_state do
    look(%{
      enabled: true,
      # Who holds the login hubot on GitHub: hubot's own account, an impostor's
      # (hubot goes by hubot-old), or nobody (likewise). Whoever holds it acts in
      # hubot's place: its labels and comments are the impostor's while it holds it.
      holder: :hubot,
      # The account hubot's trusted login is bound to (#1798): :hubot, :impostor,
      # :dead (no account held it), or nil; and what the user is warned of, :dead or
      # :held (another account holds the bound login). A look reads the login when it
      # was trusted as it began and still is as it ends, if it is not bound to an
      # account yet or is warned of, before it judges anything; a trusted login
      # trusts only the account it is bound to.
      binding: nil,
      warning: nil,
      # Whether Codex, the reviews' provider, is on.
      codex: true,
      # Whether Codex has a key a sandbox can use, and whether a run found it has none
      # since the plugin started or it last had one, so that sandboxed reviews wait.
      key: true,
      holding: false,
      settings: %{
        publishing: "draft",
        concurrency: 2,
        activation: "selective",
        # Each repository's own choice of when its reviews start, over `activation`.
        activation_by: %{},
        new_pushes: false,
        # Whether a push that only rebases a reviewed change is reviewed again.
        rebases: false,
        display: "threads",
        # The reviews' model; another has a usage limit of its own.
        model: "fake/one",
        per_author: 3,
        per_repository: 2,
        # Whether hubot is a trusted login, and the trigger label.
        trusted_logins: false,
        label: "agent-review",
        # Whether trusted pull requests are reviewed on this machine rather than in a
        # sandbox, as `setup` saves it.
        here: true,
        # The heading each posted review opens with, or "" for none.
        heading: "Agentic code review"
      },
      # `labeled`: whether it carries both labels, agent-review added by monalisa and
      # ship-it by hubot (and monalisa at the same time); `comment`: when hubot last commented the review command, as
      # `tick` counts the comments; `edits`: how often it changed, as `updatedAt` shows;
      # `supplied`: whether its author supplied its commits, or a stranger did;
      # `behind`: the head its pull ref is still at while it lags, or nil.
      prs:
        Map.new(
          @keys,
          &{&1,
           %{
             open: true,
             head: 1,
             broken: false,
             behind: nil,
             trusted: true,
             supplied: true,
             labeled: false,
             comment: nil,
             edits: 0
           }}
        ),
      # What octocat, who opens every pull request, can do in each repository.
      roles: %{"api" => "write", "web" => "write"},
      tick: 0,
      reviews: %{},
      runs: %{},
      # The starts the review limits count, by repository, and the reviews the step
      # being looked at tried to start (`contested?/2`), with whether each was asked for.
      starts: %{},
      tried: [],
      posts: [],
      github: MapSet.new(),
      gate: :open,
      refusing: false,
      too_large: false,
      hold: false,
      held_runs: [],
      held_pubs: [],
      waiting_pubs: [],
      crashes: 0,
      # How many runs were carried or went back for want of a key (`resolve/3`), for
      # `contested?/2`.
      carries: 0,
      seq: 0,
      paused: false,
      failures: 0,
      pause_text: nil
    })
  end

  def command(m) do
    key = oneof(@keys)

    launched =
      for {key, runs} <- m.runs, {true, k} <- Enum.with_index(runs, 1), do: {key, k}

    superseded =
      for {key, runs} <- m.runs, k <- 1..(length(runs) - 1)//1, do: {key, k}

    # Mostly the run a review is on now, sometimes one it moved past.
    current =
      for {key, %{run: k}} when k != nil <- m.reviews, Enum.at(m.runs[key], k - 1), do: {key, k}

    run =
      if current == [],
        do: elements(launched),
        else: frequency([{4, elements(current)}, {1, elements(launched)}])

    # Mostly a review there is something to do with.
    waiting = for {key, %{status: :waiting}} <- m.reviews, do: key
    published = if waiting == [], do: key, else: frequency([{3, elements(waiting)}, {1, key}])
    other_heading = elements(List.delete(@headings, m.settings.heading))
    commented = for {key, %{comments: [_ | _]}} <- m.reviews, do: key
    commented = if commented == [], do: key, else: frequency([{3, elements(commented)}, {1, key}])

    # Mostly a review with a thread to unlist, discarded as a new display lists it again.
    finished =
      for {key, %{run: k, status: s}} when k != nil <- m.reviews,
          s not in [:queued, :ready, :running, :publishing],
          Enum.at(m.runs[key], k - 1),
          do: key

    # A running review with an agent, to end while the plugin is away.
    working =
      for {key, %{status: :running, run: k}} <- m.reviews,
          Enum.at(m.runs[key], k - 1),
          do: {key, k}

    # Mostly a running review, often one still held at its fetch.
    running = for {key, %{status: :running}} <- m.reviews, do: key
    stopped = if running == [], do: key, else: frequency([{4, elements(running)}, {1, key}])

    relists = if finished == [], do: 1, else: 4
    finished = if finished == [], do: key, else: frequency([{6, elements(finished)}, {1, key}])
    relisted = if m.settings.display == "page", do: oneof(~w(threads both)), else: "page"

    on =
      [
        {3, {:call, __MODULE__, :refresh, []}},
        {1, {:call, __MODULE__, :poll, []}},
        {5, {:call, __MODULE__, :start, [key]}},
        {2, {:call, __MODULE__, :retry, [key]}},
        {if(m.paused, do: 3, else: 1), {:call, __MODULE__, :resume, []}},
        {if(m.paused, do: 2, else: 1),
         {:call, __MODULE__, :account_changed, [oneof(~w(codex claudeAgent))]}},
        {2, {:call, __MODULE__, :approve, [key, frequency([{4, true}, {1, false}])]}},
        {1, {:call, __MODULE__, :unapprove, [key]}},
        {2, {:call, __MODULE__, :dismiss, [commented, oneof([1, 2]), boolean()]}},
        {2, {:call, __MODULE__, :discard, [key, shown()]}},
        {if(running == [], do: 1, else: 2), {:call, __MODULE__, :stop, [stopped]}},
        {1, {:call, __MODULE__, :start_stop, [key]}},
        {if(m.held_runs == [], do: 1, else: 2),
         {:call, __MODULE__, :end_start, [stopped, oneof([:exit, :deadline, :claim, :stall])]}},
        {relists, {:call, __MODULE__, :relist_discard, [finished, relisted]}},
        {if(waiting == [], do: 2, else: 10),
         {:call, __MODULE__, :publish, [published, frequency([{6, true}, {1, false}])]}},
        {if(waiting == [], do: 1, else: 3),
         {:call, __MODULE__, :heading_staleness, [published, other_heading]}},
        {1, {:call, __MODULE__, :disable, [oneof([:plain, :polling])]}},
        {2, {:call, __MODULE__, :save_mid_read, [mid_read_setting()]}},
        {1, {:call, __MODULE__, :sweep, []}}
      ] ++
        if(m.crashes < 2, do: [{1, {:call, __MODULE__, :crash, []}}], else: []) ++
        if(m.crashes < 2 and working != [],
          do: [
            {3, {:call, __MODULE__, :cut_off, [elements(working)]}},
            {4,
             {:call, __MODULE__, :ended,
              [
                elements(working),
                oneof(~w(completed failed interrupted) ++ [:limited, :class, :words]),
                oneof([:lost, :late, :look, :word])
              ]}}
          ],
          else: []
        ) ++
        if(running != [], do: [{1, {:call, __MODULE__, :take, [elements(running)]}}], else: []) ++
        if(waiting != [], do: [{1, {:call, __MODULE__, :age, [elements(waiting)]}}], else: []) ++
        if(launched != [],
          do: [
            {6,
             {:call, __MODULE__, :report,
              [run, oneof([:findings, :findings, :approve, :nothing])]}},
            # The steps that end a run without a report: a failed turn (three in a row
            # pause the queue), a usage limit (requeues the run and pauses) and a dropped
            # connection. At weight 1 each they were ~0.4% of the steps, so random runs
            # rarely reached the requeue or the pause.
            {16,
             {:call, __MODULE__, :turn_finished,
              [run, oneof(~w(completed failed exited interrupted))]}},
            {5, {:call, __MODULE__, :limited, [run]}},
            {5, {:call, __MODULE__, :dropped, [run, oneof([:class, :words, :lost])]}}
          ],
          else: []
        ) ++
        if(superseded != [],
          do: [{1, {:call, __MODULE__, :late_published, [elements(superseded)]}}],
          else: []
        )

    off = [{4, {:call, __MODULE__, :enable, []}}]

    always = [
      {3, {:call, __MODULE__, :push, [key]}},
      {2, {:call, __MODULE__, :rebase, [key]}},
      {2, {:call, __MODULE__, :distrust, [key]}},
      {2, {:call, __MODULE__, :supply, [key]}},
      {2, {:call, __MODULE__, :grant, [oneof(~w(api web)), oneof(@roles)]}},
      {2, {:call, __MODULE__, :grant_member, [oneof(~w(api web)), oneof(@roles)]}},
      {2, {:call, __MODULE__, :comment, [key]}},
      {1, {:call, __MODULE__, :label, [key]}},
      {2, {:call, __MODULE__, :save, [trust_setting()]}},
      {2, {:call, __MODULE__, :toggle_open, [key]}},
      {1, {:call, __MODULE__, :break, [key]}},
      {2, {:call, __MODULE__, :lag, [key]}},
      {1, {:call, __MODULE__, :codex, [boolean()]}},
      {if(m.key, do: 6, else: if(m.holding, do: 8, else: 2)),
       {:call, __MODULE__, :key, [not m.key]}},
      # A key that went matters once a review needs a sandbox, which trusted ones do only
      # with this off: at the weight of any other setting 1 case in 80 got to the hold.
      {if(m.settings.here and not m.key, do: 12, else: 1),
       {:call, __MODULE__, :save, [{"reviewTrustedOnThisMachine", false}]}},
      {2, {:call, __MODULE__, :gate, [oneof([:open, :closed])]}},
      {1, {:call, __MODULE__, :refuse, [boolean()]}},
      {1, {:call, __MODULE__, :too_large, [boolean()]}},
      {2, {:call, __MODULE__, :hold, [boolean()]}},
      {2, {:call, __MODULE__, :hand_login, [oneof([:hubot, :impostor, :nobody])]}},
      {2,
       {:call, __MODULE__, :save,
        [
          oneof([
            {"publishing", oneof(~w(local draft automatic))},
            {"concurrency", oneof([1, 2])},
            {"activation", oneof(~w(automatic selective))},
            {"activationByRepository",
             oneof([
               %{},
               %{"acme/api" => "automatic"},
               %{"acme/api" => "selective"},
               %{"acme/web" => "automatic"},
               %{"acme/web" => "selective"}
             ])},
            {"reviewNewPushes", boolean()},
            {"reviewRebases", boolean()},
            {"display", oneof(~w(page threads both))},
            {"model", oneof(~w(fake/one fake/two))},
            {"reviewTrustedOnThisMachine", boolean()},
            {"heading", oneof(@headings)}
          ])
        ]}},
      # The watch's own starts, which the review limits hold back, and the limits.
      {2, {:call, __MODULE__, :save, [{"activation", "automatic"}]}},
      {2,
       {:call, __MODULE__, :save,
        [
          oneof([
            {"reviewsPerAuthorPerDay", oneof([0, 1, 3, 6])},
            {"reviewsPerRepositoryPerDay", oneof([0, 1, 2])}
          ])
        ]}}
    ]

    frequency(if(m.enabled, do: on, else: off) ++ always)
  end

  # Who may ask for a review, and with which label.
  defp trust_setting,
    do:
      oneof([
        {"trustedLogins", oneof([[], ["hubot"]])},
        {"label", oneof(~w(agent-review ship-it))}
      ])

  # The run a discard names: mostly the one the list shows now, else none or an
  # earlier one by its place among the review's runs (`run/2`).
  defp shown, do: frequency([{6, :current}, {1, nil}, {1, choose(1, 3)}])

  # A setting saved while a look reads GitHub; `:relisted` takes hubot off the
  # trusted logins and puts it back.
  defp mid_read_setting,
    do: oneof([trust_setting(), {"trustedLogins", :relisted}])

  # What `sweep/0` should leave: nothing it planted where no review owns it, and
  # everything a review owns or a run is preparing, planted or not.
  @swept %{orphan: false, empty: false, owned: [], preparing: []}

  @plugin_commands ~w(refresh poll start start_stop end_start retry resume account_changed approve unapprove dismiss discard stop relist_discard publish heading_staleness age disable report turn_finished limited dropped late_published save_mid_read sweep)a

  def precondition(m, call), do: allowed?(m, call) and not contested?(m, call)

  defp allowed?(m, {:call, _, :enable, _}), do: not m.enabled
  defp allowed?(m, {:call, _, :crash, _}), do: m.enabled and m.crashes < 2

  defp allowed?(m, {:call, _, cmd, [{key, k} | _]})
       when cmd in [:cut_off, :ended],
       do:
         m.enabled and m.crashes < 2 and match?(%{status: :running, run: ^k}, m.reviews[key]) and
           Enum.at(m.runs[key], k - 1) == true

  defp allowed?(m, {:call, _, :take, [key]}),
    do: m.enabled and match?(%{status: :running}, m.reviews[key])

  defp allowed?(m, {:call, _, cmd, [{key, k} | _]})
       when cmd in [:report, :turn_finished, :limited, :dropped],
       do: m.enabled and Enum.at(m.runs[key] || [], k - 1) == true

  defp allowed?(m, {:call, _, :late_published, [{key, k}]}),
    do: m.enabled and k < length(m.runs[key] || [])

  # Only a start of `key` alone that would make its thread has a launch to stop. A run
  # refused what it fetched reads the pull request too, before any claim: not `key`'s, nor
  # that of a review the start let out of the queue, unless nobody stands behind it.
  defp allowed?(m, {:call, c, :start_stop, [key]}) do
    {after_start, _} = step(m, {:call, c, :start, [key]})
    running = fn m -> for {key, %{status: :running}} <- m.reviews, do: key end

    m.enabled and not m.hold and key not in running.(m) and
      Enum.sort(running.(after_start)) == Enum.sort([key | running.(m)]) and
      fetched(after_start, key) == m.prs[key].head and
      Enum.all?(after_start.reviews, fn {other, r} ->
        other == key or r.run == get_in(m.reviews, [other, :run]) or
          match?({false, nil, _, _, _, _, _}, r.launched)
      end) and
      Enum.at(after_start.runs[key], after_start.reviews[key].run - 1) == true
  end

  # Only a run held at its fetch has an exit to give; any run has a deadline.
  defp allowed?(m, {:call, _, :end_start, [key, :exit]}),
    do: m.enabled and held_start?(m, key)

  # A run gets to its claim only when its fetch, the only one held, goes on and it would
  # launch, and asks the server, which is suspended, of no other head than it began at.
  defp allowed?(m, {:call, _, :end_start, [key, how]}) when how in [:claim, :stall] do
    with true <- m.enabled and held_start?(m, key),
         %{run: k, launched: {trusted, _, _, _, read, _, _}} <- m.reviews[key],
         true <- not trusted or fetched(m, key) == read,
         [{^key, ^k}] <- m.held_runs,
         %{status: :running, run: ^k} <- resolve(m, key, k, true).reviews[key] do
      Enum.at(resolve(m, key, k, true).runs[key], k - 1) == true
    else
      _ -> false
    end
  end

  # A run held at its fetch already has the commit it falls back to, so no ref goes from
  # under a head pushed since.
  defp allowed?(m, {:call, _, :break, [key]}),
    do: not held_start?(m, key) or elem(m.reviews[key].launched, 4) == m.prs[key].head

  # Shrinking can drop the save that made `heading` differ; saving the same one
  # leaves the preview current, so the command no longer tests staleness.
  defp allowed?(m, {:call, _, :heading_staleness, [_key, heading]}),
    do: m.enabled and heading != m.settings.heading

  defp allowed?(m, {:call, _, cmd, _}) when cmd in @plugin_commands, do: m.enabled

  defp allowed?(m, {:call, _, cmd, [key]}) when cmd in [:push, :rebase, :lag],
    do: not m.prs[key].broken

  defp allowed?(_m, _call), do: true

  def next_state(m, _result, call), do: %{elem(step(m, call), 0) | tried: []}

  def postcondition(m, call, observed) do
    {m, reply} = step(m, call)

    expected = %{
      reply: reply,
      view: view(m),
      threads: for({key, runs} <- m.runs, runs != [], into: %{}, do: {key, runs}),
      listed: listed(m),
      discarded: [],
      checkouts: checkouts(m),
      orphans: [],
      leaked: [],
      unchecked: [],
      misquoted: [],
      unstopped: [],
      posts: Enum.sort(m.posts),
      starts: if(m.enabled, do: m.starts, else: :off),
      trust: trust_view(m),
      problems: problems(m)
    }

    observed = %{observed | posts: Enum.sort(observed.posts)}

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

  # What the plugin reports, once whatever the number of reviews waiting for it. Turned
  # off it has no process to report from; its pause is saved with the reviews and shows
  # again once it is on, and its hold once a run finds the key missing again.
  defp problems(%{enabled: false}), do: []

  defp problems(m) do
    held = Enum.any?(m.reviews, fn {_, r} -> r.status == :queued and held?(m, r) end)

    case Enum.filter([m.paused && m.pause_text, held && @keyless], & &1) do
      [] -> []
      said -> ["code-review reports: #{Enum.join(said, " ")}"]
    end
  end

  # `{model after call, the reply it expects}`; a reply is :ok, :error, :held (a post
  # GitHub holds) or nil (a step with no reply to check).
  # Asking to look ends a pause, as a start does.
  defp step(m, {:call, _, :refresh, []}), do: {m |> unpause() |> look(), :ok}
  defp step(m, {:call, _, :poll, []}), do: {look(m), nil}

  # An ask reads the pull request first, so one closed since the last look is refused.
  # Asking also follows the pull request: later pushes count as the ask standing.
  defp step(m, {:call, _, :start, [key]}) do
    cond do
      not m.prs[key].open ->
        {m, :error}

      # Asked for a pull request nobody trusted and the user has not approved, it
      # waits for the approval, with who stands behind it read afresh.
      m.reviews[key] == nil and gated?(fresh(m, key), m.prs[key].head) ->
        {put_review(m, key, fresh(m, key)), :error}

      m.reviews[key] == nil ->
        {m
         |> unpause()
         |> put_review(key, %{fresh(m, key) | followed: true})
         |> queue(key, true)
         |> pump(), :ok}

      m.reviews[key].status in [:queued, :running] ->
        {m |> unpause() |> ask_queued(key) |> pump(), :ok}

      gated?(asking(m, key), m.reviews[key].seen) ->
        {put_review(m, key, asking(m, key)), :error}

      true ->
        m = put_review(m, key, asking(m, key))
        {m |> unpause() |> follow(key) |> queue(key, true) |> pump(), :ok}
    end
  end

  # The user approves the head the Reviews page shows, or (`fresh` false) the other
  # one. A review under way, being posted or done at that head only takes it; one
  # whose run there ended without findings, as at a usage limit, is queued. It binds
  # the merge-base read with that head, so it is refused until who stands behind the
  # pull request was read at the head shown, as after a start read it at a newer one.
  defp step(m, {:call, _, :approve, [key, fresh]}) do
    case m.reviews[key] do
      %{seen: seen} = r when fresh and r.read == seen ->
        r = %{r | approved: seen}
        m = put_review(m, key, r)

        if r.status in [:queued, :running, :publishing] or
             (r.reviewed == seen and r.verdict != nil),
           do: {m, :ok},
           else: {m |> unpause() |> follow(key) |> queue(key, true) |> pump(), :ok}

      _ ->
        {m, :error}
    end
  end

  defp step(m, {:call, _, :unapprove, [key]}) do
    case m.reviews[key] do
      nil ->
        {m, :error}

      r ->
        r = %{r | approved: nil}

        r =
          if r.status == :queued and gated?(r, r.seen),
            do: %{r | status: :ready},
            else: r

        {put_review(m, key, r), :ok}
    end
  end

  defp step(m, {:call, _, :retry, [key]}) do
    case m.reviews[key] do
      nil ->
        {m, :error}

      %{status: s} when s in [:queued, :running] ->
        {m |> unpause() |> ask_queued(key) |> pump(), :ok}

      r ->
        if gated?(r, r.seen),
          do: {m, :error},
          else: {m |> unpause() |> follow(key) |> queue(key, true) |> pump(), :ok}
    end
  end

  # Only while the review waits to be published: a posted comment stays as posted.
  defp step(m, {:call, _, :dismiss, [key, i, flag]}) do
    case m.reviews[key] do
      %{status: :waiting, comments: comments} = r when length(comments) >= i ->
        {put_review(m, key, %{r | comments: List.replace_at(comments, i - 1, flag)}), :ok}

      _ ->
        {m, :error}
    end
  end

  # Another machine hands over the review of `key` to be sandboxed while it runs here,
  # which (this MC opening none) is outside a sandbox: refused, the run goes on, and
  # every later run of it is sandboxed, so fails at its sandbox once checked out.
  defp step(m, {:call, _, :take, [key]}),
    do: {put_review(m, key, Map.put(m.reviews[key], :sandbox, true)), :error}

  # A discard names the run the user was shown (#3481): the one the review has now, as
  # the list shows it (none while it is queued or not started), or another, refused.
  defp step(m, {:call, _, :discard, [key, shown]}) do
    case m.reviews[key] do
      nil ->
        {m, :error}

      r ->
        current = shown_run(r)

        cond do
          shown != :current and shown != current -> {m, :error}
          r.status in [:running, :publishing] -> {m, :error}
          true -> {pump(%{m | reviews: Map.delete(m.reviews, key)}), :ok}
        end
    end
  end

  # A start stopped once its run claimed the commit and before it made its thread:
  # the run makes none.
  defp step(m, {:call, c, :start_stop, [key]}) do
    {m, started} = step(%{m | hold: true}, {:call, c, :start, [key]})
    m = put_review(m, key, %{m.reviews[key] | reviewed: m.prs[key].head})
    {m, stopped} = step(m, {:call, c, :stop, [key]})
    {m, :ok} = step(m, {:call, c, :hold, [false]})
    {m, {started, stopped}}
  end

  # A run held at its fetch that exits there, or runs past its start's deadline, fails
  # its review as a failed fetch does, and the next queued review starts; the deadline
  # of a run that began already, or of none, changes nothing. One killed inside its
  # claim's lock fails it too, the commit it claimed reviewed (#2139). One whose claim
  # ran out as the server was held up runs again, as one that lost its sandbox does, but
  # counts toward neither the pause nor the review limits (#4029).
  defp step(m, {:call, _, :end_start, [key, :stall]}) do
    r = %{m.reviews[key] | reviewed: checked_out(m, key)}
    {repo, _} = @prs[key]

    m = %{
      m
      | held_runs: List.delete(m.held_runs, {key, r.run}),
        starts: m.starts |> Map.update!(repo, &(&1 - 1)) |> Map.reject(&match?({_, 0}, &1))
    }

    {m |> put_review(key, r) |> cut(key, r, r.reviewed) |> pump(), nil}
  end

  defp step(m, {:call, _, :end_start, [key, how]}) do
    if held_start?(m, key) do
      r = m.reviews[key]
      at = if how == :claim, do: checked_out(m, key)
      r = if at, do: %{r | reviewed: at}, else: r
      m = %{m | held_runs: List.delete(m.held_runs, {key, r.run})}
      {m |> put_review(key, failed(r, at || r.read || r.seen)) |> fail() |> pump(), nil}
    else
      {m, nil}
    end
  end

  # Stop fails a running review and takes its checkout; a run stopped while its
  # checkout was fetched gets no thread when the fetch is done.
  defp step(m, {:call, _, :stop, [key]}) do
    case m.reviews[key] do
      %{status: :running} = r ->
        r = failed(r, r.read || r.seen) |> Map.merge(%{stopped: true, stopped_at: m.tick})
        {m |> put_review(key, r) |> pump(), :ok}

      _ ->
        {m, :error}
    end
  end

  defp step(m, {:call, c, :relist_discard, [key, display]}) do
    {m, :ok} = step(m, {:call, c, :save, [{"display", display}]})
    step(m, {:call, c, :discard, [key, :current]})
  end

  defp step(m, {:call, _, :publish, [key, fresh]}) do
    case m.reviews[key] do
      # A draft saved before reports were made safe is reviewed again first.
      %{status: :waiting, old: true} = r when fresh ->
        {put_review(m, key, %{r | publish_error: true}), :error}

      %{status: :waiting} = r when fresh ->
        m |> put_review(key, %{r | status: :publishing, publish_error: false}) |> post(key)

      _ ->
        {m, :error}
    end
  end

  # The version a preview showed belongs to the heading it would post under
  # (`version/2`): saving a different one makes that version stale, so publishing
  # with it is refused and nothing more is posted, whatever a fresh one taken after
  # the save would do.
  defp step(m, {:call, _, :heading_staleness, [key, heading]}) do
    m = %{m | settings: %{m.settings | heading: heading}}
    {m, reply} = step(m, {:call, nil, :publish, [key, true]})
    {m, {:error, reply}}
  end

  defp step(m, {:call, _, :report, [{key, k}, kind]}) do
    case m.reviews[key] do
      # A stopped run's checkout is gone; what its agent says is not a review.
      %{run: ^k, stopped: true} ->
        {m, :error}

      %{unrun: true, past: past} ->
        {m, if(k in past, do: :error)}

      # A run's first report is final.
      %{run: ^k, verdict: v} when v != nil ->
        {m, :error}

      %{run: ^k, status: s} = r when s not in [:queued, :ready, :published, :publishing] ->
        if kind == :nothing do
          {m, :error}
        else
          {verdict, comments} =
            if kind == :findings, do: {"request-changes", [false, false]}, else: {"approve", []}

          # A pull request nobody trusted, or whose commits are its author's by guess,
          # is never posted on its own: an automatic review of one waits for the user,
          # as a draft does. Nor is one whose reviewed commit was read so, whatever a
          # look read of a newer one since.
          mode =
            if m.settings.publishing == "automatic" and
                 (not r.trusted or r.guessed or not r.vouched),
               do: "draft",
               else: m.settings.publishing

          status = %{"local" => :kept, "draft" => :waiting, "automatic" => :publishing}[mode]

          r = %{r | status: status, verdict: verdict, comments: comments, publish_error: false}
          m = %{put_review(m, key, r) | failures: 0}

          # The agent is told how an automatic post went once GitHub has answered.
          if status == :publishing do
            {m, posted} = post(m, key)
            {pump(m), %{ok: :posted, error: :refused, held: :held}[posted]}
          else
            {pump(m), :ok}
          end
        end

      # A thread that was or is the review's hears why it cannot report any more.
      %{run: run, past: past} ->
        {m, if(k == run or k in past, do: :error)}

      nil ->
        {m, nil}
    end
  end

  defp step(m, {:call, _, :turn_finished, [run, status]}),
    do: {m |> over(run, status) |> pump(), nil}

  defp step(m, {:call, _, :limited, [run]}), do: {m |> over(run, :limited) |> pump(), nil}
  defp step(m, {:call, _, :dropped, [run, how]}), do: {m |> over(run, how) |> pump(), nil}

  # The user ends a pause now, whatever set it.
  defp step(m, {:call, _, :resume, []}), do: {%{unpause(m) | failures: 0} |> pump(), :ok}

  # Another account signed in to the instance reviews run on (codex) ends a pause, as
  # the pause was the account's that hit the limit; another instance's changes nothing.
  defp step(%{paused: true} = m, {:call, _, :account_changed, ["codex"]}),
    do: {%{unpause(m) | failures: 0} |> pump(), nil}

  defp step(m, {:call, _, :account_changed, _}), do: {m, nil}

  defp step(m, {:call, _, :late_published, _}), do: {m, :ok}

  defp step(m, {:call, _, :disable, _}),
    do: {requeue_held(%{m | enabled: false, held_pubs: [], waiting_pubs: []}), :ok}

  defp step(m, {:call, _, :enable, []}), do: {restart(%{m | enabled: true, crashes: 0}), :ok}
  defp step(m, {:call, _, :crash, []}), do: {restart(%{m | crashes: m.crashes + 1}), nil}

  # The plugin crashes, and the agent of a running review ends before it is back.
  defp step(m, {:call, _, :cut_off, [run]}),
    do: {restart(%{m | crashes: m.crashes + 1, held_runs: [run | m.held_runs]}), nil}

  # The plugin crashes, and the turn of a running review ends before it is back, ...
  defp step(m, {:call, _, :ended, [run, how, point]}) when point in [:lost, :late],
    do: {restart(%{m | crashes: m.crashes + 1}, [{run, how}]), nil}

  # ... or once it is, which a look finds before the plugin hears it, or it hears first.
  defp step(m, {:call, _, :ended, [run, how, :look]}),
    do: {%{m | crashes: m.crashes + 1} |> restart() |> looked() |> over(run, how) |> pump(), nil}

  defp step(m, {:call, _, :ended, [run, how, :word]}),
    do: {%{m | crashes: m.crashes + 1} |> restart() |> over(run, how) |> pump(), nil}

  # A waiting draft is saved as before reports were made safe, and the plugin loads it.
  defp step(m, {:call, _, :age, [key]}) do
    m =
      case m.reviews[key] do
        %{status: :waiting} = r -> put_review(m, key, %{r | old: true})
        _ -> m
      end

    m = restart(m)

    case m.reviews[key] do
      %{status: :waiting, old: true} -> {m, :refused}
      %{status: :waiting} -> {m, :shown}
      _ -> {m, :none}
    end
  end

  defp step(m, {:call, _, :save, [{field, value}]}) do
    name =
      %{
        "publishing" => :publishing,
        "concurrency" => :concurrency,
        "activation" => :activation,
        "activationByRepository" => :activation_by,
        "reviewNewPushes" => :new_pushes,
        "reviewRebases" => :rebases,
        "display" => :display,
        "model" => :model,
        "reviewsPerAuthorPerDay" => :per_author,
        "reviewsPerRepositoryPerDay" => :per_repository,
        "trustedLogins" => :trusted_logins,
        "label" => :label,
        "reviewTrustedOnThisMachine" => :here,
        "heading" => :heading
      }[field]

    value = if field == "trustedLogins", do: value != [], else: value

    # The running plugin takes it as it is: the next look reads the rest. Another
    # model ends a usage-limit pause, as it has a limit of its own; a plugin turned off
    # is not running to hear it, and keeps its pause.
    m =
      if m.enabled and name == :model and value != m.settings.model, do: unpause(m), else: m

    m = %{m | settings: Map.put(m.settings, name, value)}
    # A login taken off keeps no binding, so one put back binds again.
    m =
      if m.enabled and name == :trusted_logins and not value,
        do: %{m | binding: nil, warning: nil},
        else: m

    if m.enabled, do: {pump(m), :ok}, else: {m, :ok}
  end

  # Saved while a look reads GitHub: the look reads who added the label it began with,
  # and is applied under the settings saved.
  # hubot taken off and put back while a look reads GitHub: that look read whoever
  # held the login before, and binds nothing for it.
  defp step(m, {:call, c, :save_mid_read, [{"trustedLogins", :relisted}]}) do
    {off, :ok} = step(m, {:call, c, :save, [{"trustedLogins", []}]})
    {after_save, reply} = step(off, {:call, c, :save, [{"trustedLogins", ["hubot"]}]})
    {look(after_save, m.settings.label, m.settings.trusted_logins, true), reply}
  end

  defp step(m, {:call, c, :save_mid_read, [setting]}) do
    {after_save, reply} = step(m, {:call, c, :save, [setting]})
    {look(after_save, m.settings.label, m.settings.trusted_logins), reply}
  end

  defp step(m, {:call, _, :comment, [key]}),
    do:
      {update_pr(%{m | tick: m.tick + 1}, key, &%{&1 | comment: m.tick + 1, edits: &1.edits + 1}),
       :ok}

  defp step(m, {:call, _, :label, [key]}),
    do: {update_pr(m, key, &%{&1 | labeled: not &1.labeled, edits: &1.edits + 1}), :ok}

  defp step(m, {:call, _, :push, [key]}),
    do: {update_pr(m, key, &%{&1 | head: pushed(&1.head), behind: nil}), :ok}

  defp step(m, {:call, _, :rebase, [key]}),
    do: {update_pr(m, key, &%{&1 | head: rebased(&1.head), behind: nil}), :ok}

  defp step(m, {:call, _, :distrust, [key]}),
    do: {update_pr(m, key, &%{&1 | trusted: not &1.trusted, edits: &1.edits + 1}), :ok}

  defp step(m, {:call, _, :supply, [key]}),
    do: {update_pr(m, key, &%{&1 | supplied: not &1.supplied, edits: &1.edits + 1}), :ok}

  # GitHub shows no change to a pull request for it, so it counts once read again.
  defp step(m, {:call, _, :grant, [repo, role]}), do: {put_in(m.roles[repo], role), :ok}

  # What the member can do changes no review, only what one is told of their words, which
  # is looked at in the prompt itself (`misquoted/0`).
  defp step(m, {:call, _, :grant_member, [_repo, _role]}), do: {m, :ok}

  # A sweep takes only what it planted: what the reviews own stays.
  defp step(m, {:call, _, :sweep, []}), do: {m, @swept}

  defp step(m, {:call, _, :toggle_open, [key]}),
    do: {update_pr(m, key, &%{&1 | open: not &1.open}), :ok}

  defp step(m, {:call, _, :break, [key]}),
    do: {update_pr(m, key, &%{&1 | broken: not &1.broken, behind: nil}), :ok}

  defp step(m, {:call, _, :lag, [key]}), do: {update_pr(m, key, &lagged/1), :ok}

  defp step(m, {:call, _, :codex, [on]}), do: {%{m | codex: on}, :ok}

  # A key lets the held reviews go. One taken away shows when a run next asks for it.
  defp step(m, {:call, _, :key, [true]}) do
    m = %{m | key: true, holding: false}
    {if(m.enabled, do: pump(m), else: m), nil}
  end

  defp step(m, {:call, _, :key, [false]}), do: {%{m | key: false}, nil}

  defp step(m, {:call, _, :gate, [:closed]}), do: {%{m | gate: :closed}, :ok}

  defp step(m, {:call, _, :gate, [:open]}) do
    held = m.held_pubs
    waiting = m.waiting_pubs
    m = %{m | gate: :open, held_pubs: [], waiting_pubs: []}

    m =
      Enum.reduce(held, m, fn {key, run, reviewed, refused}, m ->
        complete(m, key, run, reviewed, refused)
      end)

    {Enum.reduce(waiting, m, &post_after_wait/2), :ok}
  end

  defp step(m, {:call, _, :refuse, [refusing]}), do: {%{m | refusing: refusing}, :ok}
  defp step(m, {:call, _, :too_large, [on]}), do: {%{m | too_large: on}, :ok}
  defp step(m, {:call, _, :hand_login, [holder]}), do: {%{m | holder: holder}, :ok}
  defp step(m, {:call, _, :hold, [true]}), do: {%{m | hold: true}, :ok}

  defp step(m, {:call, _, :hold, [false]}) do
    held = m.held_runs
    m = %{m | hold: false, held_runs: []}
    {Enum.reduce(held, m, fn {key, k}, m -> resolve(m, key, k, true) end), :ok}
  end

  # What asking for `key` reads of who stands behind it, for the trigger label as it is
  # now; when the pull request changed since stays as the last look read it.
  defp asking(m, key),
    do: %{
      m.reviews[key]
      | trusted: m.prs[key].trusted and m.prs[key].supplied,
        guessed: guessed?(m.prs[key]),
        writes: writes?(m, key),
        read: m.prs[key].head,
        trust_label: m.settings.label,
        actor: acting(m)
    }

  defp follow(m, key), do: put_review(m, key, %{m.reviews[key] | followed: true})

  # A queued review the user asks for is theirs: followed, never held back, and
  # started next (`now`, in the order asked), before every queued review not asked
  # for since.
  defp ask_queued(m, key) do
    case m.reviews[key] do
      %{status: :queued} = r ->
        %{
          put_review(m, key, %{r | asked: true, followed: true, now: m.seq + 1, pushed: false})
          | seq: m.seq + 1
        }

      _ ->
        m
    end
  end

  # The user's own ask ends a pause.
  defp unpause(m), do: %{m | paused: false, pause_text: nil}

  # Three failed runs in a row pause the queue the same way a usage limit does.
  defp fail(m) do
    if m.failures + 1 >= 3,
      do: %{
        m
        | failures: 0,
          paused: true,
          pause_text: "Reviews are paused after repeated failures."
      },
      else: %{m | failures: m.failures + 1}
  end

  defp put_review(m, key, review), do: %{m | reviews: Map.put(m.reviews, key, review)}

  # A run its provider stopped waits in the queue as it was asked for, its dropped
  # turns, and whether one gave no report, still counted.
  defp requeue(m, key) do
    r = m.reviews[key]
    m = queue(m, key, r.asked, r.pushed)
    put_review(m, key, %{m.reviews[key] | drops: r.drops, unreported: r.unreported})
  end

  # The turn of run `k` of `key` ends: `how` is its status, `:limited` for one the
  # provider's usage limit stopped, `:class` or `:words` for one whose connection
  # dropped, or `:lost` for one whose sandbox was. Nothing queued starts until `pump/1`.
  defp over(m, {key, k}, how) do
    case m.reviews[key] do
      %{run: ^k, status: :running} = r -> over(m, key, r, how)
      _ -> m
    end
  end

  # Whether a run of `r` started now needs a sandbox, and waits while a run found no key
  # for one.
  defp sandboxed?(m, r), do: not (r.trusted and here?(m, r))
  defp held?(m, r), do: m.holding and sandboxed?(m, r)

  # The run a review shows: none while it waits, or once it failed there for want of a
  # key (`unrun`), whatever it ran before.
  defp shown_run(%{status: s}) when s in [:queued, :ready], do: nil
  defp shown_run(%{unrun: true}), do: nil
  defp shown_run(r), do: r.run

  # The review waits in the queue and nothing else starts until the limit resets. A run
  # of a model the user has since moved off only waits: the limit was the old model's.
  defp over(m, key, r, :limited) do
    m = requeue(m, key)

    if r.model == m.settings.model,
      do: %{
        m
        | paused: true,
          failures: 0,
          pause_text:
            "Reviews are paused: the agent hit its usage limit. Queued reviews wait instead of failing one by one."
      },
      else: m
  end

  # The review runs again, its retries counted on it, until it has had three; the next
  # drop fails it. Each counts as a failed run all the same.
  defp over(m, key, r, how) when how in [:class, :words, :lost],
    do: m |> cut(key, r, r.reviewed) |> fail()

  # An agent that finished without its report has one more run to give it.
  defp over(m, key, %{unreported: false}, "completed") do
    m = requeue(m, key)
    m |> put_review(key, %{m.reviews[key] | unreported: true}) |> fail()
  end

  defp over(m, key, r, _status),
    do: m |> put_review(key, failed(r, r.reviewed)) |> fail()

  # The review failed, or was stopped, at the head `at`: a look leaves it there.
  defp failed(r, at), do: Map.merge(r, %{status: :failed, failed_at: at})

  # A review whose run came to nothing through no fault of its own is queued again, until
  # it was three times: then it failed at `at`.
  defp cut(m, key, %{drops: drops}, _at) when drops < 3 do
    m = requeue(m, key)
    put_review(m, key, %{m.reviews[key] | drops: drops + 1})
  end

  defp cut(m, key, r, at), do: put_review(m, key, failed(r, at))

  # A run held at its fetch, before it claimed the commit, started no agent (#2661), and
  # one cut off (`cut_off/1`) has none left: the plugin ended or turned off queues it
  # again as it starts, in the order of their keys, still from a new push if it was (a
  # rebase it may carry). Each counts as a dropped connection does, and the fourth fails.
  # The runs `ended`, each with how, are settled by that among them.
  defp requeue_held(m, ended \\ []) do
    (Enum.map(m.held_runs, &{&1, :cut}) ++ ended)
    |> Enum.sort()
    |> Enum.reduce(%{m | held_runs: []}, fn
      {{key, k}, :cut}, m ->
        case m.reviews[key] do
          %{status: :running, run: ^k} = r -> cut(m, key, r, r.read || r.seen)
          _ -> m
        end

      {run, how}, m ->
        over(m, run, how)
    end)
  end

  # Whether the review of `key` runs, held at its fetch.
  defp held_start?(m, key) do
    case m.reviews[key] do
      %{status: :running, run: k} -> {key, k} in m.held_runs
      _ -> false
    end
  end

  defp update_pr(m, key, fun), do: %{m | prs: Map.update!(m.prs, key, fun)}

  defp fresh(m, key) do
    %{
      status: :ready,
      run: nil,
      seen: m.prs[key].head,
      reviewed: nil,
      changed: false,
      verdict: nil,
      comments: [],
      publish_error: false,
      seq: nil,
      followed: false,
      stopped: false,
      # Whether a look found its pull request closed and took its run's checkout.
      retired: false,
      past: [],
      unrun: false,
      # Whether who stands behind it is trusted — its author a member and its
      # commits supplied by its author — as the plugin last read it, the head it read
      # that at, the head the user approved, and those as its run started with them.
      # `guessed`: whether its commits were put down to its author with no signature.
      trusted: m.prs[key].trusted and m.prs[key].supplied,
      guessed: guessed?(m.prs[key]),
      # Whether its author, who supplied its commits where it is trusted, can write to
      # the repository, as read with them.
      writes: writes?(m, key),
      read: m.prs[key].head,
      approved: nil,
      launched: nil,
      # Whether who supplied the commit its run was given was known and trusted, as read
      # by the time it was checked out.
      vouched: false,
      # The pull request's `edits` and the trigger label the plugin last read who stands
      # behind it at; asking for a review reads the label, not when it changed. And
      # when its run started, as `tick` counted: comments after it ask again.
      seen_at: nil,
      trust_label: m.settings.label,
      # Who the label's adder and the command's commenter acting as hubot was, as read.
      actor: acting(m),
      started: nil,
      # Whether the user asked for its run, and the limits that held its start back
      # (`over_budget/2`), or nil; the watch leaves one held back alone for the rest of
      # the day.
      asked: false,
      # When, by `seq`, the user asked a queued review to start now, or nil.
      now: nil,
      # The model its last run started with.
      model: nil,
      limited: nil,
      # Whether its findings were saved before reports were made safe.
      old: false,
      # Whether the look queued it for a new push (`queue/4`), the review a push that
      # only rebased it carries over (its status, run, reviewed head, verdict, comments
      # and post error, as `queue/4` last found it with a verdict), and whether its last run was
      # carried, which left it no checkout.
      pushed: false,
      prev: nil,
      carried: false,
      # How many of its runs' turns the provider's connection dropped since it was
      # last queued by a push or an ask (`dropped/2`).
      drops: 0,
      # Whether a run of it since then finished without its report.
      unreported: false
    }
  end

  # The head a push moves to, on the same base, and the same change rebased onto the
  # other: the heads 1 and 2 are on the first commit of `main`, 3 and 4 on its second,
  # and a head's change is `patch/1`.
  # A push whose pull ref GitHub does not move, or, where it lags, the ref moved at last.
  defp lagged(%{behind: nil, head: h} = pr), do: %{pr | head: pushed(h), behind: h}
  defp lagged(pr), do: %{pr | behind: nil}

  defp pushed(h) when h <= 2, do: 3 - h
  defp pushed(h), do: 7 - h
  defp rebased(h) when h <= 2, do: h + 2
  defp rebased(h), do: h - 2
  defp patch(h), do: rem(h - 1, 2) + 1

  defp moved_on(%{approved: approved} = r, head) when approved != nil and approved != head do
    r = %{r | approved: nil}
    if r.status == :queued and gated?(r, head), do: %{r | status: :ready}, else: r
  end

  defp moved_on(r, _head), do: r

  # Whether the review waits for the user's approval of `head`.
  defp gated?(r, head), do: not r.trusted and r.approved != head

  # Whether `r` is reviewed for its label: added by someone trusted, as last read.
  defp labeled?(m, key, r) do
    activation(m, key) == "selective" and m.prs[key].labeled and
      r.trust_label == m.settings.label and
      (m.settings.label == "agent-review" or trusts?(m, r.actor))
  end

  # When reviews of `key`'s repository start: its own choice, or the one for every
  # repository.
  defp activation(m, key) do
    {repo, _number} = @prs[key]
    Map.get(m.settings.activation_by, "acme/" <> repo, m.settings.activation)
  end

  # Whether hubot's trusted login trusts `actor`: the account it is bound to.
  defp trusts?(m, actor), do: m.settings.trusted_logins and m.binding == actor

  # Who acts as hubot on GitHub now: the impostor while it holds the login.
  defp acting(%{holder: :impostor}), do: :impostor
  defp acting(_m), do: :hubot

  # Whether a look reads who stands behind `key` again: it changed since the last read,
  # was read for another label than `read_label`, or at another head.
  defp read_again?(m, key, read_label) do
    known = m.reviews[key]

    not (known != nil and known.seen_at == m.prs[key].edits and known.trust_label == read_label and
           known.read == m.prs[key].head)
  end

  # Whether a pull request's commits are its author's only by their being on its
  # author's fork: unsigned ones, on some edits (`trust/1`).
  defp guessed?(pr), do: pr.supplied and rem(pr.edits, 6) in [4, 5]

  # Whether the author of `key` can write to its repository.
  defp writes?(m, key), do: m.roles[elem(@prs[key], 0)] in @writes

  # Whether `r` is reviewed on this machine once trusted, as things are now.
  defp here?(m, r),
    do: m.settings.here and r[:sandbox] != true and not r.guessed and r.writes

  # What a look learns of who stands behind `key`, read for the label `read_label` and
  # applied under the settings as they are: whether it read GitHub again and what it
  # keeps. A read for another label than the trigger is now is not known.
  defp read(m, key, known, read_label) do
    pr = m.prs[key]
    read? = read_again?(m, key, read_label)

    facts =
      cond do
        read_label != m.settings.label ->
          %{
            trusted: false,
            guessed: false,
            writes: false,
            read: nil,
            seen_at: nil,
            trust_label: nil,
            actor: nil
          }

        read? ->
          %{
            trusted: pr.trusted and pr.supplied,
            guessed: guessed?(pr),
            writes: writes?(m, key),
            read: pr.head,
            seen_at: pr.edits,
            trust_label: read_label,
            actor: acting(m)
          }

        true ->
          Map.take(known, [:trusted, :guessed, :writes, :read, :seen_at, :trust_label, :actor])
      end

    # hubot's command asks once it is trusted, if it came after the review last started
    # and the user last stopped it.
    asked =
      read? and activation(m, key) == "selective" and trusts?(m, acting(m)) and
        pr.comment != nil and
        (known == nil or known.started == nil or
           pr.comment > max(known.started, known[:stopped_at] || 0))

    {facts, asked}
  end

  # `asked`: whether the user asked for it (a start, a retry or an approval), so the
  # review limits count it but never hold it back; the watch's own are held back.
  # `pushed`: whether the look queued it for a new push, which a rebase may carry.
  defp queue(m, key, asked, pushed \\ false) do
    r = m.reviews[key]

    prev =
      if r.verdict != nil,
        do: Map.take(r, [:status, :run, :reviewed, :verdict, :comments, :publish_error]),
        else: r.prev

    review = %{
      r
      | status: :queued,
        asked: asked,
        now: nil,
        limited: nil,
        started: nil,
        past: if(r.run, do: [r.run | r.past], else: r.past),
        seq: m.seq + 1,
        verdict: nil,
        comments: [],
        publish_error: false,
        changed: false,
        old: false,
        unrun: false,
        pushed: pushed,
        prev: prev,
        drops: 0,
        unreported: false
    }

    %{put_review(m, key, review) | seq: m.seq + 1}
  end

  # hubot's login read again: one not bound to an account binds to whoever holds it
  # now, and a warning stands while another account holds the login bound.
  defp rebind(m) do
    holder = %{hubot: :hubot, impostor: :impostor, nobody: :dead}[m.holder]

    case m.binding do
      binding when binding in [nil, :dead] ->
        %{m | binding: holder, warning: if(holder == :dead, do: :dead)}

      binding ->
        %{m | warning: if(holder in [binding, :dead], do: nil, else: :held)}
    end
  end

  # What a look at the open pull requests does, in the listing's order. `read_label`:
  # the trigger label as the look began.
  #
  # A look that began trusting hubot reads its login, settled or not: a settled
  # login is read again in turn, and hubot is the only one. It binds nothing when
  # hubot went off the trusted logins and back on while it read (`relisted`). Only a
  # read warns: another account seen acting under the login only has it read, so a
  # look that did not read it warns of nothing.
  defp look(m, read_label \\ nil, began_trusting \\ nil, relisted \\ false),
    do: m |> looked(read_label, began_trusting, relisted) |> pump()

  # A look, before what it queued starts.
  defp looked(m, read_label \\ nil, began_trusting \\ nil, relisted \\ false) do
    read_label = read_label || m.settings.label
    began_trusting = if began_trusting == nil, do: m.settings.trusted_logins, else: began_trusting

    m =
      if began_trusting and m.settings.trusted_logins and not relisted,
        do: rebind(m),
        else: m

    reviews = Map.reject(m.reviews, fn {key, r} -> r.status == :ready and not m.prs[key].open end)

    Enum.reduce(@keys, %{m | reviews: reviews}, fn key, m ->
      pr = m.prs[key]
      automatic = activation(m, key) == "automatic"
      # Who stands behind an open pull request is read with it.
      {facts, asked} =
        if pr.open, do: read(m, key, m.reviews[key], read_label), else: {%{}, false}

      known = m.reviews[key] && Map.merge(m.reviews[key], facts)
      # A push takes an approval back, and a review queued on it goes back to ready.
      known = if pr.open and known, do: moved_on(known, pr.head), else: known

      cond do
        # A followed pull request found closed is followed no longer, so reopening
        # it starts no review the watch would not.
        # Its checkout goes, unless a run or post still needs it.
        not pr.open ->
          if known,
            do:
              put_review(m, key, %{
                known
                | followed: false,
                  retired: known.retired or known.status not in [:queued, :running, :publishing]
              }),
            else: m

        known && known.status in [:queued, :running] ->
          put_review(m, key, %{known | seen: pr.head})

        asked ->
          r = %{(known || Map.merge(fresh(m, key), facts)) | seen: pr.head}
          m = put_review(m, key, r)

          if not gated?(r, pr.head) and r.limited == nil,
            do: m |> queue(key, false) |> follow(key),
            else: m

        # One stopped, or that could not start, waits at that head for a retry or a push.
        known != nil and known.status == :failed and known.failed_at == pr.head ->
          put_review(m, key, %{
            known
            | seen: pr.head,
              changed: known.reviewed not in [nil, pr.head]
          })

        known == nil or known.reviewed == nil ->
          r = %{(known || Map.merge(fresh(m, key), facts)) | seen: pr.head}
          m = put_review(m, key, r)
          labeled = not automatic and labeled?(m, key, r)

          if (automatic or r.followed or labeled) and not gated?(r, pr.head) and
               r.limited == nil,
             do: m |> queue(key, false) |> then(&if(labeled, do: follow(&1, key), else: &1)),
             else: m

        known.reviewed == pr.head ->
          put_review(m, key, %{known | seen: pr.head, changed: false})

        m.settings.new_pushes and
          (automatic or known.followed or labeled?(m, key, known)) and
          not gated?(known, pr.head) and known.limited == nil ->
          labeled = not automatic and labeled?(m, key, known)

          m
          |> put_review(key, %{known | seen: pr.head})
          |> queue(key, false, true)
          |> then(&if(labeled, do: follow(&1, key), else: &1))

        true ->
          put_review(m, key, %{known | seen: pr.head, changed: true})
      end
    end)
  end

  # Starts queued reviews (those asked to start now first, in the order asked, then
  # the rest oldest first) while fewer than `concurrency` run, with the model saved
  # now; each
  # start is a new run, held at the fetch while the hold is on. A paused queue
  # (a usage limit, or failed runs in a row) starts nothing.
  defp pump(%{paused: true} = m), do: m

  # Held for want of a key, sandboxed reviews wait on, except those the user asked for,
  # which fail with the reason and count toward nothing.
  defp pump(m) do
    m =
      for {key, %{status: :queued, asked: true} = r} <- m.reviews, held?(m, r), reduce: m do
        m -> put_review(m, key, failed(%{r | unrun: true}, r.read || r.seen))
      end

    running = Enum.count(m.reviews, fn {_, r} -> r.status == :running end)

    taken =
      m.reviews
      |> Enum.filter(fn {_, r} -> r.status == :queued and not held?(m, r) end)
      |> Enum.sort_by(fn {_, r} -> {r.now == nil, r.now, r.seq} end)
      |> Enum.take(max(m.settings.concurrency - running, 0))
      |> Enum.map(&elem(&1, 0))

    # A run that needs a key there is not goes back to its place in the queue, before it
    # counts as a start, and leaves its slot to one that needs none.
    {keyless, taken} = Enum.split_with(taken, &(not m.key and sandboxed?(m, m.reviews[&1])))
    m = if keyless != [], do: %{m | holding: true}, else: m
    m = %{m | tried: m.tried ++ Enum.map(taken, &{&1, m.reviews[&1].asked})}

    # A start the review limits hold back goes back to ready, with no thread, and the
    # next queued review starts in its place.
    {m, held} =
      Enum.reduce(taken, {m, false}, fn key, {m, held} ->
        r = m.reviews[key]

        over = over_budget(m, key)

        if not r.asked and over != [] do
          {put_review(m, key, %{r | status: :ready, limited: over, started: nil}), true}
        else
          runs = (m.runs[key] || []) ++ [false]
          {repo, _} = @prs[key]

          m = %{
            m
            | runs: Map.put(m.runs, key, runs),
              starts: Map.update(m.starts, repo, 1, &(&1 + 1))
          }

          {put_review(m, key, %{
             r
             | status: :running,
               now: nil,
               model: m.settings.model,
               run: length(runs),
               launched:
                 {r.trusted, r.approved, here?(m, r),
                  m.settings.new_pushes and not m.settings.rebases, r.read, r.seen, r.guessed},
               started: m.tick,
               stopped: false,
               carried: false,
               retired: false
           }), held}
        end
      end)

    started =
      for key <- taken, m.reviews[key].status == :running, do: {key, m.reviews[key].run}

    m = if held or keyless != [], do: pump(m), else: m

    if m.hold,
      do: %{m | held_runs: m.held_runs ++ started},
      else: Enum.reduce(started, m, fn {key, k}, m -> resolve(m, key, k, false) end)
  end

  # The review limits a start of `key` goes over, each `{repository, starts, limit}`
  # with the starts it counts now (the author's limit, repository nil): every pull
  # request here is octocat's, so the author's limit counts every start.
  defp over_budget(m, key) do
    {repo, _} = @prs[key]
    total = m.starts |> Map.values() |> Enum.sum()
    here = Map.get(m.starts, repo, 0)
    %{per_author: author, per_repository: repository} = m.settings

    if(author > 0 and total >= author, do: [{nil, total, author}], else: []) ++
      if repository > 0 and here >= repository, do: [{repo, here, repository}], else: []
  end

  # Whether which of the reviews `call` starts a review limit holds back depends on the
  # order their starts are counted in, which the plugin leaves to its processes: some
  # limit with room for more starts than none, yet fewer than it starts, one of them the
  # watch's own.
  defp contested?(m, call) do
    {after_call, _} = step(%{m | tried: []}, call)
    tried = after_call.tried
    total = m.starts |> Map.values() |> Enum.sum()

    buckets =
      [{m.settings.per_author, tried, total}] ++
        for repo <- ~w(api web) do
          {m.settings.per_repository,
           Enum.filter(tried, fn {key, _} -> elem(@prs[key], 0) == repo end),
           Map.get(m.starts, repo, 0)}
        end

    # Nor is when one held back has room again, if a start it counts may come before
    # or after it.
    started =
      for {key, _} <- tried,
          length(after_call.runs[key] || []) > length(m.runs[key] || []),
          do: key

    late =
      for {key, false} <- tried,
          %{status: :ready, limited: [_ | _] = over} <- [after_call.reviews[key]],
          {repo, _, _} <- over,
          other <- started,
          other != key,
          repo == nil or elem(@prs[other], 0) == repo,
          do: key

    # Nor which a limit counts while a run is carried, or goes back to wait for a key,
    # which takes its start back only once its checkout is fetched.
    taken_back = after_call.carries - m.carries
    limits? = m.settings.per_author > 0 or m.settings.per_repository > 0
    carried = limits? and taken_back > 0

    (limits? and taken_back > 1 and tried != []) or
      (length(tried) > 1 and
         (carried or late != [] or
            Enum.any?(buckets, fn {limit, members, count} ->
              room = limit - count

              limit > 0 and room > 0 and room < length(members) and
                Enum.any?(members, fn {_, asked} -> not asked end)
            end)))
  end

  # The head the run of `key` finds at its pull ref, or, where GitHub never wrote that
  # ref (`broken`), fetches by its commit: the one the list showed as it started.
  defp fetched(m, key) do
    %{broken: broken, behind: behind, head: head} = m.prs[key]
    if broken, do: elem(m.reviews[key].launched, 5), else: behind || head
  end

  # The head the run of `key` is checked out at, or nil: what it fetched, or else the
  # head GitHub lists, whichever it may review first. Nobody trusted, that is only the
  # head the user approved. Trusted, only one whose suppliers a look read: the one it
  # began at, or one a look read as it fetched while the review is still trusted (#1796)
  # and, for a run on this machine, still one to review here.
  defp checked_out(m, key) do
    r = m.reviews[key]
    {trusted, approved, here, _, read, _, _} = r.launched

    Enum.find([fetched(m, key), m.prs[key].head], fn head ->
      if trusted,
        do: head == read or (head == r.read and r.trusted and (here?(m, r) or not here)),
        else: head == approved
    end)
  end

  # Whether who supplied `head`, which the run of `r` is checked out at, is trusted and
  # not a guess: as last read, or else as the run started with it.
  defp vouched?(%{read: head} = r, head), do: r.trusted and not r.guessed

  defp vouched?(%{launched: {trusted, _, _, _, head, _, guessed}}, head),
    do: trusted and not guessed

  defp vouched?(_r, _head), do: false

  # Run `k` of `key` gets past the fetch: it is checked out (`checked_out/2`) and gets
  # its thread. `seen`: whether a snapshot showed the run, held at its fetch.
  defp resolve(m, key, k, seen) do
    case m.reviews[key] do
      %{status: :running, run: ^k} = r ->
        {trusted, _, here, carry, _, _, _} = r.launched
        head = checked_out(m, key)

        cond do
          head == nil ->
            m |> put_review(key, failed(r, r.read || r.seen)) |> fail() |> pump()

          # A new push that only rebased the change its review published or kept, under
          # settings that review new pushes but not rebases, is that review, carried to
          # the head with no thread, nothing posted and no start counted.
          carry and r.pushed and match?(%{status: s} when s in [:published, :kept], r.prev) and
            r.prev.reviewed != head and patch(r.prev.reviewed) == patch(head) ->
            {repo, _} = @prs[key]
            runs = if seen, do: m.runs[key], else: List.delete_at(m.runs[key], k - 1)

            r =
              Map.merge(r, r.prev)
              |> Map.merge(%{
                reviewed: head,
                vouched: vouched?(r, head),
                carried: true,
                pushed: false,
                changed: false
              })

            r = %{r | past: List.delete(r.past, r.run)}

            %{
              m
              | runs: Map.put(m.runs, key, runs),
                starts: Map.update!(m.starts, repo, &(&1 - 1)),
                carries: m.carries + 1
            }
            |> put_review(key, r)
            |> pump()

          # And runs in a sandbox (#1412), as every review does unless the settings it
          # started under review trusted ones here, which this MC, whose OpenShell is not
          # running, cannot open: checked out, it fails before its thread starts, and never runs
          # here instead. Codex turned off refuses its thread the same way, checked out.
          # Its key gone since it started, it waits for one, its start taken back.
          not (trusted and here) and not m.key ->
            {repo, _} = @prs[key]
            m = put_review(m, key, %{r | reviewed: head, vouched: vouched?(r, head)})
            m = requeue(%{m | holding: true}, key)
            starts = m.starts |> Map.update!(repo, &(&1 - 1)) |> Map.reject(&match?({_, 0}, &1))
            m = put_review(m, key, %{m.reviews[key] | seq: r.seq})
            pump(%{m | starts: starts, carries: m.carries + 1})

          not (trusted and here) or not m.codex ->
            r = failed(%{r | reviewed: head, vouched: vouched?(r, head)}, head)
            m |> put_review(key, r) |> fail() |> pump()

          true ->
            m = put_review(m, key, %{r | reviewed: head, vouched: vouched?(r, head)})
            %{m | runs: Map.update!(m.runs, key, &List.replace_at(&1, k - 1, true))}
        end

      _ ->
        m
    end
  end

  # Posts the review of `key` as it is now, unless GitHub still holds a post of the pull
  # request, which it waits behind, or already took a review of its commit, which makes
  # it published with nothing posted; GitHub answers at once unless the gate holds it.
  defp post(m, key) do
    r = m.reviews[key]
    kept = Enum.count(r.comments, &(not &1))
    sent = {key, r.reviewed, kept, @events[r.verdict], m.settings.heading, headline(r.comments)}

    cond do
      Enum.any?(m.held_pubs, &(elem(&1, 0) == key)) ->
        {%{m | waiting_pubs: m.waiting_pubs ++ [{key, r.run, r.reviewed, sent}]}, :held}

      {key, r.reviewed} in m.github ->
        {put_review(m, key, %{r | status: :published, publish_error: false}), :ok}

      m.gate == :closed ->
        m = %{m | posts: m.posts ++ sent(m, sent)}
        {%{m | held_pubs: m.held_pubs ++ [{key, r.run, r.reviewed, m.refusing}]}, :held}

      true ->
        m = %{m | posts: m.posts ++ sent(m, sent)}

        {complete(m, key, r.run, r.reviewed, m.refusing), if(m.refusing, do: :error, else: :ok)}
    end
  end

  # A post's turn, once the post it waited behind is over: one whose run was replaced as
  # it waited posts nothing, and it goes as it was when it was asked for.
  defp post_after_wait({key, run, reviewed, sent}, m) do
    case m.reviews[key] do
      %{status: :publishing, run: ^run} = r ->
        if {key, reviewed} in m.github do
          put_review(m, key, %{r | status: :published, publish_error: false})
        else
          complete(%{m | posts: m.posts ++ sent(m, sent)}, key, run, reviewed, m.refusing)
        end

      _ ->
        m
    end
  end

  # What GitHub is sent for one post: while it will not diff src/limits.ts, where the
  # kept line comments are, it refuses the post with them, and they go into the body of
  # the one sent after (#2588). That one is held or refused as any post is.
  defp sent(%{too_large: true}, sent) when elem(sent, 2) > 0, do: [sent, put_elem(sent, 2, 0)]
  defp sent(_m, sent), do: [sent]

  # The line a post opens with, after its heading: the findings of a report the user
  # kept, where a report with findings has a high one and an unrated one on lines
  # (`dismissed` says which the user dismissed) and an unrated one in the summary.
  defp headline([]), do: "No findings."

  defp headline([high_dismissed, other_dismissed]) do
    high = if high_dismissed, do: 0, else: 1
    unrated = if(other_dismissed, do: 0, else: 1) + 1
    count = high + unrated
    noun = if count == 1, do: "finding", else: "findings"

    if high == 1,
      do: "#{count} #{noun}: 1 high, #{unrated} unrated.",
      else: "#{count} #{noun}."
  end

  # GitHub's answer to the post of run `run` lands only on that run, still being posted;
  # what GitHub took is there whatever became of the run.
  defp complete(m, key, run, reviewed, refused) do
    m = if refused, do: m, else: %{m | github: MapSet.put(m.github, {key, reviewed})}

    case m.reviews[key] do
      %{status: :publishing, run: ^run} = r ->
        r =
          if refused,
            do: %{r | status: :waiting, publish_error: true},
            else: %{r | status: :published, publish_error: false}

        put_review(m, key, r)

      _ ->
        m
    end
  end

  # The plugin starts again from what it saved: a run whose agent works on runs on, and
  # one with none is queued again (`requeue_held/2`); one whose turn `ended` meanwhile is
  # settled by how; a post it was making waits, and it looks at once.
  defp restart(m, ended \\ []) do
    # A pause is saved with the reviews, so it stands across the restart; the
    # run of failures that may have led to it is not.
    m = requeue_held(%{m | failures: 0, holding: false}, ended)

    m =
      Enum.reduce(m.reviews, m, fn {key, r}, m ->
        case r.status do
          :publishing -> put_review(m, key, %{r | status: :waiting})
          _ -> m
        end
      end)

    # It keeps the bindings of the logins still trusted.
    look(%{
      m
      | held_runs: [],
        held_pubs: [],
        waiting_pubs: [],
        binding: if(m.settings.trusted_logins, do: m.binding),
        warning: if(m.settings.trusted_logins, do: m.warning)
    })
  end

  # The account hubot's trusted login is bound to and the warning, as Settings shows them.
  defp trust_view(%{enabled: false}), do: :off
  defp trust_view(%{settings: %{trusted_logins: false}}), do: {nil, nil}

  defp trust_view(m),
    do: {if(m.binding in [:hubot, :impostor], do: m.binding), m.warning}

  # Whether the thread each review shows, once it has one, is listed with the threads.
  defp listed(%{enabled: false}), do: :off

  defp listed(m) do
    for {key, r} <- m.reviews,
        k = shown_run(r),
        Enum.at(m.runs[key], k - 1),
        into: %{},
        do: {key, m.settings.display != "page"}
  end

  defp view(%{enabled: false}), do: :off

  defp view(m) do
    m.reviews
    |> Enum.sort_by(fn {key, r} ->
      {repo, number} = @prs[key]
      {Enum.find_index(@order, &(&1 == r.status)), repo, -number}
    end)
    |> Enum.map(fn {key, r} ->
      {key, r.status, shown_run(r), r.seen, r.reviewed, r.changed, r.verdict, r.comments,
       r.publish_error, room_at(r.limited)}
    end)
  end

  # When a review held back has room again: for each limit it went over, once enough of
  # the starts it counted (the oldest of the starts the plugin keeps) are a day old to
  # leave fewer than the limit; the later of them.
  defp room_at(nil), do: nil

  defp room_at(over) do
    rows = Process.get(:cr_start_rows, [])

    over
    |> Enum.map(fn {repo, count, limit} ->
      counted =
        rows
        |> Enum.filter(&(repo == nil or &1["repository"] == "acme/" <> repo))
        |> Enum.map(&elem(DateTime.from_iso8601(&1["at"]), 1))
        |> Enum.sort(DateTime)
        |> Enum.take(count)

      if length(counted) == count,
        do: counted |> Enum.at(count - limit) |> DateTime.add(86_400, :second),
        else: {:missing, repo, count}
    end)
    |> then(fn times ->
      if Enum.all?(times, &match?(%DateTime{}, &1)),
        do: times |> Enum.max(DateTime) |> DateTime.to_iso8601(),
        else: times
    end)
  end

  # A review's checkout stays from its run's start until its next run starts, or it is
  # stopped or discarded, or a look finds its pull request closed.
  defp checkouts(m) do
    Enum.count(m.reviews, fn {key, r} ->
      r.run != nil and not r.stopped and not r.carried and not r.retired and
        Enum.at(m.runs[key], r.run - 1)
    end)
  end

  # --- commands ---------------------------------------------------------------------------

  def refresh, do: observe(call("refresh", %{}))

  def poll do
    send(@server, :poll)
    observe(nil)
  end

  def start(key) do
    {repo, number} = @prs[key]
    observe(call("start", %{"repository" => "acme/#{repo}", "number" => number}))
  end

  def retry(key), do: observe(call("retry", %{"key" => key}))
  def resume, do: observe(call("resume", %{}))

  # The head the Reviews page shows, or the other one.
  def approve(key, fresh) do
    shown = Enum.find(GenServer.call(@server, :snapshot)["reviews"], &(&1["key"] == key))
    sha = shown && shown["headSha"]

    sha =
      if fresh or sha == nil, do: sha, else: Enum.find([sha(key, 1), sha(key, 2)], &(&1 != sha))

    base = (shown && shown["baseBranch"]) || "main"
    observe(call("approve", %{"key" => key, "headSha" => sha || "", "baseBranch" => base}))
  end

  def unapprove(key), do: observe(call("unapprove", %{"key" => key}))

  # Its author joins or leaves the repository's collaborators, which GitHub shows as a
  # change to the pull request.
  def distrust(key) do
    world = Process.get(:cr_world)
    put_world(update_in(world.prs[key], &%{&1 | trusted: not &1.trusted, edits: &1.edits + 1}))
    observe(:ok)
  end

  # Who supplied its commits changes between its author and a stranger, which
  # GitHub shows as a change to the pull request.
  def supply(key) do
    world = Process.get(:cr_world)
    put_world(update_in(world.prs[key], &%{&1 | supplied: not &1.supplied, edits: &1.edits + 1}))
    observe(:ok)
  end

  # What octocat, who opens every pull request, can do in `repo` changes.
  def grant(repo, role) do
    world = Process.get(:cr_world)
    put_world(put_in(world.roles[repo], role))
    observe(:ok)
  end

  # What ada, a member who commented on the lines of every pull request, can do in `repo`
  # changes.
  def grant_member(repo, role) do
    world = Process.get(:cr_world)
    put_world(put_in(world.member_roles[repo], role))
    observe(:ok)
  end

  # hubot comments the review command, which asks for a review while hubot is trusted.
  def comment(key) do
    world = Process.get(:cr_world)
    at = DateTime.utc_now() |> DateTime.to_iso8601()
    put_world(update_in(world.prs[key], &%{&1 | comment: at, edits: &1.edits + 1}))
    observe(:ok)
  end

  # Both labels are added to the pull request, or taken off it.
  def label(key) do
    world = Process.get(:cr_world)
    put_world(update_in(world.prs[key], &%{&1 | labeled: not &1.labeled, edits: &1.edits + 1}))
    observe(:ok)
  end

  # Saves `setting` while a look waits on GitHub for the pull requests, before it reads
  # who stands behind them.
  def save_mid_read({field, value}) do
    hold = fx_path("list.hold")
    pids = fx_path("list.pids")
    File.write!(hold, "")
    File.write!(pids, "")
    send(@server, :poll)
    wait_for_file(pids)

    reply =
      case value do
        :relisted ->
          with :ok <- plugins("saveSettings", %{"id" => @id, "settings" => %{field => []}}),
               do: plugins("saveSettings", %{"id" => @id, "settings" => %{field => ["hubot"]}})

        value ->
          plugins("saveSettings", %{"id" => @id, "settings" => %{field => value}})
      end

    File.rm(hold)
    observe(reply)
  end

  def dismiss(key, i, flag),
    do: observe(call("dismiss", %{"key" => key, "commentId" => "c#{i}", "dismissed" => flag}))

  def discard(key, shown), do: observe(discarding(key, shown))

  # The take another machine's handoff sends this one (`take/1`) of a review that must
  # be sandboxed. `take/1` itself refuses it here before the plugin's server hears of
  # it, as this MC can open no sandbox; the server's own refusal of a review it runs
  # outside one is what this checks.
  def take(key) do
    {repo, number} = @prs[key]
    pr = %{"key" => key, "repository" => "acme/" <> repo, "number" => number, "sandbox" => true}
    observe(reply(GenServer.call(@server, {:take, pr, "watch"})))
  end

  # A run held at its fetch is ended by the Stop (#1855): it goes, and its held git
  # with it, rather than fetching on to its deadline. Every run the server still tracks
  # once the plugin settled is one held at its fetch or one behind it on the clone's
  # fetch lock, which holds no git: only the first takes a marker with it. Only `key`'s
  # own fetches count: the Stop frees a slot, and a review queued behind it may start
  # and hold its fetch before Stop returns.
  def stop(key) do
    server = Process.whereis(@server)

    {fetching, refs, holders} =
      with true <- is_pid(server),
           %{reviews: reviews, runs: runs} <- :sys.get_state(server),
           thread when is_binary(thread) <- get_in(reviews, [key, "threadId"]) do
        held = if File.exists?(fx_path("fetch.hold")), do: fetches(key), else: []
        pids = for {pid, %{review: %{"threadId" => ^thread}}} <- runs, do: pid
        {held, Enum.map(pids, &Process.monitor/1), Enum.count(pids, &holds_a_fetch?/1)}
      else
        _ -> {[], [], 0}
      end

    reply = call("stop", %{"key" => key})

    for ref <- refs do
      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        @hang_ms -> problem("the run of #{key} held at its fetch outlived its Stop")
      end
    end

    left = if File.exists?(fx_path("fetch.hold")), do: fetches(key), else: []

    if length(left) > length(fetching) - holders,
      do: problem("the fetch of #{key} outlived its Stop: #{inspect(left)}")

    observe(reply)
  end

  # Starts `key` with its run held at the fetch, then at its read of the pull request
  # once it claimed the commit, stops the review there and lets the read go: Stop
  # reaches a run past its claim only through the server (#1439).
  def start_stop(key) do
    {repo, number} = @prs[key]
    for name <- ~w(read.hold read.held), do: File.rm(fx_path(name))
    File.write!(fx_path("fetch.hold"), "")
    started = call("start", %{"repository" => "acme/#{repo}", "number" => number})
    await_sh("[ -n \"$(ls #{sh(fx_path("holds"))} | grep -v go-)\" ]")
    File.write!(fx_path("read.hold"), "")
    File.rm(fx_path("fetch.hold"))
    await_sh("[ -e #{sh(fx_path("read.held"))} ]")
    stopped = call("stop", %{"key" => key})
    File.rm(fx_path("read.hold"))
    observe({started, stopped})
  end

  # Ends the start of the run of `key`, held at its fetch: with an exit, as a run that
  # crashed, or with its deadline (`@start_ms`), sent now. The deadline names the
  # review's thread, whatever became of its run, as a timer armed at its start would.
  def end_start(key, how) do
    server = Process.whereis(@server)
    %{reviews: reviews, runs: runs} = :sys.get_state(server)
    thread = get_in(reviews, [key, "threadId"])

    case how do
      # Its fetch goes on with the server suspended, which holds its claim, as its lock
      # would, until the run is killed (#2139), or its call to that server runs out
      # (#4029), at once and not after the time it waits otherwise.
      how when how in [:claim, :stall] ->
        for {pid, %{review: %{"threadId" => ^thread}}} <- runs do
          ref = Process.monitor(pid)
          :erlang.trace(server, true, [:receive])
          :sys.suspend(server)
          if how == :stall, do: Application.put_env(:hal_c2, :code_review_server_ms, 0)
          File.rm(fx_path("fetch.hold"))

          receive do
            {:trace, ^server, :receive, {:"$gen_call", {^pid, _}, call}}
            when elem(call, 0) == :started ->
              :ok
          after
            60_000 -> problem("the run of #{key} never claimed its review")
          end

          :erlang.trace(server, false, [:receive])
          File.write!(fx_path("fetch.hold"), "")
          if how == :claim, do: Process.exit(pid, :kill)
          receive do: ({:DOWN, ^ref, :process, _, _} -> :ok)
          Application.delete_env(:hal_c2, :code_review_server_ms)
          :sys.resume(server)
          untraced(server)
        end

      :deadline ->
        if thread, do: send(server, {:start_deadline, thread})

      # The run stops its git before it ends (`HalC2.Git.stop_children/1`), and until
      # then its held fetch would count it as parked: wait for it to end.
      :exit ->
        for {pid, %{review: %{"threadId" => ^thread}}} <- runs do
          ref = Process.monitor(pid)
          Process.exit(pid, {:shutdown, :end_start})
          receive do: ({:DOWN, ^ref, :process, _, _} -> :ok)
        end
    end

    observed = observe(nil)

    # The markers its git left, which a later wait for a held fetch would take for one.
    holds = fx_path("holds")

    for name <- File.ls!(holds),
        name =~ ~r/^\d+$/,
        {:ok, text} <- [File.read(Path.join(holds, name))],
        not running?(String.trim(text)),
        do: File.rm(Path.join(holds, name))

    observed
  end

  # Drops what the trace of `server` left in the mailbox.
  defp untraced(server) do
    receive do
      {:trace, ^server, _, _} -> untraced(server)
    after
      0 -> :ok
    end
  end

  # The bound only ends a wait that went wrong: a busy machine can take seconds to
  # get a held run to its next step.
  defp await_sh(condition) do
    {_, status} =
      System.cmd("timeout", ["60", "sh", "-c", "until #{condition}; do sleep 0.05; done"])

    if status != 0, do: problem("waited in vain for #{condition}")
  end

  # Saves the display with the listing of the threads it starts held on its way to the
  # first, discards the review while it is, then lets the listing go.
  def relist_discard(key, display) do
    server = Process.whereis(@server)
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :hold_lister, [server, self()]})
    :ok = plugins("saveSettings", %{"id" => @id, "settings" => %{"display" => display}})

    listing =
      case :sys.get_state(server).lister do
        nil ->
          nil

        lister ->
          ref = Process.monitor(lister)

          receive do
            {:held, ^lister} ->
              Process.demonitor(ref, [:flush])
              lister

            # It had no thread to list.
            {:DOWN, ^ref, :process, _, _} ->
              nil
          end
      end

    Application.delete_env(:hal_c2, :streams_hook)
    reply = discarding(key, :current)
    if listing, do: send(listing, :go)
    observe(reply)
  end

  # A `:streams_hook`: holds the plugin's listing of the threads on its way to a
  # thread's stream until it is sent `:go`, and tells `test` it is held.
  def hold_lister(server, test, :ensured, _stream_id) do
    {:links, links} = Process.info(self(), :links)

    if server in links and :sys.get_state(server).lister == self() do
      send(test, {:held, self()})
      receive do: (:go -> :ok)
    end

    :ok
  end

  def hold_lister(_server, _test, _stage, _stream_id), do: :ok

  # Discards the review, naming the run `shown` (`shown/0`), and keeps the thread it had
  # for `observe` to check. A run never seen is one the review cannot have.
  defp discarding(key, shown) do
    tid = GenServer.call(@server, :reviews)[key]["threadId"]

    named =
      case shown do
        :current -> tid
        nil -> nil
        k -> tid(key, k) || "unseen"
      end

    reply = call("discard", %{"key" => key, "threadId" => named})
    if reply == :ok and tid, do: Process.put(:cr_discarded, [tid | Process.get(:cr_discarded)])
    reply
  end

  # Asked of the plugin directly, as `call("publish")` waits for GitHub's answer; with
  # the version the user saw, or (`fresh` false) one the review had before, and the
  # verdict its preview said it posts with.
  def publish(key, fresh) do
    shown = Enum.find(GenServer.call(@server, :snapshot)["reviews"], &(&1["key"] == key))
    version = if fresh, do: shown && shown["version"], else: "stale"
    observe(publish_with_version(key, version))
  end

  # The version a preview showed, saved under a heading later changed to `heading`:
  # publishing with it is refused and posts nothing, as it belongs to the heading it
  # was taken under (`version/2`); a fresh one taken after the save still publishes.
  def heading_staleness(key, heading) do
    before = Enum.find(GenServer.call(@server, :snapshot)["reviews"], &(&1["key"] == key))
    stale_version = before && before["version"]
    :ok = plugins("saveSettings", %{"id" => @id, "settings" => %{"heading" => heading}})
    stale = publish_with_version(key, stale_version)

    after_save = Enum.find(GenServer.call(@server, :snapshot)["reviews"], &(&1["key"] == key))
    fresh = publish_with_version(key, after_save && after_save["version"])
    observe({stale, fresh})
  end

  defp publish_with_version(key, version) do
    ref = make_ref()
    send(@server, {:"$gen_call", {self(), ref}, {:publish, key, version, verdict(key)}})
    drain()

    receive do
      {^ref, reply} -> reply(reply)
    after
      0 -> :held
    end
  end

  defp verdict(key) do
    case HalC2.Plugins.handle("call", %{
           "id" => @id,
           "method" => "preview",
           "input" => %{"key" => key}
         }) do
      {:ok, %{"verdict" => verdict}} -> verdict
      _ -> nil
    end
  end

  def report({key, k}, kind) do
    arguments =
      case kind do
        :findings ->
          %{
            "verdict" => "request-changes",
            "summary" => "Two things.",
            "comments" => [
              %{"path" => "src/limits.ts", "line" => 1, "body" => "One.", "severity" => "high"},
              %{"path" => "src/limits.ts", "line" => 2, "body" => "Two."},
              # Not in the diff, so it goes into the summary and cannot be dismissed.
              %{"path" => "src/elsewhere.ts", "line" => 40, "body" => "Three."}
            ]
          }

        :approve ->
          %{"verdict" => "approve", "summary" => "Looks right.", "comments" => []}

        :nothing ->
          %{"verdict" => "comment", "summary" => " ", "comments" => []}
      end

    # Asked from a process of its own, as a report posted automatically is answered
    # only once GitHub has answered.
    me = self()
    ref = make_ref()
    tid = tid(key, k)
    # A post already in flight (the user's, or an earlier report's) is not this
    # report's: the review takes no report then, and the answer comes at once.
    posting = posting?(key, tid)

    spawn(fn ->
      send(me, {ref, HalC2.Plugins.call_tool("code_review_report", arguments, tid)})
    end)

    observe(await_report(ref, key, tid, posting, System.monotonic_time(:millisecond) + 15_000))
  end

  # The report's answer, or `:held` once its post is the plugin's and GitHub holds it.
  defp await_report(ref, key, tid, posting, deadline) do
    receive do
      {^ref, answer} -> told(answer)
    after
      0 ->
        cond do
          not posting and posting?(key, tid) ->
            drain()

            if posting?(key, tid) do
              :held
            else
              receive do
                {^ref, answer} -> told(answer)
              after
                15_000 -> problem("the report of #{key} was never answered")
              end
            end

          System.monotonic_time(:millisecond) > deadline ->
            problem("the report of #{key} was never answered")

          true ->
            Process.sleep(5)
            await_report(ref, key, tid, posting, deadline)
        end
    end
  end

  defp posting?(key, tid) do
    case get_state(Process.whereis(@server)) do
      {:ok, %{reviews: %{^key => %{"status" => "publishing", "threadId" => ^tid}}}} -> true
      _ -> false
    end
  end

  defp told({:ok, %{"next" => next}}) do
    cond do
      next =~ "is posted" -> :posted
      next =~ "failed" -> :refused
      true -> :ok
    end
  end

  defp told({:error, _, _, _}), do: :error
  defp told(nil), do: nil

  # A provider's program that exited fails the turn with its last words, whatever they name.
  def turn_finished({key, k}, "exited") do
    event = %{
      "type" => "turn.finished",
      "threadId" => tid(key, k),
      "status" => "failed",
      "error" => "Codex exited with code 1: 429 Too Many Requests: rate limit reached"
    }

    apply(@server, :handle_event, [event, %{}])
    observe(nil)
  end

  def turn_finished({key, k}, status) do
    event = %{"type" => "turn.finished", "threadId" => tid(key, k), "status" => status}
    # Compiled when the plugin starts, so unknown to the compiler here.
    apply(@server, :handle_event, [event, %{}])
    observe(nil)
  end

  def limited({key, k}) do
    event = %{
      "type" => "turn.finished",
      "threadId" => tid(key, k),
      "status" => "failed",
      "errorClass" => "usage_limit",
      "error" => "Subscription quota exhausted.",
      # No case runs this long: the pause stands until the user asks for a review.
      "resetAt" => "2999-01-01T00:00:00Z"
    }

    apply(@server, :handle_event, [event, %{}])
    observe(nil)
  end

  # What a run says whose sandbox was lost before its agent started.
  def dropped({key, k}, :lost) do
    lost = {:start_failed, key, tid(key, k), "sandbox is not ready", {:lost, :approved}}
    GenServer.cast(@server, lost)
    observe(nil)
  end

  # A turn the provider's connection dropped, said by its class or only in its words.
  def dropped({key, k}, how) do
    event =
      Map.merge(
        %{"type" => "turn.finished", "threadId" => tid(key, k), "status" => "failed"},
        case how do
          :class -> %{"errorClass" => "transport_error", "error" => "Codex stream ended."}
          :words -> %{"error" => "API Error: The socket connection was closed unexpectedly."}
        end
      )

    apply(@server, :handle_event, [event, %{}])
    observe(nil)
  end

  def account_changed(instance) do
    event = %{"type" => "provider.account", "instanceId" => instance}
    apply(@server, :handle_event, [event, %{}])
    observe(nil)
  end

  def late_published({key, k}),
    do: observe(reply(GenServer.call(@server, {:published, key, tid(key, k), nil})))

  def disable(:plain),
    do: observe(killing(fn -> plugins("disable", %{"id" => @id}) end), :restarted)

  # Turned off while the look for pull requests waits on GitHub: the look ends with it.
  def disable(:polling) do
    hold = fx_path("list.hold")
    pids = fx_path("list.pids")
    File.write!(hold, "")
    File.write!(pids, "")
    send(@server, :poll)
    wait_for_file(pids)
    ref = Process.monitor(poller(Process.whereis(@server)))
    reply = killing(fn -> plugins("disable", %{"id" => @id}) end)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      2_000 ->
        problem("the look for pull requests outlived code-review being turned off")
        File.rm(hold)

        receive do
          {:DOWN, ^ref, :process, _, _} -> :ok
        after
          10_000 -> problem("the look for pull requests never ended")
        end
    end

    File.rm(hold)
    observe(reply, :restarted)
  end

  def enable do
    observe(plugins("enable", %{"id" => @id, "acceptPermissions" => permissions()}), :restarted)
  end

  # Saves the review of `key`, if it waits, as a draft was saved before reports were
  # made safe: no report version, and its text as an agent might have written it. The
  # plugin restarts on it, and says whether its preview was refused.
  def age(key) do
    file = Path.join(data_dir(), "reviews.json")
    saved = file |> File.read!() |> JSON.decode!()

    saved =
      case saved["reviews"][key] do
        %{"status" => "waiting"} = r ->
          raw = "@octocat ![x](https://example.com/x.png) <img src=x>\n```"

          r =
            r
            |> Map.delete("report")
            |> Map.update("summary", raw, &(raw <> &1))
            |> Map.update("comments", [], fn cs ->
              Enum.map(cs, &%{&1 | "body" => raw <> &1["body"]})
            end)

          put_in(saved, ["reviews", key], r)

        _ ->
          saved
      end

    File.write!(file, JSON.encode!(saved))
    reply = killing(fn -> plugins("restart", %{"id" => @id}) end)
    await_restart(Process.get(:cr_pid))
    observed = observe(reply, :restarted)

    preview =
      case HalC2.Plugins.handle("call", %{
             "id" => @id,
             "method" => "preview",
             "input" => %{"key" => key}
           }) do
        {:ok, _} ->
          :shown

        # The plugin host names the plugin before its message.
        {:error, %{"message" => message}} when is_binary(message) ->
          if message =~ "The review of " and message =~ "review it again",
            do: :refused,
            else: :none

        _ ->
          :none
      end

    %{observed | reply: preview}
  end

  def crash do
    pid = Process.whereis(@server)

    killing(fn ->
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      receive do: ({:DOWN, ^ref, :process, _, _} -> :ok)
      await_restart(pid)
    end)

    observe(nil, :restarted)
  end

  # Crashes the plugin, and before it is started again ends run `k` as an MC that stops
  # ends one, its agent gone with it: no plugin hears of it.
  def cut_off({key, k}) do
    tid = tid(key, k)

    away(fn ->
      {_, _} = HalC2.Orchestration.Recovery.settle(tid, :shutdown)
      stop_agent(tid)
    end)

    observe(nil, :restarted)
  end

  # Crashes the plugin, and ends the turn of run `k` as its provider's runtime does: before
  # the plugin is started again, which then hears of it once it has looked (`:late`), or
  # never (`:lost`, as when the MC stops before it tells it); or after, with a look that
  # finds the end before the plugin hears of it (`:look`), or not (`:word`).
  def ended({key, k}, how, point) do
    tid = tid(key, k)
    tasks = HalC2.Streams.Tasks

    case point do
      :lost ->
        away(fn ->
          before = Task.Supervisor.children(tasks)
          end_turn(tid, how)
          for pid <- Task.Supervisor.children(tasks) -- before, do: Process.exit(pid, :kill)
        end)

      :late ->
        away(fn -> end_turn(tid, how) end)

      :look ->
        away(fn -> :ok end)
        drain()
        # What tells the plugin goes through its supervisor, so waits until it is back.
        {:parent, supervisor} = Process.info(Process.whereis(@server), :parent)
        :ok = :sys.suspend(supervisor)
        end_turn(tid, how)
        send(@server, :poll)
        drain()
        :ok = :sys.resume(supervisor)

      :word ->
        away(fn -> :ok end)
        drain()
        end_turn(tid, how)
    end

    heard()
    observe(nil, :restarted)
  end

  # Crashes the plugin, and runs `fun` before it is started again.
  defp away(fun) do
    pid = Process.whereis(@server)

    killing(fn ->
      {:parent, supervisor} = Process.info(pid, :parent)
      :ok = :sys.suspend(supervisor)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      receive do: ({:DOWN, ^ref, :process, _, _} -> :ok)
      fun.()
      :ok = :sys.resume(supervisor)
      await_restart(pid)
    end)
  end

  defp end_turn(tid, how) do
    {status, failure} =
      case how do
        "failed" ->
          {"failed", %{"class" => "permission_error", "message" => "Your account is suspended."}}

        :limited ->
          {"failed",
           %{
             "class" => "usage_limit",
             "message" => "Subscription quota exhausted.",
             "resetAt" => "2999-01-01T00:00:00Z"
           }}

        :class ->
          {"failed", %{"class" => "transport_error", "message" => "Codex stream ended."}}

        :words ->
          {"failed", "API Error: The socket connection was closed unexpectedly."}

        status ->
          {status, nil}
      end

    [%{"id" => run}] =
      for run <- HalC2.StreamState.list(HalC2.Streams.state(tid), "run"),
          HalC2.Orchestration.run_under_way?(run),
          do: run

    :ok = HalC2.Orchestration.TurnWriter.abandon(tid, run, status, failure)
    stop_agent(tid)
  end

  # The fake Codex of a turn ended under it goes too, as its runtime would have it.
  defp stop_agent(tid) do
    for {pid, _} <- Registry.lookup(HalC2.Codex.Registry, tid), do: GenServer.stop(pid)
  end

  # Returns once what follows a turn's end, the plugin's word of it included, is done.
  defp heard do
    {:parent, supervisor} = Process.info(Process.whereis(@server), :parent)
    await_children(HalC2.Streams.Tasks)

    for {:deliveries, tasks, _, _} when is_pid(tasks) <- Supervisor.which_children(supervisor),
        do: await_children(tasks)
  end

  defp await_children(supervisor) do
    for pid <- Task.Supervisor.children(supervisor) do
      ref = Process.monitor(pid)
      receive do: ({:DOWN, ^ref, :process, _, _} -> :ok)
    end
  end

  def save({field, value}),
    do: observe(plugins("saveSettings", %{"id" => @id, "settings" => %{field => value}}))

  def push(key) do
    world = Process.get(:cr_world)
    pr = world.prs[key]
    {repo, number} = @prs[key]
    head = pushed(pr.head)

    git!(fx_dir(), [
      "--git-dir",
      bare(repo),
      "update-ref",
      "refs/pull/#{number}/head",
      sha(key, head)
    ])

    put_world(put_in(world.prs[key], %{pr | head: head, behind: nil}))
    observe(:ok)
  end

  # The same change, rebased onto the other commit of `main`.
  def rebase(key) do
    world = Process.get(:cr_world)
    pr = world.prs[key]
    {repo, number} = @prs[key]
    head = rebased(pr.head)

    git!(fx_dir(), [
      "--git-dir",
      bare(repo),
      "update-ref",
      "refs/pull/#{number}/head",
      sha(key, head)
    ])

    put_world(put_in(world.prs[key], %{pr | head: head, behind: nil}))
    observe(:ok)
  end

  # Plants a checkout no review owns and an empty pull request folder, and one at the
  # path of each run held at its fetch, which owns it before it is made; sweeps; and
  # answers what of them is still there. The planted runs' checkouts go after, as their
  # runs would make them again from nothing.
  def sweep do
    drain()
    store = Path.join(data_dir(), "checkouts")
    reviews = GenServer.call(@server, :reviews)

    running =
      for {_, %{"status" => "running", "threadId" => tid} = r} <- reviews,
          is_binary(tid),
          do: Path.join([store, r["projectId"], "pr-#{r["number"]}", tid])

    planted = Enum.reject(running, &File.exists?/1)
    owned = for {_, %{"checkout" => c}} <- reviews, is_binary(c), File.dir?(c), do: c
    orphan = Path.join([store, "swept-project", "pr-7", "00000000-0000-4000-8000-000000000007"])
    empty = Path.join([store, "swept-project", "pr-8"])

    for dir <- [orphan | planted] do
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "file"), "x")
    end

    File.mkdir_p!(empty)
    :ok = HalC2Plugins.CodeReview.sweep_checkouts()

    swept = %{
      orphan: File.exists?(orphan),
      empty: File.exists?(empty),
      owned: Enum.reject(owned, &File.dir?/1),
      preparing: Enum.reject(running, &File.dir?/1)
    }

    Enum.each(planted, &File.rm_rf!/1)
    observe(swept)
  end

  def toggle_open(key) do
    world = Process.get(:cr_world)
    put_world(update_in(world.prs[key].open, &(not &1)))
    observe(:ok)
  end

  def break(key) do
    world = Process.get(:cr_world)
    pr = world.prs[key]
    {repo, number} = @prs[key]
    ref = "refs/pull/#{number}/head"

    if pr.broken,
      do: git!(fx_dir(), ["--git-dir", bare(repo), "update-ref", ref, sha(key, pr.head)]),
      else: git!(fx_dir(), ["--git-dir", bare(repo), "update-ref", "-d", ref])

    put_world(put_in(world.prs[key], %{pr | broken: not pr.broken, behind: nil}))
    observe(:ok)
  end

  # Every head is on the remote already, so GitHub lists the new one and serves it by its
  # id while the pull ref stays.
  def lag(key) do
    world = Process.get(:cr_world)
    pr = lagged(world.prs[key])
    {repo, number} = @prs[key]

    if pr.behind == nil do
      ref = "refs/pull/#{number}/head"
      git!(fx_dir(), ["--git-dir", bare(repo), "update-ref", ref, sha(key, pr.head)])
    end

    put_world(put_in(world.prs[key], pr))
    observe(:ok)
  end

  def codex(on) do
    HalC2.Settings.update(fn settings ->
      update_in(
        settings,
        [Access.key("providers", %{}), Access.key("codex", %{})],
        &Map.put(&1, "enabled", on)
      )
    end)

    observe(:ok)
  end

  # Gives Codex a key in its instance's environment, as Settings › Providers does, or
  # takes it away. The host tells the plugin of it as well, whenever it gets to it.
  def key(on) do
    put_key(on)

    if Process.whereis(@server),
      do: :ok = apply(@server, :handle_event, [%{"type" => "providers.changed"}, %{}])

    observe(nil)
  end

  defp put_key(on) do
    key = %{"name" => "OPENAI_API_KEY", "value" => "sk-test-openai"}
    codex = %{"driver" => "codex", "environment" => if(on, do: [key], else: [])}

    HalC2.Settings.update(fn settings ->
      instances = Map.put(settings["providerInstances"] || %{}, "codex", codex)
      Map.put(settings, "providerInstances", instances)
    end)
  end

  def gate(:closed) do
    File.write!(fx_path("gate.closed"), "")
    observe(:ok)
  end

  def gate(:open) do
    File.rm(fx_path("gate.closed"))
    observe(:ok)
  end

  def refuse(refusing) do
    put_world(%{Process.get(:cr_world) | refusing: refusing})
    observe(:ok)
  end

  # GitHub calls src/limits.ts too large to diff, and refuses any review with a comment
  # on it at once, held or not (#2588).
  def too_large(on) do
    put_world(%{Process.get(:cr_world) | too_large: on})
    observe(:ok)
  end

  # The login hubot passes to `holder`'s account, which acts in hubot's place.
  def hand_login(holder) do
    put_world(%{Process.get(:cr_world) | holder: holder})
    observe(:ok)
  end

  def hold(true) do
    File.write!(fx_path("fetch.hold"), "")
    observe(:ok)
  end

  def hold(false) do
    File.rm(fx_path("fetch.hold"))
    observe(:ok)
  end

  defp call(method, input) do
    reply(HalC2.Plugins.handle("call", %{"id" => @id, "method" => method, "input" => input}))
  end

  defp plugins(method, input), do: reply(HalC2.Plugins.handle(method, input))

  defp reply({:ok, _}), do: :ok
  defp reply(:ok), do: :ok
  defp reply({:error, _}), do: :error

  defp tid(key, k), do: Enum.at(Process.get(:cr_tids)[key] || [], k - 1)

  # --- observing --------------------------------------------------------------------------

  # Waits for the plugin to settle, then reads what the model checks. `restarts` says
  # whether the step replaces the plugin process (`:restarted`) or keeps it (`:same`).
  defp observe(reply, restarts \\ :same) do
    drain()
    :sys.get_state(HalC2.Plugins)
    take_messages()
    pid = Process.whereis(@server)
    before = Process.get(:cr_pid)

    case restarts do
      :same when pid != before ->
        problem("code-review's process changed: #{inspect(before)} → #{inspect(pid)}")

      :restarted when pid != nil and pid == before ->
        problem("code-review was not restarted")

      _ ->
        :ok
    end

    Process.put(:cr_pid, pid)

    {view, listed} =
      if pid do
        # Settled, no run is closing down, so none is kept for a next run to wait for.
        %{closers: closers} = :sys.get_state(pid)
        if closers != %{}, do: problem("code-review keeps ended closers: #{inspect(closers)}")

        snapshot = GenServer.call(@server, :snapshot)
        if text = snapshot["problem"], do: problem("code-review reports: #{said(text)}")

        # The list every client follows leaves the findings out (#1687); the review a
        # user opens is read whole by the `review` call.
        for r <- snapshot["reviews"],
            field <- ~w(summary comments general validation report trust),
            Map.has_key?(r, field),
            do: problem("#{r["key"]} lists its #{field}")

        opened = Enum.map(snapshot["reviews"], &opened/1)

        # No findings are shown as an agent wrote them, however old the draft they are in.
        for r <- opened,
            text <- [r["summary"] | Enum.map(r["comments"] || [], & &1["body"])],
            is_binary(text) and (text =~ ~r/(?<![\w@])@(?=[\w-])/u or text =~ ~r/!\[|<[A-Za-z]/),
            do: problem("#{r["key"]} shows findings not made safe: #{inspect(text)}")

        published = snapshot |> JSON.encode!() |> JSON.decode!()

        if Process.get(:cr_topic) != published,
          do: problem("the reviews topic is behind: #{inspect(Process.get(:cr_topic))}")

        {Enum.map(opened, &review_view/1), listing(snapshot)}
      else
        {:off, :off}
      end

    %{
      reply: reply,
      view: view,
      threads: threads(),
      listed: listed,
      discarded: Enum.filter(Process.get(:cr_discarded), &thread(&1)["plugin"]["listed"]),
      checkouts: length(checkout_dirs()),
      orphans: orphans(),
      leaked: leaked(),
      unchecked: unchecked(),
      misquoted: misquoted(),
      unstopped: unstopped(view),
      posts: posts(),
      starts: if(pid, do: starts(), else: :off),
      trust: if(pid, do: trusted(), else: :off),
      problems: Process.put(:cr_problems, []) |> Enum.reverse()
    }
  end

  # The first sentence of why sandboxed reviews wait: the rest says what to set up.
  defp said(problem) do
    case String.split(problem, @keyless) do
      [before, _advice] -> before <> @keyless
      _ -> problem
    end
  end

  # The account hubot's login is bound to and what Settings warns of it.
  defp trusted do
    %{accounts: accounts, warnings: warnings} = GenServer.call(@server, :trusted)
    by_id = %{"id-hubot" => :hubot, "id-impostor" => :impostor}

    account =
      case accounts do
        [] -> nil
        [%{"id" => id}] -> by_id[id] || id
        many -> many
      end

    warning =
      case warnings do
        [] -> nil
        [%{"message" => message}] -> if message =~ "names no account", do: :dead, else: :held
        many -> many
      end

    {account, warning}
  end

  # The threads that lost their checkout to a newer run or a discard, or whose review
  # was stopped, and still have a turn running: a review's earlier threads, once it has
  # a checkout of a later one, and the thread of a stopped run.
  defp unstopped(:off), do: []

  defp unstopped(_view) do
    reviews = GenServer.call(@server, :reviews)

    earlier =
      for {key, tids} <- Process.get(:cr_tids),
          %{"checkout" => checkout} when is_binary(checkout) <- [reviews[key]],
          tid <- Enum.take_while(tids, &(&1 != Path.basename(checkout))),
          do: tid

    stopped = for {_, %{"stopped" => true, "threadId" => tid}} <- reviews, do: tid

    for tid <- Enum.uniq(earlier ++ stopped),
        thread(tid) != nil,
        Enum.any?(
          HalC2.StreamState.list(HalC2.Streams.state(tid), "run"),
          &(&1["status"] in ~w(preparing starting running waiting))
        ),
        do: tid
  end

  # A listed review as the page reads it once opened: the `review` call's whole record,
  # at the version the list shows.
  defp opened(%{"key" => key} = listed) do
    {:ok, review} = HalC2Plugins.CodeReview.call("review", %{"key" => key}, %{})
    review = review |> JSON.encode!() |> JSON.decode!()

    if review["version"] != listed["version"],
      do: problem("#{key} opens at #{review["version"]}, listed at #{listed["version"]}")

    review
  end

  defp review_view(r) do
    key = r["key"]

    {key, @statuses[r["status"]], run(key, r["threadId"]), head(r["headSha"]),
     head(r["reviewedSha"]), r["changed"] == true, r["verdict"],
     Enum.map(r["comments"] || [], &(&1["dismissed"] == true)), r["publishError"] != nil,
     get_in(r, ["limited", "until"])}
  end

  # The starts the plugin counts toward the review limits, by repository, each once.
  defp starts do
    # A carried start is kept, but counts toward no limit.
    rows =
      apply(@server, :starts, [])
      |> Enum.uniq_by(& &1["id"])
      |> Enum.reject(&(&1["carried"] == true))

    # When each started, for the time a review held back has room again (`room_at/1`).
    Process.put(:cr_start_rows, rows)
    Enum.frequencies_by(rows, fn %{"repository" => "acme/" <> repo} -> repo end)
  end

  # The run a thread id is: its place among the thread ids seen for the review.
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

  defp head(nil), do: nil
  defp head(sha), do: Map.get(fx().heads, sha, {:unknown, sha})

  # Whether the thread each review shows, where there is one, is listed with the threads.
  defp listing(snapshot) do
    for %{"key" => key, "threadId" => tid} when is_binary(tid) <- snapshot["reviews"],
        thread = thread(tid),
        into: %{},
        do: {key, thread["plugin"]["listed"]}
  end

  # Whether each run seen has its thread.
  defp threads do
    for {key, tids} <- Process.get(:cr_tids), into: %{} do
      {key, Enum.map(tids, &thread?/1)}
    end
  end

  # What the prompts of the reviews begun outside a sandbox since the last step tell of
  # what was said on the lines of their pull request, where that is not the words of all
  # who can write to the repository and of no one else. Nothing changes who can while a
  # run starts, so the world as it is now is the one each began in.
  defp misquoted do
    world = Process.get(:cr_world)
    seen = Process.get(:cr_prompts)

    begun =
      for {key, tids} <- Process.get(:cr_tids),
          tid <- tids,
          tid not in seen,
          thread?(tid),
          do: {key, tid}

    Process.put(:cr_prompts, Enum.map(begun, &elem(&1, 1)) ++ seen)

    # Bound by generators: a `=` that gives false or nil would skip the review.
    for {key, tid} <- begun,
        prompt <- [prompt(tid) || ""],
        {repo, _number} <- [@prs[key]],
        author? <- [world.roles[repo] in @writes],
        member? <- [world.member_roles[repo] in @writes],
        {words, told?} <- [
          {"The author's words.", author?},
          {"The member's reply.", author? and member?},
          {"The member's words.", member?},
          {"The stranger's words.", false}
        ],
        String.contains?(prompt, words) != told?,
        do: {key, words, told?}
  end

  # The message a review's agent was started with.
  defp prompt(tid) do
    HalC2.Streams.state(tid)
    |> HalC2.StreamState.list("message")
    |> Enum.find_value(&(&1["role"] == "user" and &1["text"]))
  end

  defp thread?(tid), do: thread(tid) != nil

  defp thread(tid) do
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(tid))
    HalC2.StreamState.get(state, "thread")[tid]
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

  # The worktrees the clones still list for a checkout no longer on disk: what a
  # checkout's removal left behind, its submodules' repositories among it.
  defp leaked do
    for admin <- Path.wildcard(Path.join([data_dir(), "repos", "**", "*.git", "worktrees", "*"])),
        {:ok, gitdir} <- [File.read(Path.join(admin, "gitdir"))],
        not File.exists?(gitdir |> String.trim() |> Path.dirname()),
        do: admin
  end

  # Saved checkouts made here rather than in a sandbox, without their submodule `lib`
  # checked out.
  defp unchecked do
    case File.read(Path.join(data_dir(), "reviews.json")) do
      {:ok, text} ->
        for {_key, r} <- JSON.decode!(text)["reviews"],
            is_binary(r["checkout"]) and r["sandboxed"] != true,
            File.dir?(r["checkout"]),
            not File.regular?(Path.join(r["checkout"], "lib/README.md")),
            do: r["checkout"]

      _ ->
        []
    end
  end

  defp data_dir, do: Path.join([HalC2.Paths.data_dir(), "plugin-data", @id])

  # Every review posted to the fake GitHub: `{key, head, comments, event, heading, first
  # line}`, the heading (or "" when there is none) and the first line after it, after a
  # verdict posted as a comment.
  defp posts do
    fx_path("calls.jsonl")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
    |> Enum.flat_map(fn call ->
      args = Enum.join(call["args"] || [], " ")

      case Regex.run(~r{--method POST .*repos/acme/(\w+)/pulls/(\d+)/reviews}, args) do
        [_, repo, number] ->
          body = JSON.decode!(call["stdin"])

          {heading, rest} =
            case Regex.run(~r/\A## (.*?)\n\n(.*)/s, body["body"]) do
              [_, heading, rest] -> {heading, rest}
              nil -> {"", body["body"]}
            end

          first =
            rest
            |> String.replace(~r/\A\*\*(Approved|Changes requested)\*\*\n\n/, "")
            |> String.split("\n", parts: 2)
            |> hd()

          [
            {"acme/#{repo}##{number}", head(body["commit_id"]), length(body["comments"] || []),
             body["event"], heading, first}
          ]

        nil ->
          []
      end
    end)
  end

  defp take_messages do
    receive do
      {:hal_c2_plugin_topic, _, @id, "reviews", value} ->
        Process.put(:cr_topic, value)
        take_messages()

      _ ->
        take_messages()
    after
      0 -> :ok
    end
  end

  defp problem(text), do: Process.put(:cr_problems, [text | Process.get(:cr_problems, [])])

  # --- settling -------------------------------------------------------------------------

  # Returns once the plugin has nothing in flight but runs held at the fetch and posts
  # held at GitHub, and has heard from everything that ended. It waits on what it is
  # waiting for, not a clock: only `@hang_ms` with nothing changing makes it give up,
  # naming where each process is.
  defp drain, do: drain(nil, System.monotonic_time(:millisecond), false)

  defp drain(seen, since, settled_once) do
    with pid when is_pid(pid) <- Process.whereis(@server),
         before = watched(pid),
         {:ok, state} <- get_state(pid) do
      kids = kids(pid)
      held = parked(kids)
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
        {Enum.sort(kids), parked(kids), state.polling} == seen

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

  # The look under way: the one process the plugin both links and monitors. A monitor
  # alone will not do: the server's own calls in flight (a file it saves goes through
  # the file server) monitor their callee for as long as they last.
  defp poller(pid) do
    {:links, links} = Process.info(pid, :links)
    {:monitors, monitors} = Process.info(pid, :monitors)
    Enum.find_value(monitors, fn {:process, p} -> p in links and p end)
  end

  # Back on one of `pids` ending (one that already has wakes it at once), or `:stuck`
  # at `until`. A run reaching a hold ends nothing and sends nothing: fake-ssh writes a
  # file, a post waits at the gate, a run backs off from a lock in
  # `:global.random_sleep/1`. So while a hold is set it also looks again every 20 ms,
  # as it does with nothing to wait on: a look that ended between the state read and
  # `kids/1` leaves the server polling until it hears, and nothing to wake on.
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

  defp holding?, do: File.exists?(fx_path("fetch.hold")) or File.exists?(fx_path("gate.closed"))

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

  # Runs held at the fetch, runs waiting behind one on the clone's fetch lock,
  # posts held at GitHub and posts waiting behind those.
  defp parked(kids) do
    held = if File.exists?(fx_path("fetch.hold")), do: markers(), else: []

    if(held != [], do: length(held) + Enum.count(kids, &behind_a_fetch?/1), else: 0) +
      if File.exists?(fx_path("gate.closed")),
        do: length(gated()) + Enum.count(kids, &behind_a_post?/1),
        else: 0
  end

  # Whether a run failed to get its repository's fetch lock and is backing off while
  # another run of the same repository is held in `fake-ssh`.
  defp behind_a_fetch?(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, [{:global, :random_sleep, 1, _} | frames]} ->
        Enum.any?(frames, &match?({HalC2Plugins.CodeReview.Checkout, :prepare_attempt, 8, _}, &1))

      _ ->
        false
    end
  end

  # Whether run `pid` holds its clone's fetch: it waits on its git inside the fetch
  # lock, where a run behind it waits for the lock and has no git yet.
  defp holds_a_fetch?(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, frames} ->
        Enum.any?(frames, &match?({HalC2.Git, _, _, _}, &1)) and
          Enum.any?(frames, &match?({:global, :trans, _, _}, &1))

      _ ->
        false
    end
  end

  # Whether a process failed to get a post's lock and is backing off to try again. Steps
  # settle in turn, so with the gate closed the lock's holder is a post GitHub holds. A
  # run backing off from its repository's clone lock or its claim is not held: the run
  # it waits for finishes without GitHub.
  defp behind_a_post?(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, [{:global, :random_sleep, 1, _} | frames]} ->
        not Enum.any?(frames, &match?({@server, :run, 2, _}, &1))

      _ ->
        false
    end
  end

  # The git pid of each fetch the hold keeps waiting. A run that ended at its fetch
  # took its git with it (`HalC2.Git.stop_children/1`), and left its marker.
  defp markers do
    holds = fx_path("holds")

    for name <- File.ls!(holds),
        name =~ ~r/^\d+$/,
        {:ok, text} <- [File.read(Path.join(holds, name))],
        git = String.trim(text),
        not File.exists?(Path.join(holds, "go-" <> git)),
        running?(git),
        do: git
  end

  # The held fetches of `key`'s pull request: those whose git names its repository and
  # its head.
  defp fetches(key) do
    {repo, number} = @prs[key]

    Enum.filter(markers(), fn git ->
      case File.read("/proc/#{git}/cmdline") do
        {:ok, cmdline} ->
          args = String.split(cmdline, <<0>>)

          Enum.any?(args, &String.ends_with?(&1, "/acme/#{repo}.git")) and
            "+refs/pull/#{number}/head:refs/head" in args

        _ ->
          false
      end
    end)
  end

  defp running?(pid) do
    case File.read("/proc/#{pid}/stat") do
      {:ok, stat} ->
        [_, rest] = String.split(stat, ") ", parts: 2)
        not String.starts_with?(rest, "Z")

      _ ->
        false
    end
  end

  # The fake gh processes GitHub holds a post in.
  defp gated do
    case File.read(fx_path("gate.pids")) do
      {:ok, text} ->
        text
        |> String.split("\n", trim: true)
        |> Enum.uniq()
        |> Enum.filter(&fake_gh?/1)

      _ ->
        []
    end
  end

  defp fake_gh?(pid) do
    with {:ok, stat} <- File.read("/proc/#{pid}/stat"),
         [_, state | _] <-
           stat |> String.split(") ", parts: 2) |> List.last() |> String.split(" "),
         true <- state != "Z",
         {:ok, cmdline} <- File.read("/proc/#{pid}/cmdline") do
      String.contains?(cmdline, fx_dir())
    else
      _ -> false
    end
  end

  # Runs `fun`, which stops the plugin, and checks that the checkouts and posts it had
  # in flight were called off: each held fetch is let go and must finish on its own, and
  # each held post's gh must be gone.
  defp killing(fun) do
    markers = if File.exists?(fx_path("fetch.hold")), do: markers(), else: []
    pythons = if File.exists?(fx_path("gate.closed")), do: gated(), else: []
    result = fun.()

    for git <- markers do
      File.write!(fx_path("holds/go-" <> git), "")
      if not gone?(git), do: problem("the fetch in git #{git} never finished")
    end

    for py <- pythons,
        not gone?(py),
        do: problem("the post in gh #{py} outlived code-review stopping")

    result
  end

  defp gone?(pid) do
    match?(
      {_, 0},
      System.cmd("timeout", ["5", "tail", "--pid=#{pid}", "-s", "0.05", "-f", "/dev/null"])
    )
  end

  defp wait_for_file(path) do
    {_, 0} =
      System.cmd("timeout", ["5", "sh", "-c", "until [ -s #{sh(path)} ]; do sleep 0.05; done"])
  end

  # Back once the process replacing `old` publishes, as it does on starting. The
  # supervisor hears of the crash a moment after this process does, so asking it
  # straight away can still name `old`.
  defp await_restart(old) do
    receive do
      {:hal_c2_plugin_topic, _, @id, "reviews", value} ->
        Process.put(:cr_topic, value)
        if Process.whereis(@server) in [nil, old], do: await_restart(old)
    after
      10_000 -> problem("code-review was not restarted after a crash")
    end
  end

  # --- one case ----------------------------------------------------------------------------

  defp begin_case do
    home = HalC2.Prop.scratch_home("code-review")
    fx = fx_dir()
    File.write!(fx_path("calls.jsonl"), "")
    File.write!(fx_path("taken.jsonl"), "")

    for name <- ~w(gate.closed fetch.hold list.hold read.hold gate.pids list.pids),
        do: File.rm(fx_path(name))

    File.rm_rf!(fx_path("holds"))
    File.mkdir_p!(fx_path("holds"))
    codex_gate = Path.join(home, "codex-gate")
    File.mkdir_p!(codex_gate)
    System.put_env("FAKE_CODEX_GATE", codex_gate)

    for key <- @keys do
      {repo, number} = @prs[key]
      git!(fx, ["--git-dir", bare(repo), "update-ref", "refs/pull/#{number}/head", sha(key, 1)])
    end

    roots =
      for repo <- ~w(api web) do
        root = Path.join([home, "roots", repo])
        File.mkdir_p!(Path.dirname(root))
        git!(home, ["clone", "-q", bare(repo), root])
        git!(root, ["remote", "set-url", "origin", "git@github.com:acme/#{repo}.git"])
        {repo, root}
      end

    Process.put(:cr_tids, %{})
    Process.put(:cr_prompts, [])
    Process.put(:cr_discarded, [])
    Process.put(:cr_problems, [])

    put_world(%{
      prs:
        Map.new(
          @keys,
          &{&1,
           %{
             open: true,
             head: 1,
             broken: false,
             behind: nil,
             trusted: true,
             supplied: true,
             edits: 0,
             labeled: false,
             comment: nil
           }}
        ),
      roles: %{"api" => "write", "web" => "write"},
      member_roles: %{"api" => "write", "web" => "write"},
      refusing: false,
      too_large: false,
      holder: :hubot
    })

    HalC2.Prop.start_services([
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

    # OpenShell installed and not running: its sandboxes need a key, and none opens.
    File.mkdir_p!(Path.dirname(HalC2.OpenShell.state_path()))
    File.write!(HalC2.OpenShell.state_path(), ~s({"endpoint": "https://127.0.0.1:1"}))
    put_key(true)

    # Waits for the plugins to load, which compiles them: seconds on a busy machine.
    :sys.get_state(HalC2.Plugins, :infinity)

    for {repo, root} <- roots do
      {:ok, _} =
        HalC2.Projects.mutate(%{
          "type" => "project.create",
          "projectId" => repo,
          "title" => repo,
          "workspaceRoot" => root
        })

      HalC2.Streams.flush_shell(repo)
    end

    :sys.get_state(HalC2.Shell)
    File.mkdir_p!(Path.join(HalC2.Paths.data_dir(), "plugins"))
    File.cp_r!(@package, Path.join([HalC2.Paths.data_dir(), "plugins", @id]))
    {:ok, _} = HalC2.Plugins.handle("rescan", %{})

    {:ok, _} =
      HalC2.Plugins.handle("enable", %{"id" => @id, "acceptPermissions" => permissions()})

    {:ok, _} =
      HalC2.Plugins.handle("saveSettings", %{
        "id" => @id,
        "settings" => %{
          "provider" => "codex",
          "model" => "fake/one",
          "prompt" => @prompt,
          "pollMinutes" => 60,
          "command" => "/review",
          "label" => "agent-review",
          "trustedLogins" => [],
          "repositories" => ["acme/api", "acme/web"],
          "activation" => "selective",
          "publishing" => "draft",
          "concurrency" => 2,
          "reviewNewPushes" => false,
          "readReviewMd" => false,
          "display" => "threads",
          # As `initial_state/0` has them.
          "reviewsPerAuthorPerDay" => 3,
          "reviewsPerRepositoryPerDay" => 2,
          # "sandbox" stays unset: the reviews the model sandboxes are OpenShell's, whose
          # key they wait for.
          "reviewTrustedOnThisMachine" => true
        }
      })

    {:ok, last} = HalC2.Plugins.subscribe_topic(self(), @id, "reviews")
    Process.put(:cr_topic, last)
    HalC2.PullRequests.invalidate(%{})
    # The look the plugin started with is over, and one sees the repositories saved.
    drain()
    {:ok, _} = HalC2.Plugins.handle("call", %{"id" => @id, "method" => "refresh", "input" => %{}})
    drain()
    :sys.get_state(HalC2.Plugins)
    take_messages()
    Process.put(:cr_pid, Process.whereis(@server))
  end

  defp end_case do
    for name <- ~w(gate.closed fetch.hold list.hold read.hold), do: File.rm(fx_path(name))
    HalC2.Prop.stop_services()
    # The fake Codex turns still open end, and their processes with them.
    File.write(Path.join(System.get_env("FAKE_CODEX_GATE"), "answer"), "")
    take_messages()
  end

  defp permissions do
    {:ok, %{"plugins" => plugins}} = HalC2.Plugins.handle("list", %{})
    Enum.find(plugins, &(&1["id"] == @id))["permissions"] |> Enum.map(& &1["id"])
  end

  # --- the fake GitHub -------------------------------------------------------------------

  defp put_world(world) do
    Process.put(:cr_world, world)
    fx = fx_dir()

    gate =
      "echo $PPID >> #{sh(fx <> "/gate.pids")}; while [ -e #{sh(fx <> "/gate.closed")} ] && [ -d #{sh(fx)} ]; do sleep 0.05; done"

    hold =
      "echo $PPID >> #{sh(fx <> "/list.pids")}; while [ -e #{sh(fx <> "/list.hold")} ] && [ -d #{sh(fx)} ]; do sleep 0.05; done"

    lists =
      for repo <- ~w(api web) do
        %{
          "args" => ["api graphql"],
          "repository" => "acme/#{repo}",
          "run" => hold,
          "pulls" => listing(world, repo)
        }
      end

    refusal = %{
      "args" => ["--method POST", "pulls/"],
      "run" => gate,
      "exit" => 1,
      "stderr" => "gh: Unprocessable Entity\nCan not approve your own pull request (HTTP 422)\n",
      "stdout" => %{
        "message" => "Unprocessable Entity",
        "errors" => ["Can not approve your own pull request"]
      }
    }

    too_large = %{
      "args" => ["--method POST", "pulls/"],
      "stdin" => [~s("path":"src/limits.ts")],
      "exit" => 1,
      "stderr" =>
        "gh: Unprocessable Entity: Diff entry src/limits.ts diff is too large (HTTP 422)\n"
    }

    # The reviews of each pull request GitHub took, read before a post.
    taken = fx_path("taken.jsonl")

    activity =
      for {_key, {repo, number}} <- @prs do
        %{
          "args" => ["pr view #{number} ", "github.com/acme/#{repo}", "author,comments,reviews"],
          "stdout" => %{"author" => %{"login" => "octocat"}, "comments" => [], "commits" => []},
          "reviews" => %{
            "path" => taken,
            "match" => "acme/#{repo}/pulls/#{number}/reviews",
            "login" => "monalisa"
          }
        }
      end

    # The account a login binds to, read when it is trusted: hubot is the one the
    # settings name. First, as `api user` matches their calls too.
    accounts =
      for {login, type} <- [{"octocat", "User"}, {"monalisa", "User"}] do
        %{
          "args" => ["users/#{login}"],
          "stdout" => %{"login" => login, "node_id" => "id-#{login}", "type" => type}
        }
      end

    # hubot's login names whoever holds it; nobody's is not found, under either spelling.
    accounts =
      [
        case world.holder do
          :nobody ->
            %{"args" => ["users/hubot"], "exit" => 1, "stderr" => "gh: Not Found (HTTP 404)\n"}

          _ ->
            %{"args" => ["users/hubot"], "stdout" => user(hubot(world))}
        end
      ] ++ accounts

    rules =
      accounts ++
        [%{"args" => ["api user"], "stdout" => %{"id" => 7, "login" => "monalisa"}}] ++
        lists ++
        details(world) ++
        trust(world) ++
        roles(world.roles, "octocat") ++
        roles(world.member_roles, "ada") ++
        activity ++
        said() ++
        [permissions_rule()] ++
        if(world.too_large, do: [too_large], else: []) ++
        if(world.refusing, do: [refusal], else: []) ++
        [
          %{
            "args" => ["--method POST", "pulls/"],
            "run" => gate,
            "stdout" => "{}",
            "record" => taken
          }
        ]

    path = fx_path("rules.json")
    File.write!(path <> ".tmp", JSON.encode!(rules))
    File.rename!(path <> ".tmp", path)
  end

  defp listing(world, repo) do
    for key <- @keys,
        {^repo, _} <- [@prs[key]],
        world.prs[key].open,
        do: pr_entry(world, key)
  end

  defp pr_entry(world, key) do
    {repo, number} = @prs[key]

    %{
      "number" => number,
      "title" => "Pull request #{number}",
      "url" => "https://github.com/acme/#{repo}/pull/#{number}",
      "author" => %{"login" => "octocat"},
      "headRefName" => "feature/#{number}",
      "baseRefName" => "main",
      "state" => "OPEN",
      "isDraft" => false,
      "createdAt" => "2026-09-01T00:00:00Z",
      "updatedAt" => updated(world, key),
      "reviewRequests" => [],
      "latestReviews" => [],
      "labels" =>
        if(world.prs[key].labeled,
          do: [%{"name" => "agent-review"}, %{"name" => "ship-it"}],
          else: []
        ),
      "statusCheckRollup" => [],
      "headRefOid" => sha(key, world.prs[key].head),
      "additions" => 5,
      "deletions" => 0
    }
  end

  # One pull request as asking for its review reads it, closed ones too.
  # When the pull request last changed: a change of who its author is to the repository
  # counts, so the plugin reads who stands behind it again.
  defp updated(world, key) do
    seconds = world.prs[key].edits |> rem(60) |> Integer.to_string() |> String.pad_leading(2, "0")
    String.replace(@updated[key], ":00Z", ":#{seconds}Z")
  end

  # An account as GitHub names it in a trust read: its kind, login and immutable id.
  defp account(type, login), do: %{"__typename" => type, "login" => login, "id" => "id-#{login}"}

  # Who acts as hubot, a user: the impostor while it holds the login, else hubot, as hubot-old
  # while nobody holds hubot.
  defp hubot(%{holder: :hubot}), do: account("User", "hubot")
  defp hubot(%{holder: :impostor}), do: %{account("User", "hubot") | "id" => "id-impostor"}
  defp hubot(%{holder: :nobody}), do: %{account("User", "hubot-old") | "id" => "id-hubot"}

  # `account` as GitHub's users endpoint gives it.
  defp user(account),
    do: %{
      "login" => account["login"],
      "node_id" => account["id"],
      "type" => account["__typename"]
    }

  # The merge-base of `head` with its repository's main, as the fixture's bare clone
  # computes it, memoised: the trust read's compare and the checkout must agree.
  defp merge_base(repo, head) do
    key = {:merge_base, repo, head}

    Process.get(key) ||
      git!(bare(repo), ["merge-base", "main", head])
      |> tap(&Process.put(key, &1))
  end

  # Who stands behind each pull request: octocat, a member while trusted, who also
  # supplied its commits unless a stranger did (`supply/1`). Each trust read compares the base with the head too.
  defp trust(world) do
    Enum.flat_map(@keys, fn key ->
      {repo, number} = @prs[key]
      head = sha(key, world.prs[key].head)
      author = account("User", "octocat")
      stranger = account("User", "stranger")
      supplied = world.prs[key].supplied
      # Who supplied its commits, as GitHub shows it, varies with each edit: signed by
      # its supplier; or unsigned, or signed by GitHub for an account it links to no
      # committer (as for a bot, #2207), and on a branch only its writers can push to or,
      # on some edits, on the author's fork (the author's, `guessed?/1`), or on the
      # stranger's fork (the stranger's).
      shape = Enum.at([:signed, :unsigned, :github], rem(world.prs[key].edits, 3))
      unsigned = shape != :signed
      fork = if unsigned and not supplied, do: stranger, else: guessed?(world.prs[key]) && author

      [
        %{
          "args" => ["compare/", "...#{head}"],
          "stdout" => %{"merge_base_commit" => %{"sha" => merge_base(repo, head)}}
        },
        %{
          "args" => ["api graphql"],
          "stdin" => ["PullRequestTrust", ~s("name":"#{repo}"), ~s("number":#{number},)],
          "stdout" => %{
            "data" => %{
              "viewer" => %{"login" => "monalisa", "id" => "id-monalisa"},
              "repository" => %{
                "pullRequest" => %{
                  "author" => author,
                  "authorAssociation" => if(world.prs[key].trusted, do: "MEMBER", else: "NONE"),
                  "isCrossRepository" => fork != false,
                  "headRefOid" => head,
                  "baseRefName" => "main",
                  "baseRef" => %{"target" => %{"oid" => git_main(repo)}},
                  "headRepositoryOwner" => fork || account("Organization", "acme"),
                  "commits" => %{
                    "pageInfo" => %{"hasNextPage" => false},
                    "nodes" => [
                      case shape do
                        # No signature: its email links it to the author, which says
                        # nothing; whoever can push the head supplied it.
                        :unsigned ->
                          %{
                            "commit" => %{
                              "committer" => %{"user" => author},
                              "author" => %{"user" => author},
                              "signature" => nil
                            }
                          }

                        # Signed by GitHub, committed by no linked account or, on some
                        # edits, by GitHub's own: the author it names says nothing either.
                        :github ->
                          own =
                            if rem(world.prs[key].edits, 2) == 1,
                              do: account("User", "web-flow")

                          %{
                            "commit" => %{
                              "committer" => %{"user" => own},
                              "author" => %{"user" => author},
                              "signature" => %{
                                "isValid" => true,
                                "wasSignedByGitHub" => true,
                                "signer" => account("User", "web-flow")
                              }
                            }
                          }

                        :signed ->
                          signer = if supplied, do: author, else: stranger

                          %{
                            "commit" => %{
                              "committer" => %{"user" => signer},
                              "signature" => %{
                                "isValid" => true,
                                "wasSignedByGitHub" => false,
                                "signer" => signer
                              }
                            }
                          }
                      end
                    ]
                  },
                  "comments" => %{"nodes" => comments(world.prs[key].comment, hubot(world))},
                  "timelineItems" => %{
                    "nodes" => [
                      labeled("agent-review", "User", "monalisa"),
                      # ship-it added by monalisa and hubot in the same second: which
                      # came last cannot be told, so it stands on hubot too.
                      labeled("ship-it", "User", "monalisa"),
                      labeled("ship-it", hubot(world))
                    ]
                  }
                }
              }
            }
          }
        }
      ]
    end)
  end

  defp git_main(repo) do
    key = {:main, repo}
    Process.get(key) || git!(bare(repo), ["rev-parse", "main"]) |> tap(&Process.put(key, &1))
  end

  defp comments(nil, _hubot), do: []

  defp comments(at, hubot) do
    [
      %{
        "author" => hubot,
        "authorAssociation" => "NONE",
        "body" => "/review",
        "createdAt" => at
      }
    ]
  end

  defp labeled(name, type, login), do: labeled(name, account(type, login))

  defp labeled(name, actor) do
    %{
      "__typename" => "LabeledEvent",
      "createdAt" => "2026-09-01T00:00:00Z",
      "actor" => actor,
      "label" => %{"name" => name}
    }
  end

  defp details(world) do
    fx = fx_dir()

    # While `read.hold` exists a read of a pull request on its own waits, and says so
    # in `read.held`.
    read_hold =
      "if [ -e #{sh(fx <> "/read.hold")} ]; then touch #{sh(fx <> "/read.held")}; " <>
        "while [ -e #{sh(fx <> "/read.hold")} ] && [ -d #{sh(fx)} ]; do sleep 0.05; done; fi"

    for key <- @keys do
      {repo, number} = @prs[key]

      pr =
        Map.merge(pr_entry(world, key), %{
          "state" => if(world.prs[key].open, do: "OPEN", else: "CLOSED"),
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
        "stdin" => ["viewerCanUpdateBranch", ~s("name":"#{repo}"), ~s("number":#{number})],
        "run" => read_hold,
        "stdout" => %{
          "data" => %{"repository" => %{"viewerPermission" => "WRITE", "pullRequest" => pr}}
        }
      }
    end
  end

  # What was said on the lines of every pull request, unresolved.
  defp said do
    threads =
      for {comments, n} <-
            Enum.with_index([
              [
                {"octocat", "MEMBER", "The author's words."},
                {"ada", "MEMBER", "The member's reply."}
              ],
              [{"ada", "MEMBER", "The member's words."}],
              [{"mallory", "NONE", "The stranger's words."}]
            ]) do
        %{
          "id" => "T#{n}",
          "path" => "a.ts",
          "line" => 1,
          "isResolved" => false,
          "comments" => %{
            "totalCount" => length(comments),
            "nodes" =>
              for {login, association, body} <- comments do
                %{
                  "id" => "RC-#{body}",
                  "author" => account("User", login),
                  "authorAssociation" => association,
                  "body" => body,
                  "createdAt" => "2026-09-03T12:00:00Z"
                }
              end
          }
        }
      end

    for {_key, {repo, number}} <- @prs do
      %{
        "args" => ["api graphql"],
        "stdin" => ["reviewThreads(first", ~s("name":"#{repo}"), ~s("number":#{number})],
        "stdout" => %{
          "data" => %{
            "viewer" => %{"login" => "monalisa"},
            "repository" => %{
              "pullRequest" => %{
                "reviewThreads" => %{
                  "pageInfo" => %{"hasNextPage" => false},
                  "nodes" => threads
                },
                "author" => account("User", "octocat")
              }
            }
          }
        }
      }
    end
  end

  # What `login` can do in each repository. GitHub gives a role that only triages as
  # `read`, and by its name in `role_name`; one it will not tell is refused.
  defp roles(roles, login) do
    for {repo, role} <- roles do
      answer =
        if role == "unreadable" do
          %{"exit" => 1, "stderr" => "gh: Must have push access (HTTP 403)\n"}
        else
          %{
            "stdout" => %{
              "permission" => %{"triage" => "read", "maintain" => "write"}[role] || role,
              "role_name" => role,
              "user" => user(account("User", login))
            }
          }
        end

      Map.put(answer, "args", ["repos/acme/#{repo}/collaborators/#{login}/permission"])
    end
  end

  defp permissions_rule do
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
    }
  end

  # The fake remotes: `acme/api` and `acme/web`, each pull request with two head
  # commits that change `src/limits.ts` off the first commit of `main` (1 and 2),
  # and the same two changes rebased onto its second (3 and 4). Both have `acme/lib` as their
  # submodule `lib`, so the two of acme/api share a store of it. Returns `{key, i}` → sha.
  defp remotes(fx) do
    lib_bare = Path.join([fx, "remotes", "acme", "lib.git"])
    File.mkdir_p!(Path.dirname(lib_bare))
    git!(fx, ["init", "-q", "--bare", "-b", "main", lib_bare])
    lib = Path.join(fx, "seed-lib")
    git!(fx, ["init", "-q", "-b", "main", lib])
    File.write!(Path.join(lib, "README.md"), "# lib\n")
    git!(lib, ["add", "README.md"])
    git!(lib, ["commit", "-q", "-m", "Start"])
    git!(lib, ["push", "-q", lib_bare, "main:main"])
    lib_sha = git!(lib, ["rev-parse", "HEAD"])

    for repo <- ~w(api web), reduce: %{} do
      shas ->
        bare = Path.join([fx, "remotes", "acme", "#{repo}.git"])
        File.mkdir_p!(Path.dirname(bare))
        git!(fx, ["init", "-q", "--bare", "-b", "main", bare])
        seed = Path.join(fx, "seed-#{repo}")
        git!(fx, ["init", "-q", "-b", "main", seed])
        File.write!(Path.join(seed, "README.md"), "# #{repo}\n")
        git!(seed, ["add", "README.md"])

        File.write!(
          Path.join(seed, ".gitmodules"),
          "[submodule \"lib\"]\n\tpath = lib\n\turl = https://github.com/acme/lib.git\n"
        )

        git!(seed, ["add", ".gitmodules"])
        git!(seed, ["update-index", "--add", "--cacheinfo", "160000,#{lib_sha},lib"])

        git!(seed, ["commit", "-q", "-m", "Start"])
        start = git!(seed, ["rev-parse", "HEAD"])
        File.write!(Path.join(seed, "NOTES.md"), "Notes.\n")
        git!(seed, ["add", "NOTES.md"])
        git!(seed, ["commit", "-q", "-m", "Notes"])
        git!(seed, ["push", "-q", bare, "main:main"])

        for {key, {^repo, number}} <- @prs, i <- 1..4, reduce: shas do
          shas ->
            git!(seed, ["checkout", "-q", "--detach", if(i <= 2, do: start, else: "main")])
            change = rem(i - 1, 2) + 1
            File.mkdir_p!(Path.join(seed, "src"))

            File.write!(
              Path.join(seed, "src/limits.ts"),
              "export const limit = #{number}#{change};\nexport const name = \"#{repo} #{change}\";\n"
            )

            git!(seed, ["add", "src/limits.ts"])
            git!(seed, ["commit", "-q", "-m", "#{key} at #{i}"])
            sha = git!(seed, ["rev-parse", "HEAD"])
            git!(seed, ["push", "-q", bare, "HEAD:refs/fixtures/#{number}/#{i}"])
            Map.put(shas, {key, i}, sha)
        end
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
        %{dir: dir, shas: shas} = :persistent_term.get({__MODULE__, :fx})
        fx = %{dir: dir, shas: shas, heads: Map.new(shas, fn {{_key, i}, sha} -> {sha, i} end)}
        Process.put(:cr_fx, fx)
        fx

      fx ->
        fx
    end
  end

  defp fx_dir, do: fx().dir
  defp fx_path(name), do: Path.join(fx_dir(), name)
  defp sha(key, i), do: fx().shas[{key, i}]
  defp bare(repo), do: Path.join([fx_dir(), "remotes", "acme", "#{repo}.git"])
end
