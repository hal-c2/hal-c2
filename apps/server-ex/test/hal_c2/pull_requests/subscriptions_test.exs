defmodule HalC2.PullRequests.SubscriptionsTest do
  @moduledoc """
  A link's `notify` in `HalC2.PullRequests.Wakes.hear/4`: only the kinds of news it
  names wake the thread, the rest is heard without telling, and no `notify` is
  every kind.
  """

  use ExUnit.Case, async: true

  alias HalC2.PullRequests.Wakes

  @heard %{
    "state" => "open",
    "checksState" => "passing",
    "mergeability" => "mergeable",
    "checksFailed" => false,
    "activityAt" => nil,
    "commentEditAt" => nil
  }

  defp link(notify, snapshot) do
    %{
      "host" => "codeberg.org",
      "repository" => "acme/shop",
      "number" => 7,
      "url" => "https://codeberg.org/acme/shop/pulls/7",
      "source" => "agent",
      "heard" => @heard,
      "snapshot" =>
        Map.merge(
          %{"state" => "open", "checksState" => "failing", "mergeability" => "mergeable"},
          snapshot
        )
    }
    |> then(&if(notify == :all, do: &1, else: Map.put(&1, "notify", notify)))
  end

  @review %{"at" => "2030-01-01T00:00:10Z", "author" => "maint", "kind" => "review"}

  test "without notify every kind of news wakes the thread" do
    assert {_, _, [{_, [:checks_failing, {:activity, @review}]}]} =
             Wakes.hear([link(:all, %{"activity" => @review})], false, true)
  end

  test "a subscription to reviews tells the review and hears the failing checks quietly" do
    {quiet, told, [{_, changes}]} =
      Wakes.hear([link(["reviews"], %{"activity" => @review})], false, true)

    assert changes == [{:activity, @review}]
    assert [%{"heard" => %{"checksState" => "failing", "checksFailed" => true}}] = told
    assert quiet == [link(["reviews"], %{"activity" => @review})]
  end

  test "news no subscription names is heard without a wake, and is not told later" do
    assert {[quiet], [quiet], []} = Wakes.hear([link([], %{"activity" => @review})], false, true)
    assert quiet["heard"]["checksState"] == "failing"
    assert quiet["heard"]["activityAt"] == @review["at"]

    resubscribed = Map.delete(quiet, "notify")
    assert {_, _, []} = Wakes.hear([resubscribed], false, true)
  end

  test "a busy thread hears unsubscribed news at once and keeps subscribed news for later" do
    assert {[%{"heard" => %{"checksState" => "failing"}}], _, []} =
             Wakes.hear([link(["comments"], %{})], false, false)

    assert {[%{"heard" => @heard}], _, []} = Wakes.hear([link(["checks"], %{})], false, false)
  end

  @comment %{"at" => "2030-01-01T00:00:20Z", "author" => "maint", "kind" => "comment"}

  defp both(review, comment),
    do: %{"activity" => comment, "activities" => Enum.reject([review, comment], &is_nil/1)}

  test "a review followed by a comment still wakes a subscription to reviews" do
    {_, [told], [{_, changes}]} =
      Wakes.hear([link(["reviews"], both(@review, @comment))], false, true)

    assert changes == [{:activity, @review}]

    assert %{
             "activityAt" => "2030-01-01T00:00:20Z",
             "reviewActivityAt" => "2030-01-01T00:00:10Z",
             "commentActivityAt" => "2030-01-01T00:00:20Z"
           } = told["heard"]

    assert {_, _, []} = Wakes.hear([told], false, true)
  end

  test "a comment followed by a review still wakes a subscription to comments" do
    review = %{@review | "at" => "2030-01-01T00:00:30Z"}

    assert {_, _, [{_, [{:activity, @comment}]}]} =
             Wakes.hear(
               [link(["comments"], %{both(review, @comment) | "activity" => review})],
               false,
               true
             )
  end

  test "a comment heard quietly does not hide a review that lands while the thread is busy" do
    {[quiet], _, []} = Wakes.hear([link(["reviews"], both(nil, @comment))], false, true)
    assert quiet["heard"]["commentActivityAt"] == @comment["at"]
    assert quiet["heard"]["reviewActivityAt"] == nil

    review = %{@review | "at" => "2030-01-01T00:00:15Z"}
    later = %{quiet | "snapshot" => Map.merge(quiet["snapshot"], both(review, @comment))}

    assert {[^later], _, []} = Wakes.hear([later], false, false)
    assert {_, _, [{_, [{:activity, ^review}]}]} = Wakes.hear([later], false, true)
  end

  test "a link heard before the kinds were kept apart hears from its one marker" do
    heard = %{@heard | "activityAt" => @review["at"]}
    old = %{link(["comments"], both(@review, @comment)) | "heard" => heard}

    assert {_, [told], [{_, [{:activity, @comment}]}]} = Wakes.hear([old], false, true)
    assert told["heard"]["reviewActivityAt"] == @review["at"]
  end

  test "enabling a kind hears what arrived while it was muted; news already subscribed to stays" do
    # Busy: subscribed only to reviews, the failing checks and the review wait unheard.
    waiting = link(["reviews"], %{"activity" => @review})
    assert {[^waiting], _, []} = Wakes.hear([waiting], false, false)

    both = Wakes.resubscribe(waiting, ["reviews", "checks"])
    assert both["notify"] == ["reviews", "checks"]

    assert %{"checksState" => "failing", "checksFailed" => true, "reviewActivityAt" => nil} =
             both["heard"]

    assert {_, _, [{_, [{:activity, @review}]}]} = Wakes.hear([both], false, true)

    every = Wakes.resubscribe(waiting, nil)
    refute Map.has_key?(every, "notify")
    assert {_, _, [{_, [{:activity, @review}]}]} = Wakes.hear([every], false, true)

    assert Wakes.resubscribe(waiting, ["reviews"])["heard"] == @heard
  end

  @refused %{"accessRefused" => "2030-01-02T00:00:00Z"}

  test "a watch the host refused is told once to a link subscribed to anything" do
    assert {_, [told], [{_, [:refused]}]} =
             Wakes.hear([Map.merge(link(["reviews"], %{}), @refused)], false, true)

    assert told["heard"]["accessRefused"] == @refused["accessRefused"]
    assert {_, _, []} = Wakes.hear([told], false, true)

    assert {[quiet], _, []} = Wakes.hear([Map.merge(link([], %{}), @refused)], false, true)
    assert quiet["heard"]["accessRefused"] == @refused["accessRefused"]
  end

  test "a refused watch waiting on a busy thread stays to be told when the link subscribes to more" do
    # Busy, the news it is not subscribed to is heard; the refusal waits.
    refused = Map.merge(link(["reviews"], %{}), @refused)
    assert {[waiting], _, []} = Wakes.hear([refused], false, false)
    refute Map.has_key?(waiting["heard"], "accessRefused")

    more = Wakes.resubscribe(waiting, ["reviews", "checks"])
    refute Map.has_key?(more["heard"], "accessRefused")
    assert {_, _, [{_, [:refused]}]} = Wakes.hear([more], false, true)
  end

  # Upstream #29450: a pull request the host refused from its first read has no snapshot,
  # and its ended watch is told all the same; once a read is answered, that snapshot is
  # a baseline, not news.
  test "a watch the host refused before any read is told once, and its first snapshot is a baseline" do
    never_read =
      link(:all, %{})
      |> Map.merge(%{"snapshot" => nil, "heard" => nil})
      |> Map.merge(@refused)

    assert {[^never_read], [told], [{_, [:refused]}]} = Wakes.hear([never_read], false, true)
    assert told["heard"] == @refused
    assert {_, _, []} = Wakes.hear([told], false, true)

    read =
      told
      |> Map.delete("accessRefused")
      |> Map.put("snapshot", %{"state" => "closed", "checksState" => "failing"})

    assert {[quiet], _, []} = Wakes.hear([read], false, true)
    assert quiet["heard"]["state"] == "closed"
    assert quiet["heard"]["accessRefused"] == @refused["accessRefused"]
    refute Wakes.untold_close?(read, %{})
  end

  # Restoring a pending comment on a link heard before comment edits were
  # stamped must not stamp it from that edit: the next hear would tell the
  # historical edit instead of re-baselining it.
  test "resubscribing a link without the comment edit marker does not stamp it" do
    legacy =
      %{@heard | "activityAt" => @review["at"]}
      |> Map.delete("commentEditAt")

    snapshot = Map.put(both(@review, @comment), "commentStamp", "edited")
    link = %{link(["comments"], snapshot) | "heard" => legacy}

    resubscribed = Wakes.resubscribe(link, ["comments", "checks"])
    refute Map.has_key?(resubscribed["heard"], "commentEditAt")
    assert {_, _, []} = Wakes.hear([resubscribed], false, true)
  end

  # Checks that pass without having failed: news only for a link that asked (`notifyPassing`).
  describe "passing checks" do
    defp passes(head, count),
      do: %{"checksState" => "passing", "headSha" => head, "checksPassed" => count}

    # `link` once the host said `snapshot`, and what an idle thread is then told of it.
    defp told(link, snapshot) do
      link = %{link | "snapshot" => Map.merge(link["snapshot"], snapshot)}
      {_, [link], news} = Wakes.hear([link], false, true)
      {link, Enum.flat_map(news, &elem(&1, 1))}
    end

    defp asked(notify \\ nil), do: Wakes.resubscribe(link(:all, passes("a", 1)), notify, true)

    test "wake a link that asked once for a head, and again as more of its checks pass" do
      assert Wakes.passing?(asked())
      assert {link, [:checks_passed]} = told(asked(), passes("a", 1))
      assert link["heard"]["checksPassed"] == %{"head" => "a", "count" => 1}

      # Run again, or read with no head, or no count, they are the checks already told.
      {link, []} = told(link, %{"checksState" => "pending"})
      {link, []} = told(link, passes("a", 1))
      {link, []} = told(link, passes(nil, 1))
      {link, []} = told(link, passes("a", nil))

      assert {link, [:checks_passed]} = told(link, passes("a", 2))
      assert {link, [:checks_passed]} = told(link, passes("b", 1))
      assert {link, [:checks_failing]} = told(link, %{"checksState" => "failing"})
      assert {link, [:checks_passed]} = told(link, passes("b", 1))

      # A read that named no head told of the one already known.
      assert {link, [:checks_passed]} = told(link, passes(nil, 2))
      assert link["heard"]["checksPassed"] == %{"head" => "b", "count" => 2}
      assert {_, []} = told(link, passes("b", 2))
    end

    # Upstream #23904: `checksAllPassed` is nil while a check the branch does not
    # require has not finished.
    test "wake it once more when the ones the branch does not require finish" do
      early = Map.put(passes("a", 1), "checksAllPassed", nil)
      assert {link, [:checks_passed]} = told(asked(), early)
      assert {link, []} = told(link, early)

      rest = %{early | "checksAllPassed" => 2}
      assert {done, [:checks_passed]} = told(link, rest)
      assert Wakes.wake("t1", [{done, [:checks_passed]}])["text"] =~ "- All 2 checks passed."

      # An optional job that comes later is none of what was waited for.
      assert {done, []} = told(done, %{early | "checksAllPassed" => nil})
      assert {_, []} = told(done, %{early | "checksAllPassed" => 3})
    end

    test "wait for a busy thread" do
      waiting = asked()
      assert {[^waiting], _, []} = Wakes.hear([waiting], false, false)
      assert {_, [:checks_passed]} = told(waiting, %{})
    end

    test "wake nothing on a link that did not ask, as every link saved before the option" do
      old = link(:all, %{})
      refute Wakes.passing?(old)
      assert {old, []} = told(old, passes("a", 1))
      assert {old, [:checks_failing]} = told(old, %{"checksState" => "failing"})
      assert {_, [:checks_passing]} = told(old, passes("a", 1))
    end

    test "subscribing again turns it on and off, telling nothing twice" do
      {link, [:checks_passed]} = told(asked(), %{})
      assert {_, []} = told(Wakes.resubscribe(link, nil, true), %{})

      off = Wakes.resubscribe(link, nil)
      refute Wakes.passing?(off)
      assert {off, []} = told(off, passes("b", 1))
      assert {_, [:checks_passed]} = told(Wakes.resubscribe(off, nil, true), %{})
    end

    test "that pass as a link starts to ask are told, even had they failed while muted" do
      {muted, []} = told(link([], %{}), %{})
      {muted, []} = told(muted, passes("a", 1))
      assert {_, [:checks_passed]} = told(Wakes.resubscribe(muted, nil, true), %{})

      failed = put_in(link([], passes("a", 1)), ["heard", "checksFailed"], true)
      assert {_, [:checks_passed]} = told(Wakes.resubscribe(failed, nil, true), %{})
      assert {_, []} = told(Wakes.resubscribe(failed, nil), %{})
    end

    test "go with the checks: a link that hears of none does not ask for passing ones" do
      refute Wakes.passing?(asked(["reviews"]))
      refute Wakes.passing?(Wakes.resubscribe(asked(), ["reviews"], true))
      assert Wakes.passing?(asked(["checks"]))
    end

    test "are told with how many passed, as a success" do
      wake = &Wakes.wake("t1", [{link(:all, &1), [:checks_passed]}])

      assert wake.(passes("a", 2))["text"] =~ "- All 2 checks passed."
      assert wake.(passes("a", 1))["text"] =~ "- All checks passed."
      assert wake.(passes("a", nil))["text"] =~ "- All checks passed."

      assert %{"outcome" => "completed", "summary" => "acme/shop#7: checks passed"} =
               wake.(passes("a", 2))["notification"]
    end
  end

  # `checksAwaitingApproval` (upstream #24599) and `needsRebase` (#30312) name the head.
  for {field, change, kind, line} <- [
        {"checksAwaitingApproval", :awaiting_approval, "checks",
         "Its checks are held for approval"},
        {"needsRebase", :needs_rebase, "conflicts", "It needs a rebase onto its base branch"}
      ] do
    test "#{field} is told once for a head" do
      told = fn link, head ->
        link = put_in(link, ["snapshot", unquote(field)], head)
        {_, [link], news} = Wakes.hear([link], false, true)
        {link, Enum.flat_map(news, &elem(&1, 1))}
      end

      {link, _} = told.(link(:all, %{}), nil)
      assert {link, [unquote(change)]} = told.(link, "a")
      assert Wakes.wake("t1", [{link, [unquote(change)]}])["text"] =~ unquote(line)

      # A read that says nothing of it does not have it told again.
      assert {link, []} = told.(link, nil)
      assert {link, []} = told.(link, "a")
      assert {link, [unquote(change)]} = told.(link, "b")

      others = Wakes.events() -- [unquote(kind)]
      assert {_, []} = told.(Wakes.resubscribe(link, others), "c")
    end
  end

  describe "a watch that brings only comments" do
    # `link` as it is once its thread was told of what a snapshot with `extra` brings.
    defp hearing(link, extra) do
      {_, [link], news} =
        Wakes.hear([Map.update!(link, "snapshot", &Map.merge(&1, extra))], false, true)

      {link, for({_, changes} <- news, change <- changes, do: change)}
    end

    defp comment(second),
      do: %{
        "activity" => %{
          "at" => "2030-01-01T00:00:#{second}Z",
          "author" => "maint",
          "kind" => "comment"
        }
      }

    # A link whose thread was told of `count` comments, one at a time.
    defp commented(count) do
      for second <- 10..(9 + count),
          reduce: link(:all, %{"checksState" => nil}) |> Map.put("notifyPassing", true) do
        link ->
          {link, [{:activity, _}]} = hearing(link, comment(second))
          link
      end
    end

    test "ends at the tenth such wake in a row, which says so, and tells nothing after" do
      {link, changes} = hearing(commented(9), comment(30))
      assert [{:activity, _}, :only_comments] = changes
      assert Wakes.subscribed(link) == []
      refute Wakes.passing?(link)
      assert {_, []} = hearing(link, Map.put(comment(31), "checksState", "failing"))

      wake = Wakes.wake("t1", [{link, changes}])
      assert wake["text"] =~ "stopped watching it: its last 10 messages in a row brought nothing"
      assert wake["text"] =~ "acme/shop#7 stays linked, but no longer watched"
      refute wake["text"] =~ "linked and watched"
      assert wake["notification"]["summary"] =~ "stopped watching, only comments"
      assert wake["notification"]["outcome"] == "updated"
    end

    test "that ended by itself is the caller's again when handed over, with its news untold" do
      {link, [_, :only_comments]} = hearing(commented(9), comment(30))
      {link, []} = hearing(link, %{"checksState" => "failing"})

      given = Wakes.handed_over(link)
      assert Wakes.subscribed(given) == Wakes.events()
      assert Wakes.passing?(given)
      assert {given, [:checks_failing]} = hearing(given, %{})
      assert {_, [{:activity, _}]} = hearing(given, comment(31))

      # The agent's own word is kept, before the end or after it.
      for link <- [link, commented(9)], notify <- [[], ["merged"]] do
        said = Wakes.resubscribe(link, notify)
        assert Wakes.handed_over(said) == said
        assert Wakes.subscribed(said) == notify
      end
    end

    # CodeRabbit on #4256: the end was written as a subscription to nothing, which an MC
    # from before it knew no way out of.
    test "keeps what it was subscribed to, for a release that does not know it ended" do
      before = commented(9)
      {link, [_, :only_comments]} = hearing(before, comment(30))

      assert Map.take(link, ~w(notify notifyPassing)) ==
               Map.take(before, ~w(notify notifyPassing))

      assert link["heard"]["onlyComments"] == true
    end

    # CodeRabbit on #4256: a child's agent that dropped one kind after the end took every
    # kind from its caller.
    test "that ended keeps for the caller what the agent did not unsubscribe from" do
      {link, [_, :only_comments]} = hearing(commented(9), comment(30))

      fewer = Wakes.unsubscribe(link, ["comments"])
      assert Wakes.subscribed(fewer) == []
      given = Wakes.handed_over(fewer)
      assert Wakes.subscribed(given) == Wakes.events() -- ["comments"]
      assert Wakes.passing?(given)

      refute fewer |> Wakes.unsubscribe(["checks"]) |> Wakes.handed_over() |> Wakes.passing?()

      for none <- [Wakes.unsubscribe(link, nil), Wakes.unsubscribe(fewer, Wakes.events())] do
        assert Wakes.subscribed(Wakes.handed_over(none)) == []
      end
    end

    test "goes on when a wake in between told anything else" do
      {link, [_, _]} = hearing(commented(9), Map.put(comment(30), "checksState", "failing"))

      link =
        for second <- 31..39, reduce: link do
          link ->
            {link, [{:activity, _}]} = hearing(link, comment(second))
            link
        end

      assert {_, [_, :only_comments]} = hearing(link, comment(40))
    end

    test "goes on when the agent subscribes again" do
      link = Wakes.resubscribe(commented(9), nil)
      assert {link, [{:activity, _}]} = hearing(link, comment(30))
      assert Wakes.subscribed(link) == Wakes.events()
    end

    test "is not counted while the thread is busy or away" do
      link = Map.update!(commented(9), "snapshot", &Map.merge(&1, comment(30)))
      assert {[^link], [^link], []} = Wakes.hear([link], false, false)
      assert {[^link], [^link], []} = Wakes.hear([link], true, true)
    end
  end

  test "a merge or a close ends the watch: what is said after it is heard without telling" do
    for {state, news} <- [{"merged", :merged}, {"closed", :closed}] do
      open = link(:all, %{"checksState" => "passing"})
      # A comment beside the end is told with it.
      assert {over, [^news, {:activity, _}]} = hearing(open, Map.put(comment(10), "state", state))
      assert {over, []} = hearing(over, comment(11))

      text = Wakes.wake("t1", [{over, [news]}])["text"]
      assert text =~ "acme/shop#7 stays linked, but no longer watched"
      refute text =~ "linked and watched"

      # The agent may ask for what follows.
      assert {_, [{:activity, _}]} = hearing(Wakes.resubscribe(over, nil), comment(12))
      assert {_, []} = hearing(Wakes.unsubscribe(over, ["checks"]), comment(12))

      # Open again, it is watched again, and what was said meanwhile stays heard.
      assert {again, []} = hearing(over, %{"state" => "open"})
      assert {_, [{:activity, _}]} = hearing(again, comment(12))
    end
  end

  # CodeRabbit on #4256: such a watch was taken for one whose end had been told.
  test "a pull request merged or closed before it was watched still tells what is said" do
    for state <- ["merged", "closed"] do
      unheard = Map.delete(link(:all, %{"checksState" => "passing"}), "heard")
      assert {link, []} = hearing(unheard, Map.put(comment(10), "state", state))
      assert {link, [{:activity, _}]} = hearing(link, comment(11))
      assert {_, [{:activity, _}]} = hearing(link, comment(12))
    end
  end

  test "a refusal after the merge or close was told is heard without telling" do
    for {state, news} <- [{"merged", :merged}, {"closed", :closed}] do
      open = link(:all, %{"checksState" => "passing"})
      {over, [^news]} = hearing(open, %{"state" => state})
      assert {[quiet], _, []} = Wakes.hear([Map.merge(over, @refused)], false, true)
      assert quiet["heard"]["accessRefused"] == @refused["accessRefused"]

      # Both at once: the end is the news.
      ended = open |> put_in(["snapshot", "state"], state) |> Map.merge(@refused)
      assert {_, [told], [{_, [^news]}]} = Wakes.hear([ended], false, true)
      assert {_, _, []} = Wakes.hear([told], false, true)

      # One that does not hear of the end is still watching.
      reviews = Wakes.resubscribe(over, ["reviews"])

      assert {_, _, [{_, [:refused]}]} =
               Wakes.hear([Map.merge(reviews, @refused)], false, true)
    end
  end

  test "a thread that does not hear of merges still hears the comments it asked for" do
    {link, []} = hearing(link(["comments"], %{}), %{"state" => "merged"})
    assert {_, [{:activity, _}]} = hearing(link, comment(11))
  end

  test "notify names known kinds in their order, and refuses others" do
    assert Wakes.notify(["merged", "reviews", "merged"]) == {:ok, ["reviews", "merged"]}
    assert Wakes.notify(nil) == {:ok, nil}
    assert {:error, message} = Wakes.notify(["reviews", "pushes"])
    assert message =~ "pushes"
  end

  test "a review and a comment are told apart" do
    assert Wakes.event({:activity, @review}) == "reviews"
    assert Wakes.event({:activity, %{@review | "kind" => "comment"}}) == "comments"
  end
end
