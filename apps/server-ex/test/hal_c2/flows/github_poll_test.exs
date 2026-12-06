defmodule HalC2.Flows.GitHubPollTest do
  # How a look reads GitHub: later pages, the page cap, ETags and the item a
  # comment needs. The scenarios in features/flows/flows.feature cover what a
  # flow hears; their fake never fills a page or answers a 304.
  use ExUnit.Case, async: false

  alias HalC2.{Flows, ScheduledTasks, StreamState, Streams}
  alias HalC2.Flows.GitHubPoll

  @moduletag :tmp_dir
  @moduletag capture_log: true

  # The flows listen from @joined; everything the fake answers happens after it.
  @joined 1_767_225_600
  @repo "acme/widgets"

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    # Only the tests' polls ask GitHub.
    Application.put_env(:hal_c2, :flow_github_poll_ms, 3_600_000)

    {:ok, clock} = Agent.start_link(fn -> @joined end)

    Application.put_env(:hal_c2, :flow_github_clock, fn ->
      DateTime.from_unix!(Agent.get(clock, & &1))
    end)

    {:ok, github} =
      Agent.start_link(fn -> %{answers: %{}, asked: [], down: MapSet.new(), on_ask: nil} end)

    # Answers only acme/widgets; another repository lists nothing, and one
    # down answers an error. `on_ask` runs as an endpoint is asked, outside the
    # fake's own state, for a test to change the world mid-look.
    Application.put_env(:hal_c2, :flow_github_api, fn repo, endpoint, etag ->
      {answer, on_ask} =
        Agent.get_and_update(github, fn state ->
          state = %{state | asked: state.asked ++ [{endpoint, etag}]}

          answer =
            cond do
              repo["name"] in state.down -> {:error, "GitHub is down"}
              repo["owner"] <> "/" <> repo["name"] != @repo -> {:ok, []}
              true -> answer(state.answers, endpoint, etag)
            end

          {{answer, state.on_ask}, state}
        end)

      if on_ask, do: on_ask.(ask(endpoint))
      answer
    end)

    on_exit(fn ->
      for key <- [:flow_github_api, :flow_github_clock, :flow_github_poll_ms],
          do: Application.delete_env(:hal_c2, key)
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(Streams)
    start_supervised!(ScheduledTasks)
    start_supervised!(Flows.Supervisor)
    %{github: github, clock: clock}
  end

  # An answer is looked up by what the endpoint reads (issues, comments, events,
  # or issue/<n>) and its page, and is either rows, `{rows, etag}` (a 304 when
  # asked with that etag), `{:error, reason}` or absent (an empty list). Rows
  # under `{what, :all}` are paged as GitHub would, a hundred at a time, and
  # `{:tagged, rows}` there gives each page the ETag of what it lists.
  defp answer(answers, endpoint, etag) do
    {what, page} = ask(endpoint)

    case Map.get(answers, {what, :all}) do
      nil ->
        case Map.get(answers, {what, page}, []) do
          {_rows, ^etag} when etag != nil -> :not_modified
          {:error, _} = error -> error
          {rows, tag} -> {:ok, rows, tag}
          rows -> {:ok, rows}
        end

      {:tagged, all} ->
        rows = all |> Enum.drop((page - 1) * 100) |> Enum.take(100)
        tag = "\"#{:erlang.phash2(rows)}\""
        if tag == etag, do: :not_modified, else: {:ok, rows, tag}

      all ->
        {:ok, all |> Enum.drop((page - 1) * 100) |> Enum.take(100)}
    end
  end

  defp ask(endpoint) do
    path = endpoint |> String.split("?") |> hd()

    page =
      case Regex.run(~r/[?&]page=(\d+)/, endpoint) do
        [_, page] -> String.to_integer(page)
        _ -> 1
      end

    what =
      cond do
        String.ends_with?(path, "/issues/comments") ->
          :comments

        String.ends_with?(path, "/issues/events") ->
          :events

        String.ends_with?(path, "/issues") ->
          :issues

        match = Regex.run(~r{/issues/(\d+)$}, path) ->
          {:issue, String.to_integer(List.last(match))}
      end

    {what, page}
  end

  defp github(github, answers), do: Agent.update(github, &%{&1 | answers: answers})
  defp on_ask(github, fun), do: Agent.update(github, &%{&1 | on_ask: fun})
  defp down(github, names), do: Agent.update(github, &%{&1 | down: MapSet.new(names)})
  defp tick(clock, seconds), do: Agent.update(clock, &(&1 + seconds))

  defp asked(github, what) do
    for {endpoint, etag} <- Agent.get(github, & &1.asked),
        match?({^what, _}, ask(endpoint)),
        do: {elem(ask(endpoint), 1), etag}
  end

  defp pages(github, what), do: Enum.map(asked(github, what), &elem(&1, 0))

  defp forget(github), do: Agent.update(github, &%{&1 | asked: []})

  # A flow turned on, whose GitHub trigger on @repo feeds a state writer.
  defp flow(config) do
    {:ok, %{"id" => flow_id}} = Flows.create("Triage #{System.unique_integer([:positive])}")
    trigger = trigger(flow_id, config)

    {:ok, writer} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => "state.write",
        "position" => %{"x" => 300, "y" => 0}
      })

    {:ok, _} =
      Flows.connect(%{
        "flowId" => flow_id,
        "from" => %{"nodeId" => trigger, "port" => "text"},
        "to" => %{"nodeId" => writer["id"], "port" => "value"}
      })

    {:ok, _} = Flows.set_enabled(flow_id, true)
    flow_id
  end

  defp trigger(flow_id, config) do
    {:ok, trigger} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => "trigger.github",
        "position" => %{"x" => 0, "y" => 0},
        "config" => Map.put_new(config, "repository", @repo)
      })

    trigger["id"]
  end

  defp trigger_of(flow_id) do
    Flows.graph(Streams.state(Flows.stream_id(flow_id))).nodes
    |> Map.values()
    |> Enum.find(&(&1["type"] == "trigger.github"))
    |> Map.fetch!("id")
  end

  # The receipt keys of the flow's runs, without the node each names.
  defp heard(flow_id) do
    for run <- StreamState.list(Streams.state(Flows.stream_id(flow_id)), "flowRun"),
        do: String.replace(run["trigger"]["key"], ~r/^github:[^:]+:/, "github:")
  end

  defp at(seconds), do: DateTime.from_unix!(@joined + seconds) |> DateTime.to_iso8601()

  defp item(number, labels \\ [], created \\ -3600) do
    %{
      "number" => number,
      "title" => "Item #{number}",
      "html_url" => "https://github.com/#{@repo}/issues/#{number}",
      "state" => "open",
      "labels" => Enum.map(labels, &%{"name" => &1}),
      "user" => %{"login" => "dana"},
      "created_at" => at(created),
      "updated_at" => at(max(created, 60))
    }
  end

  # An issue event a trigger never hears: it fills a page and moves nothing.
  defp closed(id, at \\ 60), do: %{"id" => id, "event" => "closed", "created_at" => at(at)}

  defp labelled(id, number, label, at \\ 60, created \\ -3600) do
    %{
      "id" => id,
      "event" => "labeled",
      "label" => %{"name" => label},
      "issue" => item(number, [label], created),
      "created_at" => at(at)
    }
  end

  defp comment(id, number, at \\ 60) do
    %{
      "id" => id,
      "body" => "A comment",
      "issue_url" => "https://api.github.com/repos/#{@repo}/issues/#{number}",
      "user" => %{"login" => "dana"},
      "created_at" => at(at),
      "updated_at" => at(at)
    }
  end

  defp key(number, kind, id \\ []),
    do: Enum.join(["github:github.com/#{@repo}", number, kind | List.wrap(id)], ":")

  test "a look reads past a full page while every row on it is new", %{github: github} do
    flow_id = flow(%{"label" => "bug"})
    :ok = GitHubPoll.poll_now()

    github(github, %{
      {:events, 1} => [labelled(2100, 1, "bug") | Enum.map(2099..2001//-1, &closed/1)],
      {:events, 2} => [labelled(2000, 2, "bug")]
    })

    :ok = GitHubPoll.poll_now()

    assert pages(github, :events) == [1, 1, 2]

    assert Enum.sort(heard(flow_id)) ==
             Enum.sort([key(1, "labelled", 2100), key(2, "labelled", 2000)])
  end

  # Regression: only the labels heard moved the events cursor, so a repository
  # busy with other issue events read every page of them on every look.
  # A row read before ten minutes before the newest one read is one no row
  # GitHub shows late can be below.
  test "a look stops at a page holding an event it has read", %{github: github} do
    flow_id = flow(%{"label" => "bug"})
    :ok = GitHubPoll.poll_now()
    github(github, %{{:events, 1} => [closed(1000, 700), closed(999)]})
    :ok = GitHubPoll.poll_now()
    forget(github)

    github(github, %{
      {:events, 1} => Enum.map(1098..1000//-1, &closed(&1, 700)) ++ [closed(999)],
      {:events, 2} => [labelled(998, 1, "bug")]
    })

    # Page 2 is asked once only to find it lists nothing newer than page 1.
    :ok = GitHubPoll.poll_now()
    assert pages(github, :events) == [1, 2]
    assert heard(flow_id) == []
  end

  # Regression: the cursor passed every event of the five pages read, so the
  # sixth page's were never read.
  # Regression: a look carried on at the page after where the last one stopped,
  # so a row deleted above shifted the next unread row onto a page already read.
  test "a row deleted above where a look stopped hides none below it", %{github: github} do
    flow_id = flow(%{"label" => "bug"})
    :ok = GitHubPoll.poll_now()
    forget(github)

    # Six pages of new events; the bug is the first row of the sixth.
    events =
      for id <- 10_000..9_401//-1,
          do: if(id == 9_500, do: labelled(id, 2, "bug"), else: closed(id))

    github(github, %{{:events, :all} => events})
    :ok = GitHubPoll.poll_now()
    assert pages(github, :events) == [1, 2, 3, 4, 5]
    assert heard(flow_id) == []
    forget(github)

    # Thirty events above it go, so the bug moves up onto the fifth page.
    github(github, %{{:events, :all} => Enum.reject(events, &(&1["id"] in 9_700..9_671//-1))})
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(2, "labelled", 9_500)]
  end

  # Regression: a look carried on one page before where the last one stopped, so
  # more than a page of rows deleted above shifted the unread ones past it, and
  # the short page it found there ended the range.
  test "more than a page deleted above where a look stopped hides none below it",
       %{github: github} do
    flow_id = flow(%{"label" => "bug"})
    :ok = GitHubPoll.poll_now()
    forget(github)

    # Six pages of new events; the bug is the first row of the sixth.
    events =
      for id <- 10_000..9_401//-1,
          do: if(id == 9_500, do: labelled(id, 2, "bug"), else: closed(id))

    github(github, %{{:events, :all} => events})
    :ok = GitHubPoll.poll_now()
    assert pages(github, :events) == [1, 2, 3, 4, 5]
    forget(github)

    # 150 events above it go, so the bug moves up onto the fourth page and the
    # fifth holds only the last 50 unread ones.
    github(github, %{{:events, :all} => Enum.reject(events, &(&1["id"] in 9_700..9_551//-1))})
    :ok = GitHubPoll.poll_now()

    assert pages(github, :events) == [5, 4, 5]
    assert heard(flow_id) == [key(2, "labelled", 9_500)]
  end

  test "a look reads at most five pages, and the next reads on from there",
       %{github: github} do
    flow_id = flow(%{"label" => "bug"})
    :ok = GitHubPoll.poll_now()
    forget(github)

    # Six pages of new events, minutes apart: a bug on the fifth and on the
    # sixth.
    at = &((&1 - 9_000) * 100)

    events =
      for id <- 10_000..9_401//-1 do
        case id do
          9_600 -> labelled(id, 1, "bug", at.(id))
          9_500 -> labelled(id, 2, "bug", at.(id))
          _ -> closed(id, at.(id))
        end
      end

    github(github, %{{:events, :all} => events})
    :ok = GitHubPoll.poll_now()

    assert pages(github, :events) == [1, 2, 3, 4, 5]
    assert heard(flow_id) == [key(1, "labelled", 9_600)]
    forget(github)

    # Fifty more come in on top, so every page shifts down by half of one.
    newer =
      for id <- 10_050..10_001//-1,
          do: if(id == 10_040, do: labelled(id, 3, "bug", at.(id)), else: closed(id, at.(id)))

    github(github, %{{:events, :all} => newer ++ events})
    :ok = GitHubPoll.poll_now()

    assert pages(github, :events) == [5, 6, 7]
    assert Enum.sort(heard(flow_id)) == [key(1, "labelled", 9_600), key(2, "labelled", 9_500)]
    forget(github)

    # The range read whole, the next look starts at the top again, and asks the
    # page after the full one it ends on to find it lists nothing newer.
    :ok = GitHubPoll.poll_now()
    assert pages(github, :events) == [1, 2]
    assert key(3, "labelled", 10_040) in heard(flow_id)
    assert length(heard(flow_id)) == 3
  end

  # Regression: a first look read one page, so a label on its second was behind
  # the cursor it set.
  test "a first look pages back to when its nodes were armed", %{github: github} do
    flow_id = flow(%{"label" => "bug"})

    github(github, %{
      {:events, 1} => Enum.map(2000..1901//-1, &closed/1),
      {:events, 2} => [
        labelled(1900, 1, "bug", 30),
        # Put on before the flow was armed: read, not heard.
        labelled(1899, 2, "bug", -30),
        closed(1898, -700)
      ]
    })

    :ok = GitHubPoll.poll_now()

    assert pages(github, :events) == [1, 2]
    assert heard(flow_id) == [key(1, "labelled", 1900)]
  end

  # The paging and cursor rest on GitHub listing issue events newest first; an
  # order that is not would quietly stop labels, so the flow says so instead.
  test "issue events listed oldest first show on the flow", %{github: github} do
    flow_id = flow(%{"label" => "bug"})
    :ok = GitHubPoll.poll_now()

    github(github, %{{:events, 1} => [closed(5001), labelled(5002, 1, "bug")]})
    :ok = GitHubPoll.poll_now()

    assert Flows.get(flow_id)["triggerError"] =~ "oldest first"
    assert heard(flow_id) == []

    github(github, %{{:events, 1} => [labelled(5002, 1, "bug"), closed(5001)]})
    :ok = GitHubPoll.poll_now()

    assert Flows.get(flow_id)["triggerError"] == nil
    assert heard(flow_id) == [key(1, "labelled", 5002)]
  end

  test "a 304 starts nothing and its ETag is asked with again", %{github: github} do
    flow_id = flow(%{})

    github(github, %{
      {:issues, 1} => {[], "\"issues-1\""},
      {:comments, 1} => {[], "\"comments-1\""},
      {:events, 1} => {[], "\"events-1\""}
    })

    :ok = GitHubPoll.poll_now()
    assert [{1, nil}] = asked(github, :issues)
    forget(github)

    # GitHub answers 304 to its ETags, whatever it would list without them.
    github(github, %{
      {:issues, 1} => {[item(1)], "\"issues-1\""},
      {:comments, 1} => {[comment(3001, 1)], "\"comments-1\""},
      {:events, 1} => {[labelled(4001, 1, "bug")], "\"events-1\""}
    })

    :ok = GitHubPoll.poll_now()
    :ok = GitHubPoll.poll_now()

    assert asked(github, :issues) == [{1, "\"issues-1\""}, {1, "\"issues-1\""}]
    assert asked(github, :comments) == [{1, "\"comments-1\""}, {1, "\"comments-1\""}]
    assert asked(github, :events) == [{1, "\"events-1\""}, {1, "\"events-1\""}]
    assert heard(flow_id) == []

    # A new answer, a new ETag: what it lists starts the flow.
    opened = Map.put(item(1), "created_at", at(60))
    github(github, %{{:issues, 1} => {[opened], "\"issues-2\""}})
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(1, "opened")]
  end

  # Regression: a first page's ETag was kept when the look read on past it, so
  # a 304 for it hid a comment GitHub showed late on the second.
  test "a comment shown late on a second page is heard though the first is unchanged",
       %{github: github} do
    flow_id = flow(%{"events" => ["commented"], "label" => "bug"})
    :ok = GitHubPoll.poll_now()

    # 149 comments within ten minutes of each other, on an item no node hears.
    comments = for id <- 3150..3001//-1, id != 3040, do: comment(id, 7)
    issues = %{{{:issue, 7}, 1} => item(7), {{:issue, 8}, 1} => item(8, ["bug"])}
    github(github, Map.put(issues, {:comments, :all}, {:tagged, comments}))
    # The second look asks from the newest comment, as every one after it will.
    :ok = GitHubPoll.poll_now()
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == []
    forget(github)

    # One more, on a bug, shows on the second page; the first lists as it did.
    late = comments |> Enum.split(110) |> then(fn {a, b} -> a ++ [comment(3040, 8)] ++ b end)
    github(github, Map.put(issues, {:comments, :all}, {:tagged, late}))
    :ok = GitHubPoll.poll_now()

    assert pages(github, :comments) == [1, 2]
    assert heard(flow_id) == [key(8, "commented", 3040)]
  end

  # Regression: a range carried on stepped back to the first page, past rows
  # deleted above, and kept its ETag, though what it lists newer than the range
  # was left for the next look; that look's 304 left it for good.
  test "an event above a range carried on back to the first page is heard",
       %{github: github} do
    flow_id = flow(%{"label" => "bug"})
    :ok = GitHubPoll.poll_now()
    forget(github)

    events = for id <- 10_000..9_401//-1, do: closed(id)
    github(github, %{{:events, :all} => {:tagged, events}})
    :ok = GitHubPoll.poll_now()
    assert pages(github, :events) == [1, 2, 3, 4, 5]

    # The five pages read go, and a bug is put on at the top.
    github(github, %{
      {:events, :all} => {:tagged, [labelled(10_001, 2, "bug") | Enum.drop(events, 500)]}
    })

    # The range steps back to the first page and reads on until it is whole.
    for _ <- 1..3, do: :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(2, "labelled", 10_001)]
  end

  test "a comment's item is asked for only when a node hears comments", %{github: github} do
    opened_only = flow(%{"events" => ["opened"]})
    :ok = GitHubPoll.poll_now()

    github(github, %{{:comments, 1} => [comment(3001, 7)], {{:issue, 7}, 1} => item(7)})
    :ok = GitHubPoll.poll_now()

    assert asked(github, {:issue, 7}) == []
    assert heard(opened_only) == []

    comments = flow(%{"events" => ["commented"]})
    :ok = GitHubPoll.poll_now()
    github(github, %{{:comments, 1} => [comment(3002, 7)], {{:issue, 7}, 1} => item(7)})
    :ok = GitHubPoll.poll_now()

    assert [_] = asked(github, {:issue, 7})
    assert [_] = heard(comments)
  end

  # Regression: an item GitHub would not send was taken as a bare one, so a
  # node waiting for a label never heard the comment, and the look moved on.
  test "a comment whose item cannot be read is heard once it can", %{github: github} do
    flow_id = flow(%{"events" => ["commented"], "label" => "bug"})
    :ok = GitHubPoll.poll_now()

    github(github, %{
      {:comments, 1} => [comment(3001, 7)],
      {{:issue, 7}, 1} => {:error, "GitHub is busy"}
    })

    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == []
    assert Flows.get(flow_id)["triggerError"] =~ "#7"

    github(github, %{{:comments, 1} => [comment(3001, 7)], {{:issue, 7}, 1} => item(7, ["bug"])})
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(7, "commented", 3001)]
    assert Flows.get(flow_id)["triggerError"] == nil
  end

  # Regression: a label put on just after its item opened without it was taken
  # as one the item opened with, and answered the opening's run.
  test "a label put on just after its item opened without it starts its own run",
       %{github: github} do
    flow_id = flow(%{})
    :ok = GitHubPoll.poll_now()

    github(github, %{{:issues, 1} => [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(1, "opened")]

    github(github, %{{:events, 1} => [labelled(5001, 1, "bug", 63, 60)]})
    :ok = GitHubPoll.poll_now()

    assert Enum.sort(heard(flow_id)) == [key(1, "labelled", 5001), key(1, "opened")]
  end

  # Regression: a label put on five seconds after the opening, still on the item
  # when it was read, was taken as one the item opened with. GitHub reports
  # those within four seconds.
  test "a label put on seconds after an opening, read with it, starts its own run",
       %{github: github} do
    flow_id = flow(%{})
    :ok = GitHubPoll.poll_now()

    github(github, %{
      {:issues, 1} => [item(1, ["bug"], 60)],
      {:events, 1} => [labelled(5001, 1, "bug", 65, 60)]
    })

    :ok = GitHubPoll.poll_now()
    assert Enum.sort(heard(flow_id)) == [key(1, "labelled", 5001), key(1, "opened")]
  end

  # A label its item opened with answers the opening's run, heard after it or
  # before it.
  test "a label an item opened with starts no run of its own", %{github: github} do
    flow_id = flow(%{})
    :ok = GitHubPoll.poll_now()

    github(github, %{{:issues, 1} => [item(1, ["bug"], 60)]})
    :ok = GitHubPoll.poll_now()
    github(github, %{{:events, 1} => [labelled(5001, 1, "bug", 61, 60)]})
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(1, "opened")]

    github(github, %{{:events, 1} => [labelled(5002, 2, "bug", 61, 60)]})
    :ok = GitHubPoll.poll_now()
    github(github, %{{:issues, 1} => [item(2, ["bug"], 60)]})
    :ok = GitHubPoll.poll_now()
    assert Enum.sort(heard(flow_id)) == [key(1, "opened"), key(2, "labelled", 5002)]
  end

  # Regression: a Live that did not answer lost the event, as the cursor moved
  # past it; delivered again, it answers the run its first try started.
  test "an event its flow did not take is delivered again, and starts one run",
       %{github: github} do
    flow_id = flow(%{})
    :ok = GitHubPoll.poll_now()
    [{live, _}] = Registry.lookup(HalC2.Flows.Registry, flow_id)

    github(github, %{{:issues, 1} => [item(1, [], 60)]})
    :ok = :sys.suspend(live)
    :ok = GitHubPoll.poll_now()

    assert Flows.get(flow_id)["triggerError"] =~ "Could not start the flow"
    # The Live takes the first try as it wakes; the second answers its run.
    :ok = :sys.resume(live)
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(1, "opened")]
    assert Flows.get(flow_id)["triggerError"] == nil
  end

  # Regression: the receipt key named no node, so the second trigger of a flow
  # on the same repository found the first's receipt and never started.
  test "two GitHub triggers of one flow each run their own branch", %{github: github} do
    {:ok, %{"id" => flow_id}} = Flows.create("Triage twice")

    for {key, y} <- [{"first", 0}, {"second", 200}] do
      trigger = trigger(flow_id, %{})

      {:ok, writer} =
        Flows.add_node(%{
          "flowId" => flow_id,
          "type" => "state.write",
          "position" => %{"x" => 300, "y" => y},
          "config" => %{"key" => key}
        })

      {:ok, _} =
        Flows.connect(%{
          "flowId" => flow_id,
          "from" => %{"nodeId" => trigger, "port" => "text"},
          "to" => %{"nodeId" => writer["id"], "port" => "value"}
        })
    end

    {:ok, _} = Flows.set_enabled(flow_id, true)
    :ok = GitHubPoll.poll_now()
    HalC2.Streams.Server.subscribe(Flows.stream_id(flow_id), self())

    github(github, %{{:issues, 1} => [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(1, "opened"), key(1, "opened")]
    assert await_ended(flow_id, 2) |> Enum.map(& &1["status"]) == ~w(completed completed)
    assert %{"first" => text, "second" => text} = HalC2.Flows.State.read(flow_id)
    assert text =~ "Item 1"
  end

  # The flow's runs once `count` of them have ended, woken by its stream.
  defp await_ended(flow_id, count) do
    await_runs(flow_id, &(length(ended(&1)) >= count)) |> ended()
  end

  # The flow's runs once `done?` holds of them, woken by its stream.
  defp await_runs(flow_id, done?) do
    runs = StreamState.list(Streams.state(Flows.stream_id(flow_id)), "flowRun")

    if done?.(runs) do
      runs
    else
      assert_receive {:hal_c2_stream, _, _}, 10_000
      await_runs(flow_id, done?)
    end
  end

  defp ended(runs), do: Enum.filter(runs, &(&1["status"] in ~w(completed failed cancelled)))

  # Regression: a label put on within seconds of the opening was taken as
  # one the opening carried, even when this node had not heard the opening.
  test "a label put on just after an opening the node did not hear starts it",
       %{github: github} do
    flow_id = flow(%{"label" => "bug"})
    :ok = GitHubPoll.poll_now()

    github(github, %{{:issues, 1} => [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == []

    github(github, %{{:events, 1} => [labelled(5001, 1, "bug", 63, 60)]})
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(1, "labelled", 5001)]
  end

  test "an item opened with a label starts a node waiting for it once", %{github: github} do
    flow_id = flow(%{"label" => "bug"})
    :ok = GitHubPoll.poll_now()

    github(github, %{
      {:issues, 1} => [item(1, ["bug"], 60)],
      {:events, 1} => [labelled(5001, 1, "bug", 61, 60)]
    })

    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(1, "opened")]
  end

  # Regression: a look that read one repository cleared the warning another
  # repository of the same flow had just set.
  test "a flow shows a repository that fails while another answers", %{github: github} do
    flow_id = flow(%{"repository" => "acme/apples"})
    trigger(flow_id, %{})
    down(github, ["apples"])

    :ok = GitHubPoll.poll_now()
    assert Flows.get(flow_id)["triggerError"] =~ "acme/apples"

    down(github, [])
    :ok = GitHubPoll.poll_now()
    assert Flows.get(flow_id)["triggerError"] == nil
  end

  # Regression: an Enterprise host gh knows of no kind for was gated on the
  # plugin of that kind (none), so gh ran with the github plugin off.
  test "the github plugin off stops a look at any host", %{github: github} do
    flow_id = flow(%{"repository" => "ghe.corp.example/acme/widgets"})
    Application.put_env(:hal_c2, :settings_check_ms, nil)
    Application.put_env(:hal_c2, :bundled_plugins, [])
    Application.put_env(:hal_c2, :bundled_packages, ["github"])

    Application.put_env(
      :hal_c2,
      :bundled_packages_dir,
      Path.expand("../../../../../plugins", __DIR__)
    )

    on_exit(fn ->
      for key <- [:settings_check_ms, :bundled_plugins, :bundled_packages, :bundled_packages_dir],
          do: Application.delete_env(:hal_c2, key)
    end)

    start_supervised!(HalC2.Settings)
    start_supervised!(HalC2.Plugins)
    {:ok, _} = HalC2.Plugins.handle("disable", %{"id" => "github"})

    :ok = GitHubPoll.poll_now()

    assert Agent.get(github, & &1.asked) == []
    assert Flows.get(flow_id)["triggerError"] =~ "plugin is turned off"
  end

  # Regression: a flow whose Live was gone when it was turned off kept its
  # place in the watch, and turned on again heard what happened while it was off.
  test "a flow turned off and on again hears only from then", %{github: github, clock: clock} do
    flow_id = flow(%{})
    :ok = GitHubPoll.poll_now()

    [{live, _}] = Registry.lookup(HalC2.Flows.Registry, flow_id)
    ref = Process.monitor(live)
    Process.exit(live, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}
    {:ok, _} = Flows.set_enabled(flow_id, false)

    # One opened while it was off, one in the very second it is turned on.
    github(github, %{{:issues, 1} => [item(2, [], 120), item(1, [], 60)]})
    tick(clock, 120)
    {:ok, _} = Flows.set_enabled(flow_id, true)
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(2, "opened")]
  end

  # Regression: a look already reading when a node was pointed at another
  # repository still started it with what the first one said.
  test "a node pointed elsewhere mid-look does not hear the repository it left",
       %{github: github} do
    flow_id = flow(%{"events" => ["commented"]})
    node_id = trigger_of(flow_id)
    :ok = GitHubPoll.poll_now()

    github(github, %{{:comments, 1} => [comment(3001, 7)], {{:issue, 7}, 1} => item(7)})

    on_ask(github, fn
      {{:issue, 7}, _} ->
        {:ok, _} =
          Flows.update_node(%{
            "flowId" => flow_id,
            "nodeId" => node_id,
            "config" => %{"repository" => "acme/gadgets"}
          })

      _ ->
        :ok
    end)

    :ok = GitHubPoll.poll_now()
    on_ask(github, nil)
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == []
  end

  # Regression: an arm was its repository and the second it was armed, so a node
  # pointed elsewhere and back within that second, mid-look, held an arm equal to
  # the one the look read under, and was started under the settings it had left.
  test "a node pointed elsewhere and back within a second hears under its new settings",
       %{github: github} do
    flow_id = flow(%{"events" => ["commented"]})
    node_id = trigger_of(flow_id)
    :ok = GitHubPoll.poll_now()

    github(github, %{{:comments, 1} => [comment(3001, 7)], {{:issue, 7}, 1} => item(7)})

    on_ask(github, fn
      {{:issue, 7}, _} ->
        for config <- [
              %{"repository" => "acme/gadgets", "events" => ["commented"]},
              %{"repository" => @repo, "events" => ["opened"]}
            ] do
          {:ok, _} =
            Flows.update_node(%{"flowId" => flow_id, "nodeId" => node_id, "config" => config})
        end

      _ ->
        :ok
    end)

    :ok = GitHubPoll.poll_now()
    on_ask(github, nil)
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == []
  end

  # Regression: a node's settings changed mid-look kept its arm, so the look
  # started it for what only its old settings heard.
  test "a node whose settings change mid-look hears under the new ones", %{github: github} do
    flow_id = flow(%{"events" => ["commented"]})
    node_id = trigger_of(flow_id)
    :ok = GitHubPoll.poll_now()

    github(github, %{{:comments, 1} => [comment(3001, 7)], {{:issue, 7}, 1} => item(7)})

    on_ask(github, fn
      {{:issue, 7}, _} ->
        {:ok, _} =
          Flows.update_node(%{
            "flowId" => flow_id,
            "nodeId" => node_id,
            "config" => %{"repository" => @repo, "events" => ["opened"]}
          })

      _ ->
        :ok
    end)

    :ok = GitHubPoll.poll_now()
    on_ask(github, nil)
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == []
  end

  # Regression: a node armed while a look was reading joined after it, from
  # the look's moment, and what happened in between was never heard.
  test "a node armed while a look reads hears from when it was armed",
       %{github: github, clock: clock} do
    flow(%{"events" => ["opened"]})
    :ok = GitHubPoll.poll_now()
    me = self()

    on_ask(github, fn
      {:events, 1} ->
        tick(clock, 30)
        send(me, {:armed, flow(%{"label" => "bug"})})

      _ ->
        :ok
    end)

    github(github, %{{:events, 1} => [labelled(5001, 1, "bug", 45)]})
    :ok = GitHubPoll.poll_now()
    assert_received {:armed, late}

    assert heard(late) == [key(1, "labelled", 5001)]
  end

  # Regression (found by prop/hal_c2/flow_github_prop_test.exs): a look while a
  # flow's Live was down (the flows restarting, or it crashed) moved the cursor
  # past what happened, and the flow, armed again from the same moment, never
  # heard it.
  test "a flow whose Live is down hears what happened meanwhile", %{github: github} do
    flow_id = flow(%{})
    :ok = GitHubPoll.poll_now()

    [{live, _}] = Registry.lookup(HalC2.Flows.Registry, flow_id)
    ref = Process.monitor(live)
    Process.exit(live, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}

    github(github, %{{:issues, 1} => [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(1, "opened")]
  end

  # Regression (found by prop/hal_c2/flow_github_prop_test.exs): a flow turned on
  # while its Live was going from when it was off (a run by hand, or the flows
  # starting as it was turned off) was never armed, and heard nothing.
  test "a flow turned on while its Live is going is armed", %{github: github} do
    flow_id = flow(%{})
    {:ok, _} = Flows.set_enabled(flow_id, false)
    HalC2.Flows.Live.ensure(flow_id)
    {:ok, _} = Flows.set_enabled(flow_id, true)

    github(github, %{{:issues, 1} => [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(1, "opened")]
  end

  # Regression: a flow turned off and at once on again was left as the turning
  # off reached its Live, after the turning on had: on, and armed for nothing.
  test "a flow turned off and on at once is left on and armed", %{github: github} do
    flow_id = flow(%{})
    :ok = GitHubPoll.poll_now()
    [{live, _}] = Registry.lookup(HalC2.Flows.Registry, flow_id)

    # The Live takes neither turn until both have asked it, off first.
    :ok = :sys.suspend(live)
    :erlang.trace(live, true, [:receive])
    off = Task.async(fn -> Flows.set_enabled(flow_id, false) end)
    assert_receive {:trace, ^live, :receive, {:"$gen_call", _, _}}, 5_000
    on = Task.async(fn -> Flows.set_enabled(flow_id, true) end)
    assert_receive {:trace, ^live, :receive, {:"$gen_call", _, _}}, 5_000
    :erlang.trace(live, false, [:receive])
    :ok = :sys.resume(live)
    {:ok, _} = Task.await(off)
    {:ok, _} = Task.await(on)

    github(github, %{{:issues, 1} => [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()

    assert Flows.get(flow_id)["enabled"]
    assert heard(flow_id) == [key(1, "opened")]
  end

  # Regression: the poller remembered what it had shown each flow, so a flow
  # turned off, which clears its warning, and on again never showed it again.
  test "a flow turned off and on again shows its trigger's warning again", %{github: github} do
    flow_id = flow(%{"label" => "bug"})
    :ok = GitHubPoll.poll_now()
    github(github, %{{:events, 1} => [closed(5001), labelled(5002, 1, "bug")]})
    :ok = GitHubPoll.poll_now()
    assert Flows.get(flow_id)["triggerError"] =~ "oldest first"

    {:ok, _} = Flows.set_enabled(flow_id, false)
    assert Flows.get(flow_id)["triggerError"] == nil
    {:ok, _} = Flows.set_enabled(flow_id, true)
    :ok = GitHubPoll.poll_now()

    assert Flows.get(flow_id)["triggerError"] =~ "oldest first"
  end

  # Regression: a GitHub receipt went with its run once twenty newer runs had
  # ended, so the event delivered again started a second run.
  test "an event delivered again after its run was pruned starts nothing",
       %{github: github, clock: clock} do
    flow_id = flow(%{})
    :ok = GitHubPoll.poll_now()
    HalC2.Streams.Server.subscribe(Flows.stream_id(flow_id), self())

    # Twenty-one openings, then a comment whose item GitHub will not send: the
    # look keeps its cursor, and the next delivers the openings again.
    github(github, %{
      {:issues, 1} => Enum.map(21..1//-1, &item(&1, [], 60)),
      {:comments, 1} => [comment(3001, 99)],
      {{:issue, 99}, 1} => {:error, "GitHub is busy"}
    })

    :ok = GitHubPoll.poll_now()
    all_ended = &(length(&1) == 20 and length(ended(&1)) == 20)
    ids = &(&1 |> Enum.map(fn run -> run["id"] end) |> Enum.sort())
    kept = ids.(await_runs(flow_id, all_ended))

    # The opening whose run was pruned answers it still.
    :ok = GitHubPoll.poll_now()
    assert ids.(StreamState.list(Streams.state(Flows.stream_id(flow_id)), "flowRun")) == kept

    # Thirty days on, the look failing still, they stay as a run is pruned, and
    # the openings delivered again start nothing.
    receipts = fn ->
      Map.keys(HalC2.Store.metas(HalC2.Store.path(), "flow-receipt:#{flow_id}:github:"))
    end

    tick(clock, 31 * 86_400)
    {:ok, _} = Flows.run_now(%{"flowId" => flow_id})
    kept = ids.(await_runs(flow_id, all_ended))
    assert Enum.any?(receipts.(), &String.ends_with?(&1, ":1:opened"))

    :ok = GitHubPoll.poll_now()
    assert ids.(StreamState.list(Streams.state(Flows.stream_id(flow_id)), "flowRun")) == kept

    # Once a look is taken whole, they go as the next run is pruned.
    github(github, %{
      {:issues, 1} => Enum.map(21..1//-1, &item(&1, [], 60)),
      {:comments, 1} => [comment(3001, 99)],
      {{:issue, 99}, 1} => item(99)
    })

    :ok = GitHubPoll.poll_now()
    await_runs(flow_id, all_ended)
    {:ok, _} = Flows.run_now(%{"flowId" => flow_id})
    await_runs(flow_id, all_ended)

    assert [comment] = receipts.()
    assert comment =~ ":99:commented:3001"
  end

  # Regression: a repository whose first look failed after delivering had no
  # watch, which pruning read as one no look would deliver from again, so thirty
  # days on its receipts went and the next look started the openings twice.
  test "an event a first look delivered before failing starts nothing a month on",
       %{github: github, clock: clock} do
    flow_id = flow(%{})
    HalC2.Streams.Server.subscribe(Flows.stream_id(flow_id), self())

    github(github, %{
      {:issues, 1} => Enum.map(21..1//-1, &item(&1, [], 60)),
      {:comments, 1} => [comment(3001, 99)],
      {{:issue, 99}, 1} => {:error, "GitHub is busy"}
    })

    :ok = GitHubPoll.poll_now()
    assert HalC2.Store.meta(HalC2.Store.path(), "flow-github:github.com/#{@repo}") == nil
    all_ended = &(length(&1) == 20 and length(ended(&1)) == 20)
    ids = &(&1 |> Enum.map(fn run -> run["id"] end) |> Enum.sort())
    await_runs(flow_id, all_ended)

    tick(clock, 31 * 86_400)
    {:ok, _} = Flows.run_now(%{"flowId" => flow_id})
    kept = ids.(await_runs(flow_id, all_ended))

    :ok = GitHubPoll.poll_now()
    assert ids.(StreamState.list(Streams.state(Flows.stream_id(flow_id)), "flowRun")) == kept
  end

  # Regression: a wake whose Live failed to start dropped the flow's arm records
  # outside the Live, so a turn-on starting a Live at that moment lost its arm
  # and the repository was no longer watched for it.
  test "a flow turned on while the poller fails to wake it stays armed", %{github: github} do
    flow_id = flow(%{})
    :ok = GitHubPoll.poll_now()

    [{meta, record}] =
      HalC2.Store.metas(HalC2.Store.path(), "flow-github-arm:#{flow_id}:") |> Enum.to_list()

    [{live, _}] = Registry.lookup(HalC2.Flows.Registry, flow_id)
    ref = Process.monitor(live)
    Process.exit(live, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}

    stream = Flows.stream_id(flow_id)
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :fail_once, [self(), stream]})
    on_exit(fn -> Application.delete_env(:hal_c2, :streams_hook) end)

    # The poller's wake starts a Live, held as it takes over its flow.
    poll = Task.async(fn -> GitHubPoll.poll_now() end)
    assert_receive {:starting, starting}
    Application.delete_env(:hal_c2, :streams_hook)

    # The turn-on asks for a Live while that one still holds the name.
    lives = Process.whereis(HalC2.Flows.Lives)
    :erlang.trace(lives, true, [:receive])
    on = Task.async(fn -> Flows.set_enabled(flow_id, true) end)
    assert_receive {:trace, ^lives, :receive, {:"$gen_call", _, {:start_child, _}}}, 5_000
    :erlang.trace(lives, false, [:receive])

    send(starting, :fail)
    Task.await(poll, 10_000)
    {:ok, _} = Task.await(on, 10_000)

    assert [{_, _}] = Registry.lookup(HalC2.Flows.Registry, flow_id)
    assert HalC2.Store.meta(HalC2.Store.path(), meta) == record

    github(github, %{{:issues, 1} => [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(1, "opened")]
  end

  @doc false
  def fail_once(test, stream, :ensured, stream) do
    send(test, {:starting, self()})

    receive do
      :fail -> raise "the flow's stream is not there"
    end
  end

  def fail_once(_test, _stream, _stage, _stream_id), do: :ok

  # Regression: what the cursor named was the highest id read, so a comment
  # GitHub showed only after a newer one had been read was behind it for good.
  test "a comment GitHub shows after a newer one was heard is heard", %{github: github} do
    flow_id = flow(%{"events" => ["commented"]})
    :ok = GitHubPoll.poll_now()

    github(github, %{{:comments, 1} => [comment(101, 7)], {{:issue, 7}, 1} => item(7)})
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(7, "commented", 101)]

    github(github, %{
      {:comments, 1} => [comment(101, 7), comment(100, 7)],
      {{:issue, 7}, 1} => item(7)
    })

    :ok = GitHubPoll.poll_now()
    assert Enum.sort(heard(flow_id)) == [key(7, "commented", 100), key(7, "commented", 101)]
  end

  # Regression: each page was checked newest first on its own, so a later page
  # newer than the one before was taken as older events.
  test "issue events listed oldest first across pages show on the flow", %{github: github} do
    flow_id = flow(%{"label" => "bug"})
    :ok = GitHubPoll.poll_now()
    github(github, %{{:events, 1} => [closed(1000)]})
    :ok = GitHubPoll.poll_now()

    # A minute apart, so most of page 1 is past the window a look reads again and ends the range.
    github(github, %{
      {:events, 1} => Enum.map(1000..901//-1, &closed(&1, 60 - (1000 - &1) * 60)),
      {:events, 2} => [labelled(1100, 1, "bug")]
    })

    :ok = GitHubPoll.poll_now()
    assert Flows.get(flow_id)["triggerError"] =~ "oldest first"
    assert heard(flow_id) == []
  end

  # Regression: a flow turned off dropped every arm record of the flow once its
  # Live was gone, the one a Live armed again in between had written too. The
  # record put here stands for that one.
  test "a flow turned off keeps the arm record another Live wrote" do
    flow_id = flow(%{})
    meta = HalC2.Flows.Live.arm_prefix(flow_id) <> trigger_of(flow_id)
    {:ok, record} = JSON.decode(HalC2.Store.meta(HalC2.Store.path(), meta))
    later = JSON.encode!(Map.put(record, "id", "later"))
    HalC2.Store.put_meta(meta, later)

    {:ok, _} = Flows.set_enabled(flow_id, false)

    assert HalC2.Store.meta(HalC2.Store.path(), meta) == later
  end

  # Regression: only the opening's own key was a receipt, so an opening read
  # after the label it was opened with started a second run.
  test "an opening read after the label it opened with starts nothing more", %{github: github} do
    flow_id = flow(%{"label" => "bug"})
    :ok = GitHubPoll.poll_now()

    github(github, %{{:events, 1} => [labelled(5001, 1, "bug", 61, 60)]})
    :ok = GitHubPoll.poll_now()
    github(github, %{{:issues, 1} => [item(1, ["bug"], 60)]})
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(1, "labelled", 5001)]
  end

  # Regression: every label put on within seconds of the opening was keyed
  # as the opening's, so one taken off and put on again started nothing.
  test "a label put on again just after its item opened starts its own run",
       %{github: github} do
    flow_id = flow(%{"label" => "bug"})
    :ok = GitHubPoll.poll_now()

    github(github, %{
      {:issues, 1} => [item(1, ["bug"], 60)],
      {:events, 1} => [labelled(5003, 1, "bug", 63, 60), labelled(5001, 1, "bug", 61, 60)]
    })

    :ok = GitHubPoll.poll_now()
    assert Enum.sort(heard(flow_id)) == [key(1, "labelled", 5003), key(1, "opened")]
  end
end
