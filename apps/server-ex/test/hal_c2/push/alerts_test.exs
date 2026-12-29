defmodule HalC2.Push.AlertsTest do
  use ExUnit.Case, async: true

  alias HalC2.Push.Alerts

  @t0 1_800_000_000_000

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp row(id, fields \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "projectId" => "shop",
        "title" => "Thread #{id}",
        "latestRunId" => nil,
        "status" => "idle",
        "updatedAt" => iso(@t0)
      },
      fields
    )
  end

  defp completed(id, at, fields \\ %{}),
    do:
      row(
        id,
        Map.merge(
          %{
            "latestRunId" => "run-#{at}",
            "status" => "completed",
            "latestRunCompletedAt" => iso(at),
            "updatedAt" => iso(at)
          },
          fields
        )
      )

  defp thread(row), do: Alerts.thread("env", row, "shop")

  defp observe(seen, rows, started_at \\ @t0),
    do: Alerts.observe(seen, rows |> Enum.map(&thread/1) |> Enum.reject(&is_nil/1), started_at)

  describe "transitions" do
    test "a run that completes after the thread was seen alerts once" do
      {seen, []} = observe(%{}, [row("a")])
      {seen, [due]} = observe(seen, [completed("a", @t0 + 1)])
      assert %{kind: "completed", key: "env:a", title: "Thread a"} = due
      assert {_, []} = observe(seen, [completed("a", @t0 + 1)])
    end

    test "a later run completing alerts again with its own id" do
      {seen, []} = observe(%{}, [row("a")])
      {seen, [first]} = observe(seen, [completed("a", @t0 + 1)])
      {_, [second]} = observe(seen, [completed("a", @t0 + 2)])
      assert first.id != second.id
    end

    test "failure, approval and a question alert as their kinds" do
      {seen, []} = observe(%{}, [row("a")])

      failed = row("a", %{"latestRunId" => "r1", "status" => "failed"})
      assert {_, [%{kind: "failed"}]} = observe(seen, [failed])

      limited = Map.put(failed, "lastErrorClass", "usage_limit")
      assert {_, [%{kind: "failed"}]} = observe(seen, [limited])

      request = %{"id" => "rq", "kind" => "command", "createdAt" => iso(@t0 + 1)}
      approval = row("a", %{"pendingRuntimeRequest" => request})
      assert {_, [%{kind: "approval"}]} = observe(seen, [approval])

      question = row("a", %{"pendingRuntimeRequest" => %{request | "kind" => "user_input"}})
      assert {_, [%{kind: "input"}]} = observe(seen, [question])
    end

    # A row waiting on `requests`, newest first, as `{id, kind, at}`.
    defp waits(id, requests) do
      [newest | _] =
        requests =
        for {id, kind, at} <- requests, do: %{"id" => id, "kind" => kind, "createdAt" => iso(at)}

      row(id, %{"pendingRuntimeRequest" => newest, "pendingRuntimeRequests" => requests})
    end

    test "each request alerts once, whichever is answered first" do
      a = {"rq-a", "command", @t0 + 1}
      b = {"rq-b", "user_input", @t0 + 2}
      {seen, []} = observe(%{}, [row("a")])
      {seen, [%{kind: "approval"}]} = observe(seen, [waits("a", [a])])
      {seen, [%{kind: "input"}]} = observe(seen, [waits("a", [b, a])])
      assert {seen, []} = observe(seen, [waits("a", [a])])
      assert {_, []} = observe(seen, [waits("a", [b, a])])

      # Both seen at once: the newer hides the older, which is told once it shows.
      {seen, []} = observe(%{}, [row("a")])
      {seen, [%{kind: "input"}]} = observe(seen, [waits("a", [b, a])])
      assert {_, [%{kind: "approval"}]} = observe(seen, [waits("a", [a])])
    end

    test "a token refresh hides no request" do
      requests = [{"rq-b", "auth_refresh", @t0 + 2}, {"rq-a", "command", @t0 + 1}]
      {seen, []} = observe(%{}, [row("a")])
      assert {_, [%{kind: "approval"}]} = observe(seen, [waits("a", requests)])
    end

    test "archived, deleted and subagent threads do not alert" do
      {seen, []} = observe(%{}, [row("a"), row("b"), row("c")])

      rows = [
        completed("a", @t0 + 1, %{"archivedAt" => iso(@t0)}),
        completed("b", @t0 + 1, %{"deletedAt" => iso(@t0)}),
        completed("c", @t0 + 1, %{"lineage" => %{"relationshipToParent" => "subagent"}})
      ]

      assert Enum.map(rows, &thread/1) |> Enum.map(&(&1 && &1.archived)) == [true, nil, nil]
      assert {_, []} = observe(seen, rows)
    end
  end

  describe "a side chat" do
    # A side chat of thread `a`.
    defp aside(fields),
      do:
        Map.merge(
          row("c", %{"lineage" => %{"sideChat" => true, "parentThreadId" => "a"}}),
          fields
        )

    test "is told of as its thread, when it needs an approval or asks a question" do
      starter = thread(row("a"))
      {seen, []} = Alerts.observe(%{}, [starter], @t0)

      for {kind, told} <- [{"command", "approval"}, {"user_input", "input"}] do
        request = %{"id" => "rq", "kind" => kind, "createdAt" => iso(@t0 + 1)}
        asks = aside(%{"pendingRuntimeRequest" => request})
        assert Alerts.asks_user?(asks)

        assert {_, [%{kind: ^told, thread_id: "a", title: "Thread a"}]} =
                 Alerts.observe(seen, [Alerts.asking(starter, asks)], @t0)
      end
    end

    test "is not told of when its turn ends" do
      {seen, []} = observe(%{}, [aside(%{})])
      done = completed("c", @t0 + 1, %{"lineage" => aside(%{})["lineage"]})
      refute Alerts.asks_user?(done)
      assert {_, []} = observe(seen, [done])
    end
  end

  describe "a subagent that asks" do
    # A subagent of thread `a` with `request` pending, at work.
    defp child(request, fields \\ %{}) do
      lineage = %{"relationshipToParent" => "subagent", "parentThreadId" => "a"}

      row("c", %{
        "lineage" => lineage,
        "latestRunId" => "rc",
        "status" => "running",
        "pendingRuntimeRequest" =>
          Map.merge(%{"id" => "rq", "kind" => "command", "createdAt" => iso(@t0 + 1)}, request)
      })
      |> Map.merge(fields)
    end

    test "needs the user for an approval or a secret, not for a question" do
      assert Alerts.asks_user?(child(%{}))
      assert Alerts.asks_user?(child(%{"kind" => "user_input", "secret" => true}))
      refute Alerts.asks_user?(child(%{"kind" => "user_input"}))
      refute Alerts.asks_user?(child(%{"kind" => "auth_refresh"}))
      refute Alerts.asks_user?(child(%{}, %{"pendingRuntimeRequest" => nil}))
    end

    test "is left alone once it is gone, and for a secret once its work ended" do
      for gone <- ~w(archivedAt deletedAt movedTo),
          do: refute(Alerts.asks_user?(child(%{}, %{gone => iso(@t0)})))

      ended = %{"status" => "completed"}
      refute Alerts.asks_user?(child(%{"kind" => "user_input", "secret" => true}, ended))
      # A provider still waits on an approval.
      assert Alerts.asks_user?(child(%{}, ended))
    end

    test "is told once for each request, as the thread that started it" do
      starter = thread(completed("a", @t0 + 1))
      {seen, [_done]} = Alerts.observe(%{}, [starter], @t0)
      asking = Alerts.asking(starter, child(%{}))

      assert {seen, [due]} = Alerts.observe(seen, [asking], @t0)
      assert %{kind: "approval", key: "env:a", title: "Thread a", thread_id: "a"} = due
      # Neither that request again nor its starter's row says more.
      assert {seen, []} = Alerts.observe(seen, [asking, starter], @t0)

      again = Alerts.asking(starter, child(%{"id" => "rq2"}))
      assert {_, [%{id: id}]} = Alerts.observe(seen, [again], @t0)
      assert id != due.id
    end

    test "still needs the user for an approval while a later question waits" do
      a = %{"id" => "rq", "kind" => "command", "createdAt" => iso(@t0 + 1)}
      b = %{"id" => "rq2", "kind" => "user_input", "createdAt" => iso(@t0 + 2)}
      both = child(b, %{"pendingRuntimeRequests" => [b, a]})
      starter = thread(row("a"))
      {seen, [due]} = Alerts.observe(%{}, [Alerts.asking(starter, child(a))], @t0)

      assert Alerts.asks_user?(both)
      asking = Alerts.asking(starter, both)
      assert %{"phase" => "waiting_for_approval"} = Alerts.activity([asking], @t0 + 3)
      assert {seen, []} = Alerts.observe(seen, [asking], @t0)
      # Another approval is news, and the first is none again once that is answered.
      c = %{a | "id" => "rq3"}
      {seen, [%{id: id}]} = Alerts.observe(seen, [Alerts.asking(starter, child(c))], @t0)
      assert id != due.id
      assert {_, []} = Alerts.observe(seen, [Alerts.asking(starter, child(a))], @t0)
    end

    test "says nothing under an archived thread, or of what it asked before the MC started" do
      archived = thread(row("a", %{"archivedAt" => iso(@t0)}))
      assert {_, []} = Alerts.observe(%{}, [Alerts.asking(archived, child(%{}))], @t0)
      assert {_, []} = Alerts.observe(%{}, [Alerts.asking(thread(row("a")), child(%{}))], @t0 + 1)
    end

    test "has its starter's one row on the card, even when that is done" do
      done = thread(completed("a", @t0))
      secret = child(%{"kind" => "user_input", "secret" => true})
      card = Alerts.activity([done, Alerts.asking(done, secret)], @t0 + 1)

      assert %{"phase" => "waiting_for_input", "active" => true, "attentionCount" => 1} = card
      assert [%{"status" => "Input", "threadId" => "a", "title" => "Thread a"}] = card["rows"]
      assert Alerts.activity([done], @t0 + 1)["phase"] == "completed"
    end
  end

  describe "moves and new MCs" do
    test "a moved thread is the same thread: its record left behind says nothing" do
      {seen, []} = observe(%{}, [completed("a", @t0 + 1)], @t0 + 2)
      assert thread(completed("a", @t0 + 1, %{"movedTo" => "env-b"})) == nil
      moved = Alerts.thread("env-b", completed("a", @t0 + 1), "shop")
      assert {_, []} = Alerts.observe(seen, [moved], @t0)
    end

    test "a baseline remembers threads as they are, without alerts" do
      seen = Alerts.baseline(%{}, [thread(completed("a", @t0 + 5))])
      assert {seen, []} = observe(seen, [completed("a", @t0 + 5)])
      assert {_, [%{kind: "completed"}]} = observe(seen, [completed("a", @t0 + 6)])
    end
  end

  describe "startup (pingdotgg/t3code#13340)" do
    test "a thread first seen finished before the MC started is a baseline" do
      assert {seen, []} = observe(%{}, [completed("a", @t0 - :timer.hours(48))])
      # It does not alert later for the same run either.
      assert {_, []} = observe(seen, [completed("a", @t0 - :timer.hours(48))])
    end

    test "a thread first seen finished after the MC started alerts" do
      assert {_, [%{kind: "completed"}]} = observe(%{}, [completed("a", @t0 + 1)])
    end

    test "a request made before startup is no news when a later one hid it" do
      requests = [{"rq-b", "user_input", @t0 - 1}, {"rq-a", "command", @t0 - 2}]
      assert {seen, []} = observe(%{}, [waits("a", requests)])
      assert {_, []} = observe(seen, [waits("a", tl(requests))])
      # Nor when the MC that has it joined with it.
      seen = Alerts.baseline(%{}, [thread(waits("a", requests))])
      assert {_, []} = observe(seen, [waits("a", tl(requests))], @t0 - 10)
    end

    test "a request first seen alerts only when it was made after startup" do
      old = %{"id" => "rq", "kind" => "command", "createdAt" => iso(@t0 - 1)}
      assert {_, []} = observe(%{}, [row("a", %{"pendingRuntimeRequest" => old})])
      new = %{old | "createdAt" => iso(@t0 + 1)}

      assert {_, [%{kind: "approval"}]} =
               observe(%{}, [row("a", %{"pendingRuntimeRequest" => new})])
    end
  end

  describe "a thread's view" do
    # The alerts, those waiting and `seen` after `rows` are observed at `now`.
    defp settle({held, seen}, rows, now) do
      {seen, due} = observe(seen, rows)
      due = for d <- due, do: %{"id" => d.id, "kind" => d.kind, "threadId" => d.thread_id}
      {due, held, seen} = Alerts.settled(held, due, seen, now)
      {Enum.map(due, & &1["id"]), {held, seen}}
    end

    test "a finished turn waits for its thread to stay done, the rest does not" do
      {seen, []} = observe(%{}, [row("a"), row("b")])
      failed = Map.put(completed("b", @t0 + 1), "status", "failed")

      {now, waiting} = settle({%{}, seen}, [completed("a", @t0 + 1), failed], @t0)
      assert now == ["env:b:run:run-#{@t0 + 1}:failed"]
      assert {[], waiting} = settle(waiting, [], @t0 + 4_999)
      # It settles meanwhile, which changes nothing about it being done.
      settled = completed("a", @t0 + 1, %{"settledAt" => iso(@t0 + 2)})
      assert {[id], {held, _}} = settle(waiting, [settled], @t0 + 5_000)
      assert id == "env:a:done:#{@t0 + 1}"
      assert held == %{}
    end

    test "a thread that finishes again before that gets the later alert, once" do
      {seen, []} = observe(%{}, [row("a")])
      {[], waiting} = settle({%{}, seen}, [completed("a", @t0 + 1)], @t0)
      {[], waiting} = settle(waiting, [completed("a", @t0 + 3_000)], @t0 + 3_000)
      assert {[], waiting} = settle(waiting, [], @t0 + 5_000)
      assert {[id], waiting} = settle(waiting, [], @t0 + 8_000)
      assert id == "env:a:done:#{@t0 + 3_000}"
      assert {[], _} = settle(waiting, [], @t0 + 60_000)
    end

    test "a next run that is taken back leaves the finished turn to be told" do
      {seen, []} = observe(%{}, [row("a")])
      queued = %{"latestRunId" => "run-2", "status" => "queued"}
      {[], waiting} = settle({%{}, seen}, [completed("a", @t0 + 1)], @t0)
      assert {[], {held, _} = waiting} = settle(waiting, [row("a", queued)], @t0 + 1_000)
      assert held == %{}
      {[], waiting} = settle(waiting, [completed("a", @t0 + 1)], @t0 + 2_000)
      assert {["env:a:done:" <> _], waiting} = settle(waiting, [], @t0 + 7_000)

      # Not one that was told, nor one archived while it waited.
      {[], waiting} = settle(waiting, [row("a", queued)], @t0 + 8_000)
      assert {[], {held, _}} = settle(waiting, [completed("a", @t0 + 1)], @t0 + 9_000)
      assert held == %{}

      archived = completed("b", @t0 + 1, %{"archivedAt" => iso(@t0 + 2)})
      {seen, []} = observe(%{}, [row("b")])
      {[], waiting} = settle({%{}, seen}, [completed("b", @t0 + 1)], @t0)
      {[], waiting} = settle(waiting, [archived], @t0 + 1_000)
      assert {[], {held, _}} = settle(waiting, [completed("b", @t0 + 1)], @t0 + 2_000)
      assert held == %{}
    end

    test "a long title is clipped" do
      long = String.duplicate("x", 300)
      assert String.length(thread(row("a", %{"title" => long})).title) == 120
    end
  end

  describe "the activity card" do
    test "orders attention, failed, working, then done, and counts all rows" do
      request = %{"id" => "rq", "kind" => "command", "createdAt" => iso(@t0)}

      threads =
        Enum.map(
          [
            completed("done", @t0),
            row("work", %{"latestRunId" => "r", "status" => "running"}),
            row("fail", %{"latestRunId" => "r", "status" => "failed"}),
            row("ask", %{"pendingRuntimeRequest" => request}),
            row("idle")
          ],
          &thread/1
        )

      card = Alerts.activity(threads, @t0 + 1)

      assert Enum.map(card["rows"], & &1["status"]) == ~w(Approval Failed Working Done)
      assert card["phase"] == "waiting_for_approval"
      assert card["active"]
      assert card["activeCount"] == 2
      assert card["attentionCount"] == 1
      assert card["expiresAt"] == @t0 + 1 + :timer.hours(2)
      assert Alerts.refresh_at(card) == @t0 + 1 + :timer.hours(1)
    end

    test "finished rows stay 15 minutes and the card then has none" do
      threads = [thread(completed("a", @t0))]
      card = Alerts.activity(threads, @t0 + 1)
      refute card["active"]
      assert Alerts.refresh_at(card) == nil
      assert card["expiresAt"] == @t0 + :timer.minutes(15)
      assert Alerts.next_expiry(threads, @t0 + 1) == @t0 + :timer.minutes(15)
      assert Alerts.activity(threads, @t0 + :timer.minutes(15)) == nil
    end
  end
end
