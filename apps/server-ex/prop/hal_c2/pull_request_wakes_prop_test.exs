defmodule HalC2.PullRequestWakesPropTest do
  @moduledoc """
  A state machine over one thread and the two pull requests it may link: links and
  unlinks, host snapshots synced onto them, the thread settled, unsettled, archived and
  unarchived, the user's pull-request-wakes setting turned off and on, a run of its own
  working, the thread marked as a delegated task's child, the streams restarting, the
  settings service restarting, and the settings service lost and restored (while it
  is down a check fails closed: no thread is woken and no news is marked heard,
  whatever the switch was last set to, and the setting itself is kept across the
  loss, so restoring it with news pending tells that news — the wakes process
  watching again after it is `WakesSettingsRestartTest`'s, since this model drives
  `check/1` and starts no wakes process, and a switch change mid-sweep is
  `WakesGateTest`'s, since this model checks one thread at a time), with
  `HalC2.PullRequests.Wakes.check/1` asked between any of them. The model keeps what
  the thread was told of each link and checks what the thread is promised:

  - a check wakes it at most once, and only while it is neither settled nor archived
    and has no run working; nothing else wakes it;
  - a thread with a run working is not archived: the MC refuses until it is stopped;
  - a thread whose latest run ended on its provider's usage limit (`limit`) is not woken
    and the news is not marked heard until the reset has passed (`reset`) or another run
    began; a reset the provider did not name counts as ahead;
  - a delegated task's child is never woken: idle after a run, it has nothing left of
    its task, so a check hands its links to its caller, with what it missed;
  - a wake tells what changed since the thread was last told (`news/2`), all of it,
    and never what it already heard, a link's first snapshot, or a restart;
  - a link removed and added back is another link: what a read begun before says is for
    the one that is gone, so the new one stays unread, heard nothing and is not waited
    on, whatever was pushed to the old one, until a read of its own, its baseline;
  - a merged pull request stays merged: a sync answering otherwise is a read that
    started before the merge, which the MC drops, so the model keeps the link as
    it was and nothing of that sync is ever told;
  - a check that finds news on an idle thread that is present wakes it, unless every
    link is done and the thread settles on its own instead — never over a close it is
    subscribed to: that is told first, and the thread settles after (upstream #26395);
  - what a settled or archived thread missed is told once it is back;
  - while the wakes are turned off (`pullRequestWakesEnabled`), no thread is woken and
    the news is not marked heard — a new link's baseline aside, as for a settled
    thread — so turning them back on tells what changed meanwhile, once;
  - while the MC has no automatic actions (`HAL_C2_MC_NO_AUTO_ACTIONS`), the
    same holds whatever the switch says;
  - while the links' host plugin (the bundled `github` package, both links here
    being on GitHub) is turned off, the same holds, news recorded before it went
    off included — so turning it back on tells what changed meanwhile, once;
  - while the settings service is down, the same holds whatever the switch was:
    its off and its on are both kept across the loss, and restoring it with news
    pending tells that news on the next check, once;
  - a review or comment by the signed-in account, the agent's own, is news only when
    no run of the thread was going as it was posted, and never hides one by someone
    else;
  - reviews and comments are news of their own kinds: the newest of each is told once,
    whichever order they land in, and news of one never hides the other's;
  - leaving the merge queue (`rem`, numbered like activity) is news once per removal
    while the pull request is open, and never beside the merge or close that ended it;
  - a head the sync found without checks past the deadline (`no_checks`) is news once
    per head while the pull request is open, heard with the checks, and never told
    as a pass;
  - a head whose checks await approval (`approval`) and one that needs a rebase
    (`rebase`) are news once per head the same way, the first of the checks, the second
    of the conflicts, however often a read in between names neither;
  - a link subscribed to some kinds of news (`notify`) wakes the thread only for those;
    the rest is heard without a wake, and is not told once it subscribes again, while
    news of a kind it is subscribed to stays to be told, a review beside a comment
    included; subscribing to a kind hears what of it was not told yet;
  - comment activity in a snapshot carrying the edit stamp is stamped when it was
    last edited, not when it was posted: a link heard before snapshots carried the
    stamp is re-baselined by its first stamped snapshot, so an edit from before the
    stamp never wakes it, and an edit after it does, even mid-subscription-change.
    Generated syncs carry the stamp or not, and may carry an edit of the newest
    comment instead of a post, so unstamped-to-stamped sequences are exercised;
  - checks that pass wake only a link that asked for it (`notifyPassing`, which goes with
    the checks) or one whose checks were heard failing; one that asked is told once for
    a head, again as more of its checks pass, as the rest finish after it was told of
    the required ones (`all`) or they failed meanwhile, and at once for
    checks that passed before it asked, unless it was told of those;
  - a watch the host kept refusing (the link's `refused`, when the sync ended it) is
    news once per ending to a link subscribed to anything, whatever kinds, after the
    rest, while a link subscribed to nothing hears it untold; that holds for a pull
    request never read (`refuse`, its snapshot still nil) too, whose first snapshot
    after is still a baseline, and a later read the host answers takes nothing back;
  - a merge or a close it is told of (`over`) ends the watch: reviews and comments after
    it are heard untold until the pull request is open again or the agent subscribes
    again, and so is a refusal. One that was so at the link's first snapshot, or as the
    thread settled over it, was not told: the watch goes on;
  - ten wakes in a row that told nothing of a link but comments (`comments`, counted
    from the start again by any other news, and by a subscription) end its watch: the
    tenth says so, and nothing more is told of it until the agent subscribes again. What
    it was subscribed to stays as it was (`ended` is a mark beside it), so a release
    that does not know the mark goes on waking. A child done with its task hands such a
    watch to its caller as it was before it ended, and one its agent ended as ended;
  - an unsubscribe from some kinds (`drop`) leaves the rest, and starts no watch that
    ended again: one that brought only comments keeps the rest for the caller;
    `chatter` lands many comments, a check after each, so that runs that long happen;
  - a check that settles the thread instead of waking it leaves every link's count, and
    what a watch that ended was subscribed to, as they were; `land` merges every link
    and then checks, so that a thread with such a watch settles;
  - after every command, the thread's row waits on exactly the open pull requests whose
    checks run, or that its agent pushed to since the last read of them, while its latest
    run ended well and it would be woken for them (upstream #33214);
  - the user's Stop of such a wait ends it, and every wake, until the thread's next run,
    which is then told what it missed; with nothing to stop it changes nothing.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.PullRequests.{Opened, Wakes}
  alias HalC2.StreamState

  @moduletag timeout: :infinity

  @thread "t"
  @still_running "Owner is still running. Stop it before archiving."
  @limit_message "You've hit your usage limit."
  @numbers [1, 2]
  # Host times are fixed: activity numbered `n` is posted `n` seconds after @base,
  # and a run started or finished at `clock` does so half a second after its newest
  # activity, so whether one was posted during a run is never a tie.
  @base ~U[2030-01-01 00:00:00Z]
  # What a sync can bring that is numbered by when it was posted, none of it at first.
  @posted [:review, :comment, :own_review, :own_comment, :rem]
  @none Map.new(@posted, &{&1, 0})
  # An edit of the newest comment of each side, numbered as a post is: what a
  # stamped snapshot times that comment by instead of when it was posted.
  @edits [:comment_edit, :own_comment_edit]
  @timed @posted ++ @edits
  # The wakes in a row with nothing but comments that end a watch.
  @comment_wakes 10
  # An open pull request nothing holds, as a first read may find it.
  @quiet %{
    state: "open",
    checks: nil,
    passed: nil,
    all: :unsaid,
    approval: nil,
    rebase: nil,
    merge: "mergeable",
    head: "h1",
    no_checks: nil
  }

  property "a thread is woken once for each change of a pull request it owns",
    numtests: HalC2.Prop.numtests(300),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = HalC2.Prop.scratch_home("pull-request-wakes")
            HalC2.Prop.put_env(:settings_check_ms, nil)
            HalC2.Prop.put_env(:auto_actions, true)
            HalC2.Prop.put_env(:bundled_plugins, [HalC2.Plugins.Bundled.Codex])
            HalC2.Prop.put_env(:bundled_packages, ["github"])
            HalC2.Prop.put_env(:bundled_packages_dir, Path.expand("../../../../plugins", __DIR__))

            HalC2.Prop.start_services([
              HalC2.Settings,
              HalC2.Plugins,
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              HalC2.Shell,
              HalC2.Orchestration.TurnWatch
            ])

            setup()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model ----------------------------------------------------------------------

  # links: `[{number, %{snapshot, told, notify}}]` in the order they were linked,
  # `snapshot` what the host said last (nil before the first sync), `told` what the
  # thread heard of it (nil before its baseline) and `notify` the kinds of news it is
  # subscribed to (nil for every kind), `passing` whether it asked to hear of checks that
  # pass, and `told.passed` the head and how many checks it was last told pass. A snapshot is %{state, checks, merge, review,
  # comment, own_review, own_comment, rem}, `review` and `comment` numbering the newest
  # trusted one of each kind by someone else, `own_review` and `own_comment` the
  # newest of each by the signed-in account, and `rem` the newest removal from the
  # merge queue (0 for none), and `no_checks` the head the sync found without checks
  # past the deadline (nil for none); `clock` is the newest so far, and `during` the own ones
  # posted while a run was going. `runs` counts the runs started, the last one going
  # while `busy`. `told` keeps the newest review and comment heard apart.
  def initial_state,
    do: %{
      links: [],
      settled: false,
      # Whether the user settled or unsettled the thread by hand since its last message,
      # which keeps it from settling on its own.
      overridden: false,
      archived: false,
      # The user's pull-request-wakes setting, on until turned off, and
      # whether the settings service that holds it is up to say so.
      wakes: true,
      # Whether this MC may act on its own at all (:auto_actions).
      auto: true,
      # The links' host plugin, on until turned off.
      plugin: true,
      settings_up: true,
      delegated: false,
      busy: false,
      runs: 0,
      clock: 0,
      during: MapSet.new(),
      # How the thread's latest run ended (nil before the first, :unknown once a wake may
      # have started one, which has no provider here): :completed, on a usage limit with its
      # reset ahead (:limited) or passed (:failed), and whether the user stopped the
      # thread since it began.
      latest: nil,
      stopped: false,
      # Whether a sync has carried the comment edit stamp yet: snapshots gain
      # it at the upgrade and keep it, as the MC's own reads do.
      upgraded: false
    }

  # Weighted toward what makes news worth checking: a thread with no link links one
  # at once, and once linked, syncs and checks dominate, so a case of ten or so commands
  # often lands several snapshots on a wakeable, linked thread (not settled, archived,
  # delegated or switched off; those toggles stay rare so they do not hide the news).
  def command(state) do
    linked = linked(state)

    frequency(
      [
        {link_weight(linked), {:call, __MODULE__, :link, [oneof(@numbers)]}},
        {check_weight(state), {:call, __MODULE__, :check, []}},
        {1, {:call, __MODULE__, :restart, []}},
        {1, {:call, __MODULE__, :restart_settings, []}},
        {1,
         {:call, __MODULE__, if(state.settings_up, do: :settings_down, else: :settings_up), []}},
        {1, {:call, __MODULE__, if(state.settled, do: :unsettle, else: :settle), []}},
        {1, {:call, __MODULE__, if(state.archived, do: :unarchive, else: :archive), []}},
        {1, {:call, __MODULE__, if(state.wakes, do: :wakes_off, else: :wakes_on), []}},
        {1, {:call, __MODULE__, if(state.auto, do: :auto_off, else: :auto_on), []}},
        {1, {:call, __MODULE__, if(state.plugin, do: :plugin_off, else: :plugin_on), []}},
        {2, run_call(state)},
        {if(push_holds?(state), do: 6, else: 1), {:call, __MODULE__, :push, []}}
      ] ++
        if(waits(state) in [[], :unknown],
          do: [],
          else: [{4, {:call, __MODULE__, :stop, [state.runs, state.clock]}}]
        ) ++
        if(state.busy,
          do: [{2, {:call, __MODULE__, :limit, [state.runs, state.clock, boolean()]}}],
          else: []
        ) ++
        if(state.latest == :limited and not state.busy,
          do: [{4, {:call, __MODULE__, :reset, [state.runs]}}],
          else: []
        ) ++
        if(state.delegated, do: [], else: [{delegate_weight(state), delegate_call()}]) ++
        if(unread(state) == [], do: [], else: [{4, refuse_call(unread(state))}]) ++
        if(told_over(state) == [], do: [], else: [{12, refuse_over_call(state)}]) ++
        case linked do
          [] ->
            []

          linked ->
            [
              {1, {:call, __MODULE__, :unlink, [oneof(linked)]}},
              {3, relink_call(state, linked)},
              {16, sync_call(state, linked)},
              {if(open_beside?(state), do: 6, else: 2), chatter_call(state, linked)},
              {if(ended?(state) and length(linked) > 1, do: 12, else: 1), land_call(state)},
              {3, {:call, __MODULE__, :notify, [oneof(linked), notify(), boolean()]}},
              {if(ended?(state), do: 12, else: 2), drop_call(state, linked)}
            ]
        end
    )
  end

  defp delegate_call, do: {:call, __MODULE__, :delegate, []}

  # The second pull request is what keeps a thread told of the first one's end around.
  defp link_weight([]), do: 12
  defp link_weight([_]), do: 6
  defp link_weight(_linked), do: 1

  # A watch that ended by itself is worth handing over, which a check does.
  defp delegate_weight(state), do: if(ended?(state), do: 16, else: 1)

  defp check_weight(%{links: []}), do: 1
  defp check_weight(state), do: if(state.delegated and ended?(state), do: 40, else: 10)

  defp ended?(state), do: Enum.any?(state.links, fn {_, link} -> link.ended end)

  # Whether a push now is what makes the thread wait.
  defp push_holds?(state),
    do: waits(state) != waits(next_state(state, nil, {:call, __MODULE__, :push, []}))

  defp run_call(%{busy: true} = state),
    do: {:call, __MODULE__, :finish, [state.runs, state.clock]}

  defp run_call(state), do: {:call, __MODULE__, :work, [state.runs + 1, state.clock]}

  # Whether the thread would hear of its two pull requests, both open: one that ends then
  # does not settle it.
  defp open_beside?(state),
    do:
      not state.busy and not away?(state) and
        match?(
          [%{state: "open"}, %{state: "open"}],
          for({_, link} <- state.links, do: link.snapshot)
        )

  # Someone else comments `count` times on a pull request, with a check after each: as
  # many as end a watch, or a few less. It may merge or close with the first of them;
  # nothing else on it changes.
  defp chatter_call(state, linked) do
    let [n, count, ending] <- [
          oneof(linked),
          integer(7, 11),
          frequency([{2, nil}, {1, "merged"}, {1, "closed"}])
        ] do
      unread = @edits |> Map.new(&{&1, 0}) |> Map.merge(@none) |> Map.merge(@quiet)
      snapshot = snapshot_of(state, n) || unread

      snapshot =
        if ending, do: %{snapshot | state: ending, no_checks: nil}, else: snapshot

      {:call, __MODULE__, :chatter, [n, comments(state, snapshot, count)]}
    end
  end

  # Every pull request merges, nothing else on it new, before the next check.
  defp land_call(state) do
    unread = @edits |> Map.new(&{&1, 0}) |> Map.merge(@none) |> Map.merge(@quiet)

    landed =
      for {n, link} <- state.links do
        {n,
         Map.merge(link.snapshot || unread, %{
           state: "merged",
           no_checks: nil,
           stamped: state.upgraded,
           refused: nil,
           read: :after_push
         })}
      end

    {:call, __MODULE__, :land, [landed]}
  end

  # `snapshot` with one more comment each time, numbered from the clock on.
  defp comments(state, snapshot, count) do
    for k <- 1..count,
        do:
          Map.merge(snapshot, %{
            comment: state.clock + k,
            stamped: state.upgraded,
            refused: nil,
            read: :after_push
          })
  end

  # A sync carries the newest review and the newest comment the host has by someone
  # else and by the signed-in account, and the newest removal from the merge queue:
  # at most one of them new, the rest as last time.
  defp sync_call(state, linked) do
    let [
          n,
          s,
          checks,
          passed,
          all,
          held,
          merge,
          head,
          missing,
          stamped,
          posted,
          refused,
          read
        ] <- [
          oneof(linked),
          frequency([{6, "open"}, {1, "merged"}, {1, "closed"}]),
          # No checks often enough that a head long without them is told and then heard.
          frequency([{3, nil}, {1, "pending"}, {1, "failing"}, {1, "passing"}]),
          # How many checks passed, which a host may leave out.
          oneof([nil, 1, 2]),
          # How many passed with the ones the branch does not require: not said, or nil
          # while some of those have not finished.
          oneof([:unsaid, nil, 3]),
          # What holds the head: its workflows' approval or a rebase.
          frequency([{3, []}, {1, [:approval]}, {1, [:rebase]}, {1, [:approval, :rebase]}]),
          oneof(["mergeable", "conflicting", "unknown"]),
          # The head commit, which a push changes; a host may leave it out.
          oneof([nil, "h1", "h2"]),
          # Whether the open head's checks have been missing past the deadline.
          frequency([{1, false}, {3, true}]),
          # An upgrade lands at some sync: before it snapshots are unstamped,
          # from it on they carry the stamp.
          if(state.upgraded, do: oneof([true]), else: frequency([{1, true}, {3, false}])),
          # Mostly someone else's review or comment, so both often land before a check.
          frequency([
            {1, nil},
            {3, :review},
            {3, :comment},
            {1, :own_review},
            {1, :own_comment},
            {1, :rem},
            {2, :comment_edit},
            {1, :own_comment_edit}
          ]),
          # When the sync ended a watch the host kept refusing, mostly never.
          frequency([{6, nil}, {1, "2030-01-02T00:00:00Z"}, {1, "2030-01-03T00:00:00Z"}]),
          # Whether the read began before the pushes so far or well after them.
          oneof([:before_push, :after_push])
        ] do
      previous = snapshot_of(state, n)
      last = previous || @none

      posts =
        Map.new(@posted, fn key ->
          {key, if(posted == key, do: state.clock + 1, else: last[key])}
        end)

      edits =
        Map.new(@edits, fn key ->
          {key, if(posted == key, do: state.clock + 1, else: (previous && previous[key]) || 0)}
        end)

      {:call, __MODULE__, :sync,
       [
         n,
         %{
           state: s,
           checks: checks,
           passed: if(checks == "passing", do: passed),
           all: if(checks == "passing", do: all, else: :unsaid),
           approval: if(:approval in held, do: head),
           rebase: if(:rebase in held, do: head),
           merge: merge,
           head: head,
           no_checks: if(missing and s == "open" and checks == nil, do: head),
           stamped: stamped,
           refused: refused,
           read: read
         }
         |> Map.merge(posts)
         |> Map.merge(edits)
       ]}
    end
  end

  # A sync as any other, of a read that was out as its link was removed and added back.
  defp relink_call(state, linked) do
    let {:call, module, :sync, args} <- sync_call(state, linked) do
      {:call, module, :relink_late, args}
    end
  end

  # The sync ending the watch of a pull request the host refused from its first read.
  defp refuse_call(unread),
    do:
      {:call, __MODULE__, :refuse,
       [oneof(unread), oneof(["2030-01-02T00:00:00Z", "2030-01-03T00:00:00Z"])]}

  defp unread(state), do: for({n, %{snapshot: nil}} <- state.links, do: n)

  # The sync ending the watch of a pull request the thread was told has merged or closed,
  # while another keeps the thread from settling.
  defp refuse_over_call(state) do
    let [{n, snapshot}, at] <- [
          oneof(told_over(state)),
          oneof(["2030-01-02T00:00:00Z", "2030-01-03T00:00:00Z"])
        ] do
      snapshot = Map.merge(snapshot, %{refused: at, read: :after_push})
      {:call, __MODULE__, :sync, [n, %{snapshot | stamped: state.upgraded}]}
    end
  end

  # An unsubscribe, mostly of a watch that ended for bringing only comments.
  defp drop_call(state, linked) do
    paused = for {n, %{ended: true}} <- state.links, do: n

    let [n, events] <- [oneof(if(paused == [], do: linked, else: paused)), notify()],
        do: {:call, __MODULE__, :drop, [n, events]}
  end

  defp told_over(state) do
    if away?(state) or not Enum.any?(state.links, &match?({_, %{snapshot: %{state: "open"}}}, &1)),
      do: [],
      else:
        for(
          {n, %{told: %{state: _}, refused: nil} = link} <- state.links,
          over?(link),
          do: {n, link.snapshot}
        )
  end

  # Every kind of news, or a subset of them in their order.
  defp notify do
    events = Wakes.events()

    frequency([
      {1, nil},
      {3,
       let picks <- vector(length(events), boolean()) do
         for {event, true} <- Enum.zip(events, picks), do: event
       end}
    ])
  end

  defp linked(state), do: Enum.map(state.links, &elem(&1, 0))

  defp snapshot_of(state, n) do
    case List.keyfind(state.links, n, 0) do
      {_, link} -> link.snapshot
      nil -> nil
    end
  end

  def precondition(state, {:call, _, :unlink, [n]}), do: n in linked(state)
  def precondition(state, {:call, _, :refuse, [n, _]}), do: n in unread(state)
  def precondition(state, {:call, _, :notify, [n, _, _]}), do: n in linked(state)
  def precondition(state, {:call, _, :drop, [n, _]}), do: n in linked(state)

  # A sync is of a link that is there, and its activity is never older than the last,
  # with at most one of them new.
  def precondition(state, {:call, _, :sync, [n, snapshot]}) do
    previous = snapshot_of(state, n)
    last = fn key -> (previous && previous[key]) || 0 end
    new = state.clock + 1

    n in linked(state) and snapshot.no_checks in [nil, snapshot.head] and
      Enum.all?(@timed, &(snapshot[&1] in [new, last.(&1)])) and
      Enum.count(@timed, &(snapshot[&1] == new)) <= 1
  end

  def precondition(state, {:call, module, :chatter, [n, snapshots]}) do
    n in linked(state) and
      Enum.reduce_while(snapshots, state, fn snapshot, state ->
        if precondition(state, {:call, module, :sync, [n, snapshot]}),
          do: {:cont, next_state(state, nil, {:call, module, :sync, [n, snapshot]})},
          else: {:halt, false}
      end) != false
  end

  def precondition(state, {:call, module, :land, [landed]}),
    do:
      Enum.map(landed, &elem(&1, 0)) == linked(state) and
        Enum.all?(landed, fn {n, snapshot} ->
          precondition(state, {:call, module, :sync, [n, snapshot]})
        end)

  def precondition(state, {:call, module, :relink_late, args}),
    do: precondition(state, {:call, module, :sync, args})

  # The MC refuses to settle a thread with work running, and to settle or unsettle an
  # archived one.
  def precondition(state, {:call, _, :settle, []}),
    do: not state.settled and not state.busy and not state.archived

  # The switch is the settings document's: while the service is down it
  # cannot be turned, and a restart is of a service that is up.
  def precondition(state, {:call, _, :wakes_off, []}), do: state.wakes and state.settings_up
  def precondition(state, {:call, _, :wakes_on, []}), do: not state.wakes and state.settings_up
  def precondition(state, {:call, _, :auto_off, []}), do: state.auto
  def precondition(state, {:call, _, :auto_on, []}), do: not state.auto
  # The plugin's switch is written through the settings too, so while the
  # service is down it cannot be turned either.
  def precondition(state, {:call, _, :plugin_off, []}), do: state.plugin and state.settings_up
  def precondition(state, {:call, _, :plugin_on, []}), do: not state.plugin and state.settings_up
  def precondition(state, {:call, _, :restart_settings, []}), do: state.settings_up
  def precondition(state, {:call, _, :settings_down, []}), do: state.settings_up
  def precondition(state, {:call, _, :settings_up, []}), do: not state.settings_up
  def precondition(state, {:call, _, :unsettle, []}), do: state.settled and not state.archived
  def precondition(state, {:call, _, :archive, []}), do: not state.archived
  def precondition(state, {:call, _, :unarchive, []}), do: state.archived

  def precondition(state, {:call, _, :work, [k, clock]}),
    do: not state.busy and k == state.runs + 1 and clock == state.clock

  def precondition(state, {:call, _, :finish, [k, clock]}),
    do: state.busy and k == state.runs and clock == state.clock

  def precondition(state, {:call, _, :limit, [k, clock, _named?]}),
    do: precondition(state, {:call, __MODULE__, :finish, [k, clock]})

  def precondition(state, {:call, _, :reset, [k]}),
    do: not state.busy and state.latest == :limited and k == state.runs

  # The Stop of a wait: a run going has no provider here to stop.
  def precondition(state, {:call, _, :stop, [k, clock]}),
    do: not state.busy and state.latest == :completed and k == state.runs and clock == state.clock

  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :link, [n]}) do
    if n in linked(state),
      do: state,
      else: %{
        state
        | links: state.links ++ [{n, new_link()}]
      }
  end

  # Which of the open pull requests the agent pushed to is not known: any may be.
  def next_state(state, _result, {:call, _, :push, []}) do
    links =
      for {n, link} <- state.links,
          do: {n, %{link | pushed: link.pushed or match?(%{state: "open"}, link.snapshot)}}

    %{state | links: links}
  end

  def next_state(state, _result, {:call, _, :stop, _}),
    do: %{state | stopped: state.stopped or waits(state) not in [[], :unknown]}

  def next_state(state, _result, {:call, _, :notify, [n, notify, passing?]}) do
    links =
      Enum.map(state.links, fn
        {^n, link} ->
          asked = %{link | passing: passing? and "checks" in events(notify)}
          {n, resubscribe(state, asked, notify)}

        other ->
          other
      end)

    %{state | links: links}
  end

  def next_state(state, _result, {:call, _, :drop, [n, events]}) do
    links =
      Enum.map(state.links, fn
        {^n, link} -> {n, drop_from(link, events(link.notify) -- events(events))}
        other -> other
      end)

    %{state | links: links}
  end

  def next_state(state, _result, {:call, _, :unlink, [n]}),
    do: %{state | links: List.keydelete(state.links, n, 0)}

  def next_state(state, _result, {:call, _, :relink_late, [n, _snapshot]}),
    do: %{state | links: List.keydelete(state.links, n, 0) ++ [{n, new_link()}]}

  # A merged pull request stays merged: a sync answering otherwise is a read that
  # started before the merge, which the MC drops (`HalC2.Orchestration.dispatch/1`
  # for `thread.pull-request-link.sync`), so the model keeps the link, the clock and
  # the run's own posts as they were. Such syncs are still generated: stale reads
  # happen, and the drop is what the thread is promised.
  def next_state(state, _result, {:call, _, :sync, [n, snapshot]}) do
    case List.keyfind(state.links, n, 0) do
      {_, %{snapshot: %{state: "merged"}}} when snapshot.state != "merged" -> state
      _ -> synced(state, n, snapshot)
    end
  end

  def next_state(state, _result, {:call, _, :chatter, [n, snapshots]}) do
    Enum.reduce(snapshots, state, fn snapshot, state ->
      state
      |> next_state(nil, {:call, __MODULE__, :sync, [n, snapshot]})
      |> next_state(nil, {:call, __MODULE__, :check, []})
    end)
  end

  def next_state(state, _result, {:call, _, :land, [landed]}),
    do: state |> landed(landed) |> next_state(nil, {:call, __MODULE__, :check, []})

  def next_state(state, _result, {:call, _, :refuse, [n, at]}) do
    links =
      Enum.map(state.links, fn
        {^n, link} -> {n, %{link | refused: at}}
        other -> other
      end)

    %{state | links: links}
  end

  def next_state(state, _result, {:call, _, :wakes_off, []}), do: %{state | wakes: false}
  def next_state(state, _result, {:call, _, :wakes_on, []}), do: %{state | wakes: true}
  def next_state(state, _result, {:call, _, :auto_off, []}), do: %{state | auto: false}
  def next_state(state, _result, {:call, _, :auto_on, []}), do: %{state | auto: true}
  def next_state(state, _result, {:call, _, :plugin_off, []}), do: %{state | plugin: false}
  def next_state(state, _result, {:call, _, :plugin_on, []}), do: %{state | plugin: true}

  def next_state(state, _result, {:call, _, :settle, []}),
    do: %{state | settled: true, overridden: true}

  def next_state(state, _result, {:call, _, :unsettle, []}),
    do: %{state | settled: false, overridden: true}

  # A thread whose run is working is not archived: the user stops it first.
  def next_state(state, _result, {:call, _, :archive, []}),
    do: %{state | archived: not state.busy}

  def next_state(state, _result, {:call, _, :delegate, []}), do: %{state | delegated: true}
  def next_state(state, _result, {:call, _, :unarchive, []}), do: %{state | archived: false}

  def next_state(state, _result, {:call, _, :work, [k, _]}),
    do: %{state | busy: true, runs: k, stopped: false}

  def next_state(state, _result, {:call, _, :finish, _}),
    do: %{state | busy: false, latest: :completed}

  def next_state(state, _result, {:call, _, :limit, _}),
    do: %{state | busy: false, latest: :limited}

  def next_state(state, _result, {:call, _, :reset, _}), do: %{state | latest: :failed}
  def next_state(state, _result, {:call, _, :restart, []}), do: state
  def next_state(state, _result, {:call, _, :restart_settings, []}), do: state

  # The switch itself is kept while its service cannot say so.
  def next_state(state, _result, {:call, _, :settings_down, []}),
    do: %{state | settings_up: false}

  def next_state(state, _result, {:call, _, :settings_up, []}), do: %{state | settings_up: true}

  # Woken, or yielding to settlement, the thread has heard the news either way.
  # A child done with its task has handed every link over.
  def next_state(state, _result, {:call, _, :check, []}) do
    if handed_over?(state) do
      %{state | links: []}
    else
      %{
        state
        | links: Enum.map(state.links, fn {n, link} -> {n, heard(state, link)} end),
          latest: if(wakes?(state), do: :unknown, else: state.latest),
          overridden: state.overridden and not wakes?(state)
      }
    end
  end

  defp drop_from(link, left) do
    link = %{link | notify: left, passing: link.passing and "checks" in left}
    if link.ended and left != [], do: link, else: %{link | comments: 0, ended: false}
  end

  defp landed(state, landed) do
    Enum.reduce(landed, state, fn {n, snapshot}, state ->
      next_state(state, nil, {:call, __MODULE__, :sync, [n, snapshot]})
    end)
  end

  # A link once heard, its wakes with only comments counted. One whose thread settles
  # instead of being woken had no wake to count, and was not told of the end it settled
  # over: no watch ends untold.
  defp heard(state, link) do
    told = if state.busy or away?(state), do: [], else: link_news(state, link)
    link = hear(state, link)
    link = %{link | over: if(link.over == (link.told || %{})[:state], do: link.over)}

    cond do
      told == [] or settles?(state) -> link
      :merged in told or :closed in told -> %{link | comments: 0, over: link.snapshot.state}
      :only_comments in told -> %{link | comments: 0, ended: true}
      only_comments?(told) -> %{link | comments: link.comments + 1}
      true -> %{link | comments: 0}
    end
  end

  defp only_comments?(news), do: Enum.all?(news, &(&1 == {:activity, :comment}))

  defp new_link,
    do: %{
      snapshot: nil,
      told: nil,
      notify: nil,
      passing: false,
      refused: nil,
      pushed: false,
      comments: 0,
      # Whether its watch ended for bringing only comments, and the merge or close the
      # thread was told of, while the pull request stays so.
      ended: false,
      over: nil
    }

  # The pull requests the thread's row waits on, in link order.
  defp waits(%{latest: :unknown, busy: false}), do: :unknown

  defp waits(state) do
    if state.latest != :completed or state.busy or state.settled or state.archived or
         state.stopped or
         state.delegated or not state.auto or (state.settings_up and not state.wakes),
       do: [],
       else: for({n, link} <- state.links, awaited?(link), do: n)
  end

  defp awaited?(%{snapshot: %{state: "open"} = snapshot, refused: nil} = link),
    do:
      "checks" in hears(link) and
        (snapshot.checks == "pending" or (link.pushed and snapshot.checks != nil))

  defp awaited?(_link), do: false

  # Whether a check wakes the thread: it has something to tell, and the thread does not
  # settle on its own instead (`settles?/1`).
  defp wakes?(state),
    do: not state.busy and not away?(state) and pending(state) != [] and not settles?(state)

  # A sync the MC keeps: the link shows it, the clock moves past its activity, and
  # its own posts while a run is going are the agent's own.
  defp synced(state, n, snapshot) do
    links =
      Enum.map(state.links, fn
        {^n, link} ->
          {n,
           %{
             link
             | snapshot: Map.drop(snapshot, [:refused, :read]),
               refused: snapshot.refused,
               pushed: link.pushed and snapshot.read == :before_push
           }}

        other ->
          other
      end)

    own_new =
      for at <- [effective(snapshot, :own_review), effective(snapshot, :own_comment)],
          at > state.clock,
          do: at

    %{
      state
      | links: links,
        upgraded: state.upgraded or snapshot.stamped,
        clock: Enum.max([state.clock | Enum.map(@timed, &snapshot[&1])]),
        during:
          if(state.busy, do: MapSet.union(state.during, MapSet.new(own_new)), else: state.during)
    }
  end

  # Subscribing to a kind hears what of it is not told yet: it arrived while the link
  # was muted. News of a kind already subscribed to stays to be told, and a change that
  # subscribes to no new kind hears nothing.
  defp resubscribe(state, link, notify) do
    enabled = events(notify) -- hears(link)
    link = %{link | comments: 0, ended: false, over: nil}

    if enabled != [] and is_map_key(link.told || %{}, :state),
      do: hear_enabled(state, link, notify, enabled),
      else: %{link | notify: notify}
  end

  defp hear_enabled(state, %{told: told, snapshot: snapshot} = link, notify, enabled) do
    # A link that asks for checks that pass is told of those of now.
    {heard, pending} =
      state
      |> news(link)
      |> Enum.split_with(&(event(&1) in enabled and &1 != :checks_passed))

    kept =
      pending
      |> Enum.flat_map(&fields/1)
      |> Map.new(&{&1, told[&1]})

    told = told |> advance(snapshot, heard) |> Map.merge(kept)

    # The restored comment time is the baselined one: the stamp it came with
    # did not baseline it.
    told =
      if Map.has_key?(kept, :comment),
        do: %{told | stamped: link.told.stamped},
        else: told

    %{link | told: told, notify: notify}
  end

  # A comment's time in a snapshot: under the edit stamp, when it was last
  # edited; before it, when it was posted. Reviews are never restamped.
  defp effective(snapshot, :comment),
    do:
      if(snapshot.stamped,
        do: max(snapshot.comment, snapshot.comment_edit),
        else: snapshot.comment
      )

  defp effective(snapshot, :own_comment),
    do:
      if(snapshot.stamped,
        do: max(snapshot.own_comment, snapshot.own_comment_edit),
        else: snapshot.own_comment
      )

  defp effective(snapshot, kind), do: snapshot[kind]

  # The news a check can tell of: a link heard before comment edits were
  # stamped, read against its first stamped snapshot, is re-baselined for
  # comments by that read, so an edit from before the stamp is no news.
  defp told_news(state, %{told: told, snapshot: snapshot} = link) do
    news =
      if over?(link),
        do: Enum.reject(news(state, link), &match?({:activity, _}, &1)),
        else: news(state, link)

    if told.stamped or not snapshot.stamped,
      do: news,
      else: Enum.reject(news, &(&1 == {:activity, :comment}))
  end

  # Its thread was told of the merge or close it still shows.
  defp over?(link), do: link.over == link.snapshot.state

  # What it is woken for: nothing once its watch ended for bringing only comments.
  defp hears(%{ended: true}), do: []
  defp hears(link), do: events(link.notify)

  defp events(nil), do: Wakes.events()
  defp events(notify), do: notify

  # What `told` keeps of each kind of news.
  defp fields(news) when news in [:merged, :closed], do: [:state]

  defp fields(news) when news in [:checks_failing, :checks_passing, :checks_passed, :no_checks],
    do: [:checks, :failed, :no_checks, :passed, :approval]

  defp fields(:awaiting_approval), do: fields(:no_checks)

  defp fields(news) when news in [:conflicting, :needs_rebase],
    do: [:merge, :conflict_head, :rebase]

  defp fields(:left_merge_queue), do: [:rem]
  defp fields({:activity, kind}), do: [kind]

  # A first snapshot is a baseline, over any refusal heard before it was read; away
  # the thread hears nothing more; busy, news it is subscribed to waits and the rest is
  # heard. A refusal is heard after the rest, the same way. A watch that ended for bringing
  # only comments hears nothing more.
  defp hear(_state, %{ended: true} = link), do: link

  defp hear(state, link) do
    case baseline(link) do
      {link, _} when link.snapshot == nil -> hear_refusal(state, link)
      {link, true} -> hear_refusal(state, link)
      {link, false} -> hear_news(state, link)
    end
  end

  defp baseline(%{told: told, snapshot: snapshot} = link) when snapshot != nil do
    if is_map_key(told || %{}, :state),
      do: {link, false},
      else: {%{link | told: advance(baseline_from(told), snapshot, [])}, true}
  end

  defp baseline(link), do: {link, false}

  defp baseline_from(told),
    do:
      Map.merge(
        %{
          failed: false,
          passed: nil,
          review: 0,
          comment: 0,
          rem: 0,
          stamped: false,
          no_checks: nil,
          approval: nil,
          rebase: nil
        },
        Map.take(told || %{}, [:refused])
      )

  # Wakes off hears as a settled thread does: nothing beyond the baseline
  # above. Settings down does the same, whatever the switch was, and so does
  # the links' host plugin being off, and an MC that may not act on its own.
  defp away?(state),
    do:
      state.settled or state.archived or not state.wakes or not state.settings_up or
        not state.plugin or not state.auto or state.stopped or limited?(state) or
        (state.delegated and not state.busy)

  defp limited?(state), do: state.latest == :limited and not state.busy

  defp hear_news(state, link) do
    if away?(state) do
      link
    else
      %{told: told, snapshot: snapshot} = link
      news = told_news(state, link)

      case subscribed(link, news) do
        [] ->
          hear_refusal(state, %{link | told: advance(told, snapshot, news)})

        _ when state.busy ->
          link

        woken_for ->
          heard = told |> advance(snapshot, news) |> told_passed(snapshot, woken_for)
          hear_refusal(state, %{link | told: heard})
      end
    end
  end

  defp hear_refusal(state, link) do
    if refused?(link) and not away?(state) and (refused(link) == [] or not state.busy),
      do: %{link | told: Map.put(link.told || %{}, :refused, link.refused)},
      else: link
  end

  defp advance(told, snapshot, news) do
    checks = snapshot.checks || told[:checks]

    failed =
      cond do
        :checks_failing in news -> true
        checks == "passing" -> false
        true -> told.failed
      end

    merge = if(snapshot.merge == "unknown", do: told[:merge], else: snapshot.merge)

    # The head a heard conflict was on, while it is heard as conflicting.
    conflict_head =
      cond do
        merge != "conflicting" -> nil
        snapshot.merge == "conflicting" and snapshot.head != nil -> snapshot.head
        true -> told[:conflict_head]
      end

    %{
      state: snapshot.state,
      checks: checks,
      merge: merge,
      conflict_head: conflict_head,
      failed: failed,
      passed: told.passed,
      review: Enum.max([told.review, snapshot.review, snapshot.own_review]),
      comment:
        Enum.max([
          told.comment,
          effective(snapshot, :comment),
          effective(snapshot, :own_comment)
        ]),
      rem: Enum.max([told.rem, snapshot.rem]),
      no_checks: snapshot.no_checks || told.no_checks,
      approval: snapshot.approval || told.approval,
      rebase: snapshot.rebase || told.rebase,
      stamped: told.stamped or snapshot.stamped,
      refused: told[:refused]
    }
  end

  # The checks the thread is told pass, not ones it heard of while muted.
  defp told_passed(told, snapshot, news) do
    if :checks_passing in news or :checks_passed in news,
      do: %{
        told
        | passed: {snapshot.head || passed_head(told), snapshot.passed || 0, snapshot.all == nil}
      },
      else: told
  end

  defp passed_head(%{passed: {head, _, _}}), do: head
  defp passed_head(_told), do: nil

  # A watch the host refused is told once per ending, to a link subscribed to anything
  # whose pull request it is not told has ended, now or before.
  defp refused(link),
    do:
      if(refused?(link) and hears(link) != [] and not end_told?(link),
        do: [:refused],
        else: []
      )

  defp end_told?(%{snapshot: %{state: now}, told: %{state: before}} = link),
    do: over?(link) or (now != "open" and now != before and now in hears(link))

  defp end_told?(_link), do: false

  defp refused?(link), do: link.refused != nil and link.refused != (link.told || %{})[:refused]

  # What is worth telling, in the order the message tells it. Activity is told as it is
  # numbered past what was heard of its kind, someone else's oldest first, then the
  # agent's own, only when no run was going.
  defp news(state, %{told: told, snapshot: snapshot} = link) do
    open? = snapshot.state == "open"

    activity = fn pairs, keep? ->
      pairs
      |> Enum.filter(fn {kind, at} -> at > told[kind] and keep?.(at) end)
      |> Enum.sort_by(&elem(&1, 1))
      |> Enum.map(fn {kind, _} -> {:activity, kind} end)
    end

    others =
      activity.(
        [review: snapshot.review, comment: effective(snapshot, :comment)],
        fn _ -> true end
      )

    own =
      activity.(
        [review: snapshot.own_review, comment: effective(snapshot, :own_comment)],
        &(&1 not in state.during)
      )

    Enum.filter(
      [
        snapshot.state == "merged" and told.state != "merged" and :merged,
        snapshot.state == "closed" and told.state != "closed" and :closed,
        open? and snapshot.checks == "failing" and told.checks != "failing" and :checks_failing,
        open? and snapshot.checks == "passing" and told.failed and not link.passing and
          :checks_passing,
        open? and snapshot.checks == "passing" and link.passing and
          (told.failed or more_passed?(told.passed, snapshot)) and :checks_passed,
        open? and snapshot.merge == "conflicting" and
          (told.merge != "conflicting" or new_head?(told, snapshot)) and :conflicting,
        open? and snapshot.rem > told.rem and :left_merge_queue,
        open? and snapshot.no_checks != nil and snapshot.no_checks == snapshot.head and
          told.no_checks != snapshot.no_checks and :no_checks,
        open? and snapshot.approval not in [nil, told.approval] and :awaiting_approval,
        open? and snapshot.rebase not in [nil, told.rebase] and :needs_rebase
      ],
      & &1
    ) ++ others ++ own
  end

  # Whether the checks that pass are others than those told of: on a head pushed since,
  # which a read that names none says nothing of, or more of them, or all of them where
  # only the required ones had finished.
  defp more_passed?(nil, _snapshot), do: true

  defp more_passed?({head, count, rest?}, snapshot),
    do:
      (head != nil and snapshot.head != nil and head != snapshot.head) or
        (snapshot.passed || 0) > count or (rest? and is_integer(snapshot.all))

  # The news of a kind the link is subscribed to.
  # A conflict on a head pushed since the one heard conflicting.
  defp new_head?(told, snapshot),
    do:
      snapshot.head != nil and told[:conflict_head] != nil and snapshot.head != told.conflict_head

  defp subscribed(link, news), do: Enum.filter(news, &(event(&1) in hears(link)))

  defp event(:merged), do: "merged"
  defp event(:closed), do: "closed"
  defp event(:checks_failing), do: "checks"
  defp event(:checks_passing), do: "checks"
  defp event(:checks_passed), do: "checks"
  defp event(:conflicting), do: "conflicts"
  defp event(:left_merge_queue), do: "merge_queue"
  defp event(:no_checks), do: "checks"
  defp event(:awaiting_approval), do: "checks"
  defp event(:needs_rebase), do: "conflicts"
  defp event({:activity, :review}), do: "reviews"
  defp event({:activity, :comment}), do: "comments"

  # The news a check finds and tells, as `[{number, news}]` in link order.
  defp pending(state) do
    for {n, link} <- state.links,
        news = link_news(state, link),
        news != [],
        do: {n, news}
  end

  # The last of the wakes in a row that end a watch says that it did.
  defp link_news(state, link) do
    news = snapshot_news(state, link) ++ refused(link)

    if news != [] and only_comments?(news) and link.comments + 1 >= @comment_wakes,
      do: news ++ [:only_comments],
      else: news
  end

  # A link's first snapshot is a baseline, no news.
  defp snapshot_news(state, %{told: told, snapshot: snapshot} = link)
       when snapshot != nil and is_map(told) and is_map_key(told, :state),
       do: subscribed(link, told_news(state, link))

  defp snapshot_news(_state, _link), do: []

  # A thread with nothing open may settle on its own instead of being woken
  # (`HalC2.Orchestration.Settlement.settles_now?/2`), unless the user decided. A close it
  # is still to hear of is told first.
  defp settles?(state) do
    not state.overridden and not untold_close?(pending(state)) and
      Enum.all?(state.links, fn {_, link} -> link.snapshot && link.snapshot.state != "open" end)
  end

  # Each check of a chatter promises what one on its own does.
  def postcondition(state, {:call, module, :chatter, [n, snapshots]}, observed) do
    checks = elem(observed, 0)

    snapshots
    |> Enum.zip(checks)
    |> Enum.reduce_while(state, fn {snapshot, check}, state ->
      state = next_state(state, nil, {:call, module, :sync, [n, snapshot]})
      call = {:call, module, :check, []}

      if postcondition(state, call, check),
        do: {:cont, next_state(state, nil, call)},
        else: {:halt, false}
    end) != false
  end

  def postcondition(state, {:call, module, :land, [landed]}, check),
    do: postcondition(landed(state, landed), {:call, module, :check, []}, check)

  # The row's waits are checked after every command, whatever else it promises, as are
  # whether the user decided its settledness, the watches its caller was given and what
  # each link keeps of the wakes that brought only comments.
  def postcondition(state, call, {result, wakes, overridden?, shown, waits, given, marks}) do
    next = next_state(state, nil, call)
    expected = waits(next)

    (expected == :unknown or waits == expected) and overridden? == next.overridden and
      Enum.all?(given, &given?(state, &1)) and marked?(next, marks) and
      promised?(state, call, {result, wakes, shown})
  end

  # A delegated thread may have handed its links over, which the model does not follow
  # (`notify/2`).
  defp marked?(%{delegated: true}, _marks), do: true

  defp marked?(state, marks),
    do:
      marks ==
        for(
          {n, link} <- state.links,
          do: {n, link.comments, link.ended, link.over, link.notify, link.passing}
        )

  # A link handed over is subscribed as it was, whether or not its watch ended for bringing
  # only comments.
  defp given?(state, {n, notify, passing?}) do
    {_, link} = List.keyfind(state.links, n, 0)
    {link.notify, link.passing} == {notify, passing?}
  end

  defp promised?(state, {:call, _, :check, []}, {result, wakes, shown}) do
    expected = pending(state)

    cond do
      handed_over?(state) ->
        result == :quiet and wakes == [] and shown == []

      state.settled or state.archived or not state.wakes or not state.settings_up or
        not state.plugin or not state.auto or state.stopped or limited?(state) or
        state.busy or state.delegated or expected == [] ->
        result == :quiet and wakes == []

      settles?(state) ->
        result == :quiet and wakes == []

      true ->
        result == :woken and match?([_], wakes) and told?(hd(wakes), expected)
    end
  end

  defp promised?(state, {:call, _, :archive, []}, {result, wakes, _}),
    do: wakes == [] and result == if(state.busy, do: {:error, @still_running}, else: :ok)

  defp promised?(_state, {:call, _, subscription, [n | _]}, {result, wakes, shown})
       when subscription in [:notify, :drop],
       do: wakes == [] and (result == :ok or n not in shown)

  defp promised?(_state, _call, {_result, wakes, _}), do: wakes == []

  defp untold_close?(expected), do: Enum.any?(expected, fn {_, news} -> :closed in news end)

  defp handed_over?(state), do: state.delegated and not state.busy and state.runs > 0

  # The wake names each pull request with news, and tells all of it.
  defp told?(wake, expected) do
    notification = wake["notification"]

    notification["source"]["pullRequests"] ==
      Enum.map(expected, fn {n, _} -> "github.com/acme/app##{n}" end) and
      notification["summary"] ==
        Enum.map_join(expected, "; ", fn {n, news} ->
          "acme/app##{n}: " <> Enum.map_join(news, ", ", &label/1)
        end)
  end

  defp label(:checks_failing), do: "checks failing"
  defp label(:checks_passing), do: "checks pass"
  defp label(:checks_passed), do: "checks passed"
  defp label(:conflicting), do: "merge conflict"
  defp label(:merged), do: "merged"
  defp label(:closed), do: "closed"
  defp label(:left_merge_queue), do: "left merge queue"
  defp label(:no_checks), do: "no checks reported"
  defp label(:awaiting_approval), do: "checks await approval"
  defp label(:needs_rebase), do: "needs a rebase"
  defp label({:activity, :review}), do: "new review"
  defp label({:activity, :comment}), do: "new comment"
  defp label(:refused), do: "stopped watching, access refused"
  defp label(:only_comments), do: "stopped watching, only comments"

  # --- the real side ----------------------------------------------------------------

  defp setup do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => "caller",
        "projectId" => "project-1",
        "title" => "Caller",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @thread,
        "projectId" => "project-1",
        "title" => "Owner",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })
  end

  def link(n) do
    observe(fn ->
      dispatch(%{
        "type" => "thread.pull-request.link",
        "host" => "github.com",
        "repository" => "acme/app",
        "number" => n,
        "url" => "https://github.com/acme/app/pull/#{n}",
        "source" => "manual"
      })
    end)
  end

  # The MC refuses a link the thread no longer shows; a wake starts a run, so a thread
  # delegated after one has handed its links over, which the model does not follow
  # (a sync or an unlink of such a link changes nothing).
  def notify(n, events, passing?),
    do: subscription(n, %{"notify" => events, "notifyPassing" => passing?})

  def drop(n, events), do: subscription(n, %{"drop" => events})

  defp subscription(n, change) do
    observe(fn ->
      command = %{
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => @thread,
        "type" => "thread.pull-request-link.notify",
        "host" => "github.com",
        "repository" => "acme/app",
        "number" => n
      }

      case HalC2.Orchestration.dispatch(Map.merge(command, change)) do
        {:ok, _} -> :ok
        {:error, "Thread t does not link " <> _} -> :not_linked
      end
    end)
  end

  def unlink(n) do
    observe(fn ->
      dispatch(%{
        "type" => "thread.pull-request.unlink",
        "host" => "github.com",
        "repository" => "acme/app",
        "number" => n
      })
    end)
  end

  # The link to `n` is removed and added back, and then the read that was out for the one
  # removed answers `snapshot`.
  def relink_late(n, snapshot) do
    thread = StreamState.get(stream(), "thread")[@thread]
    links = HalC2.Projection.PullRequests.of(thread)
    old = Enum.find(links, &(&1["number"] == n))
    if old, do: after_ms(old["linkedAt"])
    {_, _, _, _, _, _, _} = unlink(n)
    {_, _, _, _, _, _, _} = link(n)

    # A thread that handed its links over (`notify/2`) had none to read for.
    if old,
      do: sync(n, snapshot, %{"expectedLinkedAt" => old["linkedAt"]}),
      else: observe(fn -> :ok end)
  end

  # Until the clock is past the millisecond `at`, which tells a link from the one before
  # it: no read is out and answered within the one its link was made in.
  defp after_ms(at) do
    if HalC2.Projection.JS.iso(System.system_time(:millisecond)) <= at, do: after_ms(at)
  end

  # What `HalC2.PullRequests.Sync` writes of what the host said; the signed-in account
  # is monalisa.
  def sync(n, snapshot, read_for \\ %{}) do
    activities =
      activities(snapshot.review, effective(snapshot, :comment), "owner-1")

    own = activities(snapshot.own_review, effective(snapshot, :own_comment), "monalisa")

    removal =
      if snapshot.rem > 0,
        do: %{"at" => at(snapshot.rem), "reason" => "failed_checks"}

    observe(fn ->
      %{
        "type" => "thread.pull-request-link.sync",
        "host" => "github.com",
        "repository" => "acme/app",
        "number" => n,
        "snapshot" =>
          %{
            "state" => snapshot.state,
            "title" => "PR #{n}",
            "isDraft" => false,
            "updatedAt" => at(0),
            "mergedAt" => if(snapshot.state == "merged", do: at(0)),
            "closedAt" => if(snapshot.state in ["merged", "closed"], do: at(0)),
            "checksState" => snapshot.checks,
            "checksPassed" => snapshot.passed,
            "mergeability" => snapshot.merge,
            "headSha" => snapshot.head,
            "noChecks" => snapshot.no_checks,
            "checksAwaitingApproval" => snapshot.approval,
            "needsRebase" => snapshot.rebase,
            "activity" => List.last(activities),
            "ownActivity" => List.last(own),
            "activities" => activities,
            "ownActivities" => own,
            "mergeQueue" => nil,
            "mergeQueueRemoval" => removal
          }
          |> then(&if(snapshot.stamped, do: Map.put(&1, "commentStamp", "edited"), else: &1))
          |> then(
            &if(snapshot.all == :unsaid,
              do: &1,
              else: Map.put(&1, "checksAllPassed", snapshot.all)
            )
          ),
        "stack" => nil,
        "readAt" => at(if(snapshot.read == :before_push, do: 0, else: 60))
      }
      |> then(&if(snapshot.refused, do: Map.put(&1, "accessRefused", snapshot.refused), else: &1))
      |> Map.merge(read_for)
      |> dispatch()
    end)
  end

  # Each of `snapshots` synced and then checked for: what every check answered.
  def chatter(n, snapshots) do
    checks =
      for snapshot <- snapshots do
        {_, [], _, _, _, _, _} = sync(n, snapshot)
        check()
      end

    checks |> List.last() |> put_elem(0, checks)
  end

  # Each of `landed` synced, then one check: what it answered.
  def land(landed) do
    for {n, snapshot} <- landed, do: {_, [], _, _, _, _, _} = sync(n, snapshot)
    check()
  end

  # What `HalC2.PullRequests.Sync` writes when it ends the watch of a pull request the
  # host refused from its first read.
  def refuse(n, at) do
    observe(fn ->
      dispatch(%{
        "type" => "thread.pull-request-link.sync",
        "host" => "github.com",
        "repository" => "acme/app",
        "number" => n,
        "snapshot" => nil,
        "stack" => nil,
        "accessRefused" => at
      })
    end)
  end

  # The newest review and comment by `author`, oldest first, as the sync gives them.
  defp activities(review, comment, author) do
    for {kind, n} <- Enum.sort_by([{"review", review}, {"comment", comment}], &elem(&1, 1)),
        n > 0,
        do: %{"at" => at(n), "author" => author, "kind" => kind}
  end

  # The user's switch, written to the settings document as a client writes it.
  def wakes_off, do: observe(fn -> put_wakes(false) end)
  def wakes_on, do: observe(fn -> put_wakes(true) end)

  # What `HAL_C2_MC_NO_AUTO_ACTIONS` sets at boot, turned here mid-run.
  def auto_off, do: observe(fn -> Application.put_env(:hal_c2, :auto_actions, false) end)
  def auto_on, do: observe(fn -> Application.put_env(:hal_c2, :auto_actions, true) end)

  defp put_wakes(on) do
    {settings, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "pullRequestWakesEnabled", on), version)
    :ok
  end

  # The links' host plugin, as the user turns it in Settings → Plugins.
  def plugin_off do
    observe(fn ->
      {:ok, _} = HalC2.Plugins.handle("disable", %{"id" => "github"})
      :ok
    end)
  end

  def plugin_on do
    observe(fn ->
      {:ok, _} = HalC2.Plugins.handle("enable", %{"id" => "github", "acceptPermissions" => []})
      :ok
    end)
  end

  def settle, do: observe(fn -> dispatch(%{"type" => "thread.settle"}) end)
  def unsettle, do: observe(fn -> dispatch(%{"type" => "thread.unsettle"}) end)
  def archive, do: observe(fn -> reply(%{"type" => "thread.archive"}) end)
  def unarchive, do: observe(fn -> dispatch(%{"type" => "thread.unarchive"}) end)

  # What `delegate_task` records on the child it starts.
  def delegate do
    observe(fn ->
      commit([
        {"thread", @thread,
         %{
           "lineage" => %{
             "relationshipToParent" => "subagent",
             "parentThreadId" => "caller",
             "rootThreadId" => "caller"
           }
         }}
      ])
    end)
  end

  def work(k, clock) do
    observe(fn ->
      commit([
        {"run", "run-#{k}",
         %{
           "id" => "run-#{k}",
           # Past the runs the wakes before it started.
           "ordinal" => k * 1000,
           "status" => "running",
           "startedAt" => at(clock, 500 + k)
         }}
      ])
    end)
  end

  def finish(k, clock) do
    observe(fn ->
      commit([
        {"run", "run-#{k}", %{"status" => "completed", "completedAt" => at(clock, 500 + k)}}
      ])
    end)
  end

  # Run `k` ends on its provider's usage limit, the reset ahead `named?` or not.
  def limit(k, clock, named?) do
    observe(fn ->
      commit([
        {"run", "run-#{k}",
         %{
           "status" => "failed",
           "completedAt" => at(clock, 500 + k),
           "providerInstanceId" => "codex"
         }},
        # The session says what its last run ended on, over what it said when the run of a
        # wake before could not start.
        {"provider-session", "limited",
         %{
           "id" => "limited",
           "providerInstanceId" => "codex",
           "lastError" => @limit_message,
           "updatedAt" => at(clock, 500 + k)
         }},
        limited(k, if(named?, do: at(0)))
      ])
    end)
  end

  # The reset of the limit run `k` ended on has passed.
  def reset(k), do: observe(fn -> commit([limited(k, "2020-01-01T00:00:00.000Z")]) end)

  defp limited(k, reset) do
    {"turn-item", "limit-#{k}",
     %{
       "id" => "limit-#{k}",
       "runId" => "run-#{k}",
       "type" => "error",
       "status" => "failed",
       "ordinal" => k,
       "failure" => %{
         "class" => "usage_limit",
         "message" => @limit_message,
         "resetAt" => reset
       }
     }}
  end

  # What a `git push` the agent ran leaves on its links.
  def push do
    observe(fn ->
      with {_, _, _} = change <- Opened.pushed(stream(), @thread, "git push", at(0)),
           do: {:ok, _} = HalC2.Streams.commit(@thread, :thread, [change])

      :ok
    end)
  end

  # The user's Stop, whose mark is moved from the real clock to the hosts': after run `k`
  # began and before the next does.
  def stop(k, clock) do
    observe(fn ->
      mark = fn -> StreamState.get(stream(), "thread")[@thread]["watchesStoppedAt"] end
      before = mark.()

      HalC2.Orchestration.dispatch(%{
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "type" => "run.interrupt",
        "threadId" => @thread,
        "runId" => "run-#{k}",
        "stopDelegated" => true
      })

      if mark.() != before,
        do: commit([{"thread", @thread, %{"watchesStoppedAt" => at(clock, 500 + k)}}])
    end)
  end

  def restart, do: observe(fn -> HalC2.Prop.restart_service(HalC2.Streams) end)

  def restart_settings, do: observe(fn -> HalC2.Prop.restart_service(HalC2.Settings) end)

  def settings_down, do: observe(fn -> HalC2.Prop.stop_service(HalC2.Settings) end)

  def settings_up, do: observe(fn -> HalC2.Prop.start_service(HalC2.Settings) end)

  def check, do: observe(fn -> Wakes.check(@thread) end)

  # The command's result, the wakes it sent, whether the user decided the thread's
  # settledness by hand, which keeps it from settling on its own, the numbers of the
  # links it shows, and of those its row waits on, the links its caller was given, and
  # what each of its own keeps of its subscription and of the wakes that ended it.
  defp observe(fun) do
    before = wakes()
    held = callers()
    result = fun.()
    thread = StreamState.get(stream(), "thread")[@thread]

    shown =
      for link <- HalC2.Projection.PullRequests.visible(HalC2.Projection.PullRequests.of(thread)),
          do: link["number"]

    waits =
      for %{"description" => "Watching pull request #" <> n} <-
            HalC2.Projection.Shell.thread_shell(stream())["pendingBackgroundTasks"],
          do: String.to_integer(n)

    marks =
      for %{"number" => n} = link <- HalC2.Projection.PullRequests.of(thread), n in shown do
        heard = link["heard"] || %{}

        {n, heard["commentWakes"] || 0, heard["onlyComments"] == true, heard["endTold"],
         link["notify"], link["notifyPassing"] == true}
      end

    {result, wakes() -- before, thread["settledOverride"] != nil, shown, waits, callers() -- held,
     marks}
  end

  # The caller's links, and what each is subscribed to.
  defp callers do
    caller = HalC2.Streams.Server.state(HalC2.Streams.ensure("caller"))

    for link <- HalC2.Projection.PullRequests.of(StreamState.get(caller, "thread")["caller"]),
        do: {link["number"], link["notify"], Wakes.passing?(link)}
  end

  defp wakes do
    for message <- StreamState.list(stream(), "message"),
        get_in(message, ["notification", "source", "kind"]) == "pull_request",
        do: message
  end

  defp dispatch(command) do
    :ok = reply(command)
  end

  # The command's reply: `:ok`, or the MC's refusal.
  defp reply(command) do
    case HalC2.Orchestration.dispatch(
           Map.merge(
             %{"commandId" => "cmd-#{System.unique_integer([:positive])}", "threadId" => @thread},
             command
           )
         ) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp commit(entities) do
    {:ok, _} =
      HalC2.Streams.commit(
        @thread,
        :thread,
        for({kind, id, fields} <- entities, do: {kind, id, %{"s" => fields}})
      )

    :ok
  end

  defp stream, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@thread))

  defp at(second, ms \\ 0),
    do: @base |> DateTime.add(second * 1000 + ms, :millisecond) |> DateTime.to_iso8601()
end
