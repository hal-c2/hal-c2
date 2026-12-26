defmodule HalC2.Flows.GitHubPollTest do
  # How a look reads GitHub: later pages, the page cap, ETags, each item's issue
  # events and the item a comment needs. The scenarios in
  # features/flows/flows.feature cover what a flow hears; their fake never fills
  # a page or answers a 304.
  use ExUnit.Case, async: false

  alias HalC2.{Flows, ScheduledTasks, StreamState, Streams}
  alias HalC2.Flows.GitHubPoll

  @moduletag :tmp_dir
  @moduletag capture_log: true

  # The flows listen from @joined; everything the fake answers happens after it.
  @joined 1_767_225_600
  @repo "acme/widgets"
  @watch "github.com/acme/widgets"

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    # Only the tests' polls ask GitHub.
    Application.put_env(:hal_c2, :flow_github_poll_ms, 3_600_000)

    {:ok, clock} = Agent.start_link(fn -> @joined end)

    Application.put_env(:hal_c2, :flow_github_clock, fn ->
      DateTime.from_unix!(Agent.get(clock, & &1))
    end)

    {:ok, github} =
      Agent.start_link(fn -> %{world: world(%{}), asked: [], down: MapSet.new(), on_ask: nil} end)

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
              true -> answer(state.world, endpoint, etag)
            end

          {{answer, state.on_ask}, state}
        end)

      if on_ask, do: on_ask.(ask(endpoint))
      answer
    end)

    on_exit(fn ->
      for key <- [
            :flow_github_api,
            :flow_github_clock,
            :flow_github_poll_ms,
            :flow_github_per_page,
            :flow_live_sync_ms,
            :streams_hook
          ],
          do: Application.delete_env(:hal_c2, key)
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(Streams)
    start_supervised!(ScheduledTasks)
    start_supervised!(Flows.Supervisor)
    %{github: github, clock: clock}
  end

  # The repository as GitHub answers it: its issues and pull requests, its
  # comments, each item's issue events by number, and items asked for one at a
  # time that the issues do not hold, or an error for one; the asks GitHub
  # fails, `{what, page}` as `ask/1` reads them; and what it answers not found,
  # the repository itself (`:repository`) among them.
  defp world(world),
    do:
      Map.merge(
        %{issues: [], comments: [], events: %{}, items: %{}, pulls: %{}, failing: [], gone: []},
        world
      )

  @not_found "GitHub has no such repository, or this machine's gh sign-in cannot see it."

  # Each feed lists the rows changed after `since`, as GitHub documents it, oldest
  # change first, and every answer carries the ETag of what it lists: asked with
  # it, a 304.
  defp answer(world, endpoint, etag) do
    {what, page, _} = ask(endpoint)

    cond do
      what in world.gone -> {:error, @not_found}
      {what, page} in world.failing -> {:error, "GitHub failed"}
      true -> answer_now(world, endpoint, etag)
    end
  end

  defp answer_now(world, endpoint, etag) do
    case ask(endpoint) do
      {:repository, _, _} ->
        {:ok, %{"full_name" => @repo}}

      {:issues, page, since} ->
        world.issues |> changed_since(since, & &1["number"]) |> paged(page, etag)

      {:comments, page, since} ->
        world.comments |> changed_since(since, & &1["id"]) |> paged(page, etag)

      {{:events, number}, page, _} ->
        world.events |> Map.get(number, []) |> paged(page, etag)

      {{:issue, number}, _, _} ->
        case Map.get(world.items, number) || Enum.find(world.issues, &(&1["number"] == number)) do
          nil -> {:error, "Not Found"}
          {:error, _} = error -> error
          row -> {:ok, row}
        end

      {:open_pulls, page, _} ->
        world.pulls
        |> Map.values()
        |> Enum.filter(&match?(%{"state" => "open"}, &1))
        |> Enum.sort_by(& &1["number"])
        |> paged(page, etag)

      {{:pull, number}, _, _} ->
        case Map.get(world.pulls, number) do
          nil -> {:error, @not_found}
          {:error, _} = error -> error
          pr -> {:ok, pr}
        end
    end
  end

  defp changed_since(rows, since, id) do
    rows
    |> Enum.filter(&(updated(&1) > since))
    |> Enum.sort_by(&{updated(&1), id.(&1)})
  end

  defp paged(rows, page, etag) do
    per_page = Application.get_env(:hal_c2, :flow_github_per_page, 100)
    rows = rows |> Enum.drop((page - 1) * per_page) |> Enum.take(per_page)
    tag = "\"#{:erlang.phash2(rows)}\""
    if tag == etag, do: :not_modified, else: {:ok, rows, tag}
  end

  defp updated(row) do
    {:ok, time, _} = DateTime.from_iso8601(row["updated_at"])
    DateTime.to_unix(time)
  end

  # What an endpoint reads, its page, and the second it lists changes from.
  defp ask(endpoint) do
    [path | query] = String.split(endpoint, "?", parts: 2)
    query = URI.decode_query(List.first(query) || "")

    since =
      with text when is_binary(text) <- query["since"],
           {:ok, time, _} <- DateTime.from_iso8601(text),
           do: DateTime.to_unix(time)

    # A feed is read oldest change first, or its last row is no cursor.
    feed = fn name ->
      assert {query["sort"], query["direction"]} == {"updated", "asc"}
      name
    end

    what =
      cond do
        String.ends_with?(path, "/issues/comments") ->
          feed.(:comments)

        String.ends_with?(path, "/issues") ->
          feed.(:issues)

        match = Regex.run(~r{/issues/(\d+)/events$}, path) ->
          {:events, String.to_integer(List.last(match))}

        match = Regex.run(~r{/issues/(\d+)$}, path) ->
          {:issue, String.to_integer(List.last(match))}

        match = Regex.run(~r{/pulls/(\d+)$}, path) ->
          {:pull, String.to_integer(List.last(match))}

        String.ends_with?(path, "/pulls") ->
          assert query["state"] == "open"
          :open_pulls

        Regex.match?(~r{^repos/[^/]+/[^/]+$}, path) ->
          :repository
      end

    {what, String.to_integer(query["page"] || "1"), since}
  end

  defp github(github, world), do: Agent.update(github, &%{&1 | world: world(world)})
  defp on_ask(github, fun), do: Agent.update(github, &%{&1 | on_ask: fun})
  defp down(github, names), do: Agent.update(github, &%{&1 | down: MapSet.new(names)})
  defp tick(clock, seconds), do: Agent.update(clock, &(&1 + seconds))
  defp per_page(n), do: Application.put_env(:hal_c2, :flow_github_per_page, n)

  # Each ask of `what` since the last `forget/1`: `{page, etag asked with}`.
  defp asked(github, what) do
    for {endpoint, etag} <- Agent.get(github, & &1.asked),
        {^what, page, _} <- [ask(endpoint)],
        do: {page, etag}
  end

  # The first second each ask of `what` listed changes from, after @joined.
  defp sinces(github, what) do
    for {endpoint, _} <- Agent.get(github, & &1.asked),
        {^what, _, since} <- [ask(endpoint)],
        do: since + 1 - @joined
  end

  defp asks(github), do: length(Agent.get(github, & &1.asked))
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
        do: unnode(run["trigger"]["key"])
  end

  # Every GitHub receipt key the flow holds, without the node each names.
  defp receipts(flow_id) do
    prefix = "flow-receipt:#{flow_id}:"

    for {meta, _} <- HalC2.Store.metas(HalC2.Store.path(), prefix <> "github:"),
        do: meta |> String.replace_prefix(prefix, "") |> unnode()
  end

  defp unnode(key), do: String.replace(key, ~r/^github:[^:]+:/, "github:")

  defp kill_live(flow_id) do
    [{live, _}] = Registry.lookup(HalC2.Flows.Registry, flow_id)
    ref = Process.monitor(live)
    Process.exit(live, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}
  end

  # `kill_live/1` while the registry has yet to hear of it: it still names the dead
  # Live, as it does for a moment after any crash, until `:sys.resume/1` on what this
  # answers.
  defp kill_live_still_named(flow_id) do
    [{_, names, _, _}] = Supervisor.which_children(HalC2.Flows.Registry)
    :ok = :sys.suspend(names)
    kill_live(flow_id)
    assert [{dead, _}] = Registry.lookup(HalC2.Flows.Registry, flow_id)
    refute Process.alive?(dead)
    names
  end

  defp at(seconds), do: DateTime.from_unix!(@joined + seconds) |> DateTime.to_iso8601()

  # An item opened `created` seconds after @joined, last changed at `updated`
  # (its opening, or the latest comment or label on it).
  defp item(number, labels \\ [], created \\ -3600, updated \\ nil) do
    %{
      "number" => number,
      "title" => "Item #{number}",
      "html_url" => "https://github.com/#{@repo}/issues/#{number}",
      "state" => "open",
      "labels" => Enum.map(labels, &%{"name" => &1}),
      "user" => %{"login" => "dana"},
      "created_at" => at(created),
      "updated_at" => at(updated || max(created, 60))
    }
  end

  # An item's issue events: a label put on, and one a trigger never hears.
  defp labelled(id, label, at),
    do: %{"id" => id, "event" => "labeled", "label" => %{"name" => label}, "created_at" => at(at)}

  defp closed(id, at), do: %{"id" => id, "event" => "closed", "created_at" => at(at)}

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
    do: Enum.join(["github:#{@watch}", number, kind | List.wrap(id)], ":")

  test "a look reads on past a full page from its last row's change", %{github: github} do
    per_page(3)
    flow_id = flow(%{"events" => ["opened"]})
    :ok = GitHubPoll.poll_now()
    forget(github)

    github(github, %{issues: for(n <- 1..7, do: item(n, [], 60 + n))})
    :ok = GitHubPoll.poll_now()

    # From ten minutes before the arm, then from the third row's change, then
    # the fifth's and the seventh's: each ask lists the row it starts from again.
    assert sinces(github, :issues) == [-600, 63, 65, 67]
    assert Enum.sort(heard(flow_id)) == Enum.sort(for n <- 1..7, do: key(n, "opened"))
  end

  # Regression: a look carried on by page number, so a row deleted above where
  # it had got to shifted the next unread row onto a page already read.
  test "a row deleted between a look's asks hides none after it", %{github: github} do
    per_page(3)
    flow_id = flow(%{"events" => ["opened"]})
    :ok = GitHubPoll.poll_now()

    rows = for n <- 1..7, do: item(n, [], 60 + n)
    github(github, %{issues: rows})

    on_ask(github, fn
      {:issues, 1, _} -> github(github, %{issues: tl(rows)})
      _ -> :ok
    end)

    :ok = GitHubPoll.poll_now()
    assert Enum.sort(heard(flow_id)) == Enum.sort(for n <- 1..7, do: key(n, "opened"))
  end

  # A page changed all in one second asks the page after it, from the same second,
  # and once past the second reads its pages again, the last first.
  # Regression: GitHub lists what changed after `since`, so a look asking on from
  # a full page's last second left out the rows still unread in it.
  test "a full page changed in one second asks the page after it", %{github: github} do
    per_page(2)
    flow_id = flow(%{"events" => ["opened"]})
    :ok = GitHubPoll.poll_now()
    forget(github)

    github(github, %{issues: for(n <- 1..5, do: item(n, [], 60))})
    :ok = GitHubPoll.poll_now()

    assert sinces(github, :issues) == [-600, 60, 60, 60, 60, 60]
    assert asked(github, :issues) |> Enum.map(&elem(&1, 0)) == [1, 1, 2, 3, 2, 1]
    assert Enum.sort(heard(flow_id)) == Enum.sort(for n <- 1..5, do: key(n, "opened"))
  end

  # Regression: a range carried on counted the pages it read again, so a window
  # full of rows read before kept a busy feed from moving on.
  test "a look reads at most five pages of rows it had not read, and the next reads on",
       %{github: github} do
    per_page(2)
    flow_id = flow(%{"events" => ["opened"]})
    :ok = GitHubPoll.poll_now()

    github(github, %{issues: for(n <- 1..14, do: item(n, [], 60 + n))})
    :ok = GitHubPoll.poll_now()

    # Each next page starts from the last row, so five pages hold six rows.
    assert length(heard(flow_id)) == 6
    # Not read whole, so the next look delivers again from where this one read.
    assert GitHubPoll.checked()[@watch]["issues"] == @joined - 1_200

    # The next reads again the five pages of rows it read, all in the window
    # it asks from again, and five more past them.
    :ok = GitHubPoll.poll_now()
    assert length(heard(flow_id)) == 11
    :ok = GitHubPoll.poll_now()

    assert Enum.sort(heard(flow_id)) == Enum.sort(for n <- 1..14, do: key(n, "opened"))
    assert GitHubPoll.checked()[@watch]["issues"] == @joined + 74 - 1_200
  end

  # Regression: a first look read one page, so an item on its second was behind
  # the cursor it set.
  test "a first look reads from when its nodes were armed", %{github: github} do
    per_page(2)
    flow_id = flow(%{"events" => ["opened"]})

    # Opened before the flow was armed: read, not heard.
    github(github, %{issues: [item(1, [], -30), item(2, [], -20), item(3, [], 30, 90)]})
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(3, "opened")]
  end

  test "a quiet repository costs a 304 a feed", %{github: github} do
    flow_id = flow(%{})
    :ok = GitHubPoll.poll_now()
    assert [{1, nil}] = asked(github, :issues)
    forget(github)

    :ok = GitHubPoll.poll_now()
    :ok = GitHubPoll.poll_now()

    assert [{1, tag}, {1, tag}] = asked(github, :issues)
    assert [{1, other}, {1, other}] = asked(github, :comments)
    assert tag != nil and other != nil
    assert asks(github) == 4

    github(github, %{issues: [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(1, "opened")]
  end

  # Regression: a first page's ETag was kept when the look read on past it, so
  # a 304 for it hid a comment GitHub showed late on the second.
  test "a comment shown late on a second page is heard though the first is unchanged",
       %{github: github} do
    per_page(3)
    flow_id = flow(%{"events" => ["commented"], "label" => "bug"})
    :ok = GitHubPoll.poll_now()

    # Four comments on an item no node hears.
    items = %{7 => item(7), 8 => item(8, ["bug"])}
    comments = for id <- [61, 62, 63, 66], do: comment(id, 7, id)
    github(github, %{comments: comments, items: items})
    # The second look asks from where the first got to, as every one after it will.
    :ok = GitHubPoll.poll_now()
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == []
    forget(github)

    # One more, on a bug, shows late on the second page; the first lists as it did.
    github(github, %{comments: comments ++ [comment(65, 8, 65)], items: items})
    :ok = GitHubPoll.poll_now()

    assert [{1, nil} | _] = asked(github, :comments)
    assert heard(flow_id) == [key(8, "commented", 65)]
  end

  test "a comment's item is asked for only when a node hears comments", %{github: github} do
    opened_only = flow(%{"events" => ["opened"]})
    :ok = GitHubPoll.poll_now()

    github(github, %{comments: [comment(3001, 7)], items: %{7 => item(7)}})
    :ok = GitHubPoll.poll_now()

    assert asked(github, {:issue, 7}) == []
    assert heard(opened_only) == []

    comments = flow(%{"events" => ["commented"]})
    :ok = GitHubPoll.poll_now()
    github(github, %{comments: [comment(3002, 7, 70)], items: %{7 => item(7)}})
    :ok = GitHubPoll.poll_now()

    assert [_] = asked(github, {:issue, 7})
    assert heard(comments) == [key(7, "commented", 3002)]
  end

  test "an item's issue events are asked for only when a node hears labels",
       %{github: github, clock: clock} do
    opened_only = flow(%{"events" => ["opened"]})
    :ok = GitHubPoll.poll_now()

    github(github, %{
      issues: [item(1, ["bug"], 60, 70)],
      events: %{1 => [labelled(5001, "bug", 70)]}
    })

    :ok = GitHubPoll.poll_now()

    assert asked(github, {:events, 1}) == []
    assert heard(opened_only) == [key(1, "opened")]

    tick(clock, 75)
    labels = flow(%{"events" => ["labelled"]})

    github(github, %{
      issues: [item(1, ["bug"], 60, 80)],
      events: %{1 => [labelled(5001, "bug", 70), closed(5002, 75), labelled(5003, "bug", 80)]}
    })

    :ok = GitHubPoll.poll_now()

    assert [_] = asked(github, {:events, 1})
    assert heard(labels) == [key(1, "labelled", 5003)]
    assert heard(opened_only) == [key(1, "opened")]
  end

  test "a long item's issue events are read to their end", %{github: github} do
    per_page(3)
    flow_id = flow(%{"events" => ["labelled"]})
    :ok = GitHubPoll.poll_now()

    events = Enum.map(1..6, &closed(&1, 60 + &1)) ++ [labelled(7, "bug", 70)]
    github(github, %{issues: [item(1, ["bug"], -3600, 70)], events: %{1 => events}})
    :ok = GitHubPoll.poll_now()

    assert asked(github, {:events, 1}) == [{1, nil}, {2, nil}, {3, nil}]
    assert heard(flow_id) == [key(1, "labelled", 7)]
  end

  # Regression: an item GitHub would not send was taken as a bare one, so a
  # node waiting for a label never heard the comment, and the look moved on.
  test "a comment whose item cannot be read is heard once it can", %{github: github} do
    flow_id = flow(%{"events" => ["commented"], "label" => "bug"})
    :ok = GitHubPoll.poll_now()

    github(github, %{comments: [comment(3001, 7)], items: %{7 => {:error, "GitHub is busy"}}})
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == []
    assert Flows.get(flow_id)["triggerError"] =~ "#7"

    github(github, %{comments: [comment(3001, 7)], items: %{7 => item(7, ["bug"])}})
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(7, "commented", 3001)]
    assert Flows.get(flow_id)["triggerError"] == nil
  end

  # Every label put on starts its own run, one the item opened with too: GitHub
  # tells neither from a label put on a second later, so nothing joins the opening.
  test "an item opened with a label starts a run for the opening and one for the label",
       %{github: github} do
    every = flow(%{})
    bug = flow(%{"label" => "bug"})
    :ok = GitHubPoll.poll_now()

    github(github, %{
      issues: [item(1, ["bug"], 60, 61)],
      events: %{1 => [labelled(5001, "bug", 61)]}
    })

    :ok = GitHubPoll.poll_now()
    both = [key(1, "labelled", 5001), key(1, "opened")]
    assert Enum.sort(heard(every)) == both
    assert Enum.sort(heard(bug)) == both

    github(github, %{
      issues: [item(1, ["bug", "ui"], 60, 63)],
      events: %{1 => [labelled(5001, "bug", 61), labelled(5003, "ui", 63)]}
    })

    :ok = GitHubPoll.poll_now()

    assert Enum.sort(heard(every)) == [
             key(1, "labelled", 5001),
             key(1, "labelled", 5003),
             key(1, "opened")
           ]

    assert Enum.sort(heard(bug)) == both
  end

  # An old item changed again is not opened again once the cursor is past its
  # opening, though its receipt has gone.
  test "an old item commented on is not opened again", %{github: github, clock: clock} do
    flow_id = flow(%{})
    :ok = GitHubPoll.poll_now()

    github(github, %{issues: [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(1, "opened")]

    tick(clock, 2_000)
    github(github, %{issues: [item(2, [], 2_000)]})
    :ok = GitHubPoll.poll_now()
    assert GitHubPoll.checked()[@watch]["issues"] > @joined + 60

    for {meta, _} <- HalC2.Store.metas(HalC2.Store.path(), "flow-receipt:#{flow_id}:"),
        do: HalC2.Store.delete_meta(meta)

    later = 40 * 86_400
    tick(clock, later)
    github(github, %{issues: [item(1, [], 60, later)], comments: [comment(3001, 1, later)]})
    :ok = GitHubPoll.poll_now()

    assert Enum.sort(heard(flow_id)) ==
             [key(1, "commented", 3001), key(1, "opened"), key(2, "opened")]
  end

  # Regression: a Live that did not answer lost the event, as the cursor moved
  # past it; delivered again, it answers the run its first try started.
  test "an event its flow did not take is delivered again, and starts one run",
       %{github: github} do
    flow_id = flow(%{})
    :ok = GitHubPoll.poll_now()
    [{live, _}] = Registry.lookup(HalC2.Flows.Registry, flow_id)

    github(github, %{issues: [item(1, [], 60)]})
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

    github(github, %{issues: [item(1, [], 60)]})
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
    kill_live(flow_id)
    {:ok, _} = Flows.set_enabled(flow_id, false)

    # One opened while it was off, one in the very second it is turned on.
    github(github, %{issues: [item(2, [], 120), item(1, [], 60)]})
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

    github(github, %{comments: [comment(3001, 7)], items: %{7 => item(7)}})

    on_ask(github, fn
      {{:issue, 7}, _, _} ->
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

    github(github, %{comments: [comment(3001, 7)], items: %{7 => item(7)}})

    on_ask(github, fn
      {{:issue, 7}, _, _} ->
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
  # started it for what only its old settings heard; and a look a node was armed
  # again during moved the cursor past what its new settings hear.
  test "a node whose settings change mid-look hears under the new ones", %{github: github} do
    # The old settings hear none of what the look reads, so only the arm tells
    # the look it was armed again.
    flow_id = flow(%{"events" => ["commented"], "label" => "nope"})
    node_id = trigger_of(flow_id)
    :ok = GitHubPoll.poll_now()

    github(github, %{
      issues: [item(8, [], 60)],
      comments: [comment(3001, 7)],
      items: %{7 => item(7)}
    })

    on_ask(github, fn
      {{:issue, 7}, _, _} ->
        {:ok, _} =
          Flows.update_node(%{
            "flowId" => flow_id,
            "nodeId" => node_id,
            "config" => %{"repository" => @repo, "events" => ["opened"], "label" => nil}
          })

      _ ->
        :ok
    end)

    :ok = GitHubPoll.poll_now()
    on_ask(github, nil)
    assert heard(flow_id) == []
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(8, "opened")]
  end

  # Regression: a node armed while a look was reading joined after it, from
  # the look's moment, and what happened in between was never heard.
  test "a node armed while a look reads hears from when it was armed",
       %{github: github, clock: clock} do
    flow(%{"events" => ["opened"]})
    :ok = GitHubPoll.poll_now()
    me = self()

    on_ask(github, fn
      {:issues, 1, _} ->
        tick(clock, 30)
        send(me, {:armed, flow(%{"label" => "bug"})})

      _ ->
        :ok
    end)

    github(github, %{
      issues: [item(1, ["bug"], -3600, 45)],
      events: %{1 => [labelled(5001, "bug", 45)]}
    })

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
    kill_live(flow_id)

    github(github, %{issues: [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(1, "opened")]
  end

  # Regression: a Live that had just died still counted as running while the registry
  # held its name, so a look did not start the flow again, and an edit armed nothing.
  test "a flow whose Live died a moment ago is started by a look", %{github: github} do
    flow_id = flow(%{})
    :ok = GitHubPoll.poll_now()
    names = kill_live_still_named(flow_id)

    github(github, %{issues: [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()
    :ok = :sys.resume(names)

    assert heard(flow_id) == [key(1, "opened")]
  end

  test "an edit to a flow whose Live died a moment ago is armed", %{github: github} do
    flow_id = flow(%{"repository" => "acme/other"})
    names = kill_live_still_named(flow_id)

    point(flow_id, trigger_of(flow_id), @repo)
    :ok = :sys.resume(names)

    assert Map.keys(GitHubPoll.armed_watch_info()) == [@watch]
    github(github, %{issues: [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(1, "opened")]
  end

  # Regression: a flow that could not start let another on the same repository
  # move the cursor past what happened, and never heard it once it started.
  test "a flow that cannot start hears what happened once it starts", %{github: github} do
    healthy = flow(%{})
    failing = flow(%{})
    :ok = GitHubPoll.poll_now()
    kill_live(failing)
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :fail, [Flows.stream_id(failing)]})

    github(github, %{issues: [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()

    assert heard(healthy) == [key(1, "opened")]
    assert heard(failing) == []
    assert Flows.get(failing)["triggerError"] =~ "could not start"
    assert Flows.get(healthy)["triggerError"] == nil

    Application.delete_env(:hal_c2, :streams_hook)
    :ok = GitHubPoll.poll_now()

    assert heard(failing) == [key(1, "opened")]
    assert heard(healthy) == [key(1, "opened")]
    assert Flows.get(failing)["triggerError"] == nil
  end

  # Regression: a flow turned on whose Live could not start answered as on, and
  # watched nothing. Turned off again, a failed enable turned off a later one that
  # had started, and a flow with no arm record yet was never tried again.
  test "a flow whose Live cannot start stays on, says why, and starts once it can",
       %{github: github} do
    {:ok, %{"id" => flow_id}} = Flows.create("Triage")
    trigger(flow_id, %{})
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :fail, [Flows.stream_id(flow_id)]})

    assert {:ok, %{"enabled" => true, "triggerError" => message}} =
             Flows.set_enabled(flow_id, true)

    assert message =~ "could not start"
    assert HalC2.Store.metas(HalC2.Store.path(), "flow-github-arm:#{flow_id}:") |> Enum.empty?()

    github(github, %{issues: [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()
    assert Flows.get(flow_id)["triggerError"] =~ "could not start"
    assert heard(flow_id) == []

    Application.delete_env(:hal_c2, :streams_hook)
    :ok = GitHubPoll.poll_now()

    assert Flows.get(flow_id)["triggerError"] == nil
    assert heard(flow_id) == [key(1, "opened")]
  end

  # A flow's Live fails as it starts; the rest of the MC reads the flow as ever.
  @doc false
  def fail(stream, :ensured, stream) do
    if Process.get(:"$initial_call") == {HalC2.Flows.Live, :init, 1},
      do: raise("the flow's stream is not there"),
      else: :ok
  end

  def fail(_stream, _stage, _stream_id), do: :ok

  # Regression (found by prop/hal_c2/flow_github_prop_test.exs): a flow turned on
  # while its Live was going from when it was off (a run by hand, or the flows
  # starting as it was turned off) was never armed, and heard nothing.
  test "a flow turned on while its Live is going is armed", %{github: github} do
    flow_id = flow(%{})
    {:ok, _} = Flows.set_enabled(flow_id, false)
    HalC2.Flows.Live.ensure(flow_id)
    {:ok, _} = Flows.set_enabled(flow_id, true)

    github(github, %{issues: [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(1, "opened")]
  end

  # Regression: a flow turned off and at once on again was left as the turning
  # off reached its Live, after the turning on had: on, and armed for nothing.
  # Regression: its Live, finding it on both times, kept the arm it had, and
  # the flow heard what happened before it was turned on again.
  test "a flow turned off and on at once is left on, armed from then",
       %{github: github, clock: clock} do
    flow_id = flow(%{})
    :ok = GitHubPoll.poll_now()
    [{live, _}] = Registry.lookup(HalC2.Flows.Registry, flow_id)
    tick(clock, 120)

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

    github(github, %{issues: [item(1, [], 60), item(2, [], 120)]})
    :ok = GitHubPoll.poll_now()

    assert Flows.get(flow_id)["enabled"]
    assert heard(flow_id) == [key(2, "opened")]
  end

  # Regression: the poller remembered what it had shown each flow, so a flow
  # turned off, which clears its warning, and on again never showed it again.
  test "a flow turned off and on again shows its trigger's warning again", %{github: github} do
    flow_id = flow(%{})
    down(github, ["widgets"])
    :ok = GitHubPoll.poll_now()
    assert Flows.get(flow_id)["triggerError"] =~ "GitHub is down"

    {:ok, _} = Flows.set_enabled(flow_id, false)
    assert Flows.get(flow_id)["triggerError"] == nil
    {:ok, _} = Flows.set_enabled(flow_id, true)
    :ok = GitHubPoll.poll_now()

    assert Flows.get(flow_id)["triggerError"] =~ "GitHub is down"
  end

  # Regression: a GitHub receipt went with its run once twenty newer runs had
  # ended, so the event delivered again started a second run.
  test "an event delivered again after its run was pruned starts nothing",
       %{github: github, clock: clock} do
    # Hearing no labels, a look delivers all twenty-one openings.
    flow_id = flow(%{"events" => ["opened", "commented"]})
    :ok = GitHubPoll.poll_now()
    HalC2.Streams.Server.subscribe(Flows.stream_id(flow_id), self())

    # Twenty-one openings, then a comment whose item GitHub will not send: the
    # look keeps its cursor, and the next delivers the openings again.
    busy = %{
      issues: Enum.map(1..21, &item(&1, [], 60)),
      comments: [comment(3001, 99)],
      items: %{99 => {:error, "GitHub is busy"}}
    }

    github(github, busy)
    :ok = GitHubPoll.poll_now()
    all_ended = &(length(&1) == 20 and length(ended(&1)) == 20)
    ids = &(&1 |> Enum.map(fn run -> run["id"] end) |> Enum.sort())
    kept = ids.(await_runs(flow_id, all_ended))

    # The opening whose run was pruned answers it still.
    :ok = GitHubPoll.poll_now()
    assert ids.(StreamState.list(Streams.state(Flows.stream_id(flow_id)), "flowRun")) == kept

    # Thirty days on, the look failing still, they stay as a run is pruned, and
    # the openings delivered again start nothing.
    month = 31 * 86_400
    tick(clock, month)
    {:ok, _} = Flows.run_now(%{"flowId" => flow_id})
    kept = ids.(await_runs(flow_id, all_ended))
    assert key(1, "opened") in receipts(flow_id)

    :ok = GitHubPoll.poll_now()
    assert ids.(StreamState.list(Streams.state(Flows.stream_id(flow_id)), "flowRun")) == kept

    # Once the issues feed moves well past them, they go as the next run is
    # pruned; the comment's stays, as the comments feed has not moved.
    github(github, %{
      busy
      | issues: busy.issues ++ [item(22, [], month)],
        items: %{99 => item(99)}
    })

    :ok = GitHubPoll.poll_now()
    await_runs(flow_id, all_ended)
    {:ok, _} = Flows.run_now(%{"flowId" => flow_id})
    await_runs(flow_id, all_ended)

    assert Enum.sort(receipts(flow_id)) == [key(22, "opened"), key(99, "commented", 3001)]
  end

  # Regression: a repository whose first look failed after delivering had no
  # watch, which pruning read as one no look would deliver from again, so thirty
  # days on its receipts went and the next look started the openings twice.
  test "an event a first look delivered before failing starts nothing a month on",
       %{github: github, clock: clock} do
    # Hearing no labels, a look delivers all twenty-one openings.
    flow_id = flow(%{"events" => ["opened", "commented"]})
    HalC2.Streams.Server.subscribe(Flows.stream_id(flow_id), self())

    github(github, %{
      issues: Enum.map(1..21, &item(&1, [], 60)),
      comments: [comment(3001, 99)],
      items: %{99 => {:error, "GitHub is busy"}}
    })

    :ok = GitHubPoll.poll_now()
    assert HalC2.Store.meta(HalC2.Store.path(), "flow-github:#{@watch}") == nil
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

    kill_live(flow_id)
    stream = Flows.stream_id(flow_id)
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :fail_once, [self(), stream]})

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

    github(github, %{issues: [item(1, [], 60)]})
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

    github(github, %{comments: [comment(101, 7, 61)], items: %{7 => item(7)}})
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(7, "commented", 101)]

    github(github, %{
      comments: [comment(101, 7, 61), comment(100, 7, 60)],
      items: %{7 => item(7)}
    })

    :ok = GitHubPoll.poll_now()
    assert Enum.sort(heard(flow_id)) == [key(7, "commented", 100), key(7, "commented", 101)]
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

  # The flow turned off and on while its Live is busy: neither turn reaches it
  # before both have asked, and `meanwhile` runs before it takes them.
  defp off_and_on_while_busy(flow_id, meanwhile) do
    [{live, _}] = Registry.lookup(HalC2.Flows.Registry, flow_id)
    :ok = :sys.suspend(live)
    :erlang.trace(live, true, [:receive])
    off = Task.async(fn -> Flows.set_enabled(flow_id, false) end)
    assert_receive {:trace, ^live, :receive, {:"$gen_call", _, _}}, 5_000
    on = Task.async(fn -> Flows.set_enabled(flow_id, true) end)
    assert_receive {:trace, ^live, :receive, {:"$gen_call", _, _}}, 5_000
    :erlang.trace(live, false, [:receive])
    meanwhile.()
    :ok = :sys.resume(live)
    {:ok, _} = Task.await(off)
    {:ok, _} = Task.await(on)
  end

  defp arm_record(flow_id) do
    meta = HalC2.Flows.Live.arm_prefix(flow_id) <> trigger_of(flow_id)
    {:ok, record} = JSON.decode(HalC2.Store.meta(HalC2.Store.path(), meta))
    record
  end

  # Regression: a flow turned on and armed only after the clock had moved on
  # heard from when it was armed, and missed what happened in between.
  test "a flow armed late after being turned on hears from when it was turned on",
       %{github: github, clock: clock} do
    flow_id = flow(%{})
    :ok = GitHubPoll.poll_now()
    tick(clock, 120)
    off_and_on_while_busy(flow_id, fn -> tick(clock, 100) end)

    assert arm_record(flow_id)["since"] == Flows.get(flow_id)["enabledAt"]
    github(github, %{issues: [item(1, [], 60), item(2, [], 150)]})
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(2, "opened")]
  end

  # Regression: turned off and on within the second it was turned on while its
  # Live was busy, the flow kept the arm it had, as when it was turned on had not
  # changed. Each turning on arms it anew, and it hears what comes after each.
  test "a flow turned off and on twice in one second is armed anew each time",
       %{github: github} do
    flow_id = flow(%{})
    :ok = GitHubPoll.poll_now()
    github(github, %{issues: [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(1, "opened")]

    first = arm_record(flow_id)
    off_and_on_while_busy(flow_id, fn -> :ok end)
    second = arm_record(flow_id)

    github(github, %{
      issues: [item(1, ["bug"], 60, 70)],
      events: %{1 => [labelled(5001, "bug", 70)]}
    })

    :ok = GitHubPoll.poll_now()
    assert Enum.sort(heard(flow_id)) == [key(1, "labelled", 5001), key(1, "opened")]

    off_and_on_while_busy(flow_id, fn -> :ok end)
    third = arm_record(flow_id)

    assert length(Enum.uniq([first["id"], second["id"], third["id"]])) == 3
    assert third["since"] == first["since"]

    github(github, %{
      issues: [item(1, ["bug", "ui"], 60, 75)],
      events: %{1 => [labelled(5001, "bug", 70), labelled(5002, "ui", 75)]}
    })

    :ok = GitHubPoll.poll_now()

    assert Enum.sort(heard(flow_id)) ==
             [key(1, "labelled", 5001), key(1, "labelled", 5002), key(1, "opened")]
  end

  # Regression: a turning on its Live did not answer in time turned the flow off,
  # a turning on of a flow already on too. The Live arms it once free.
  test "a flow whose Live does not answer in time stays on and is armed once it does",
       %{github: github} do
    flow_id = flow(%{})
    {:ok, _} = Flows.set_enabled(flow_id, false)
    HalC2.Flows.Live.ensure(flow_id)
    [{live, _}] = Registry.lookup(HalC2.Flows.Registry, flow_id)
    :ok = :sys.suspend(live)
    Application.put_env(:hal_c2, :flow_live_sync_ms, 0)

    assert {:ok, _} = Flows.set_enabled(flow_id, true)
    assert {:ok, _} = Flows.set_enabled(flow_id, true)
    assert Flows.get(flow_id)["enabled"]

    :ok = :sys.resume(live)
    _ = :sys.get_state(live)
    github(github, %{issues: [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(1, "opened")]
  end

  # Regression: a turning on whose Live went down before arming it left the
  # flow on, armed for nothing; turned off instead, it lost a turning on that
  # had armed it since. It stays on, and the next look's wake arms it.
  test "a flow whose Live goes down before arming it is armed by the next look",
       %{github: github} do
    flow_id = flow(%{})
    :ok = GitHubPoll.poll_now()
    [{live, _}] = Registry.lookup(HalC2.Flows.Registry, flow_id)
    ref = Process.monitor(live)

    :ok = :sys.suspend(live)
    :erlang.trace(live, true, [:receive])
    off = Task.async(fn -> Flows.set_enabled(flow_id, false) end)
    assert_receive {:trace, ^live, :receive, {:"$gen_call", _, _}}, 5_000
    on = Task.async(fn -> Flows.set_enabled(flow_id, true) end)
    assert_receive {:trace, ^live, :receive, {:"$gen_call", _, _}}, 5_000
    Process.exit(live, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}

    {:ok, _} = Task.await(off)
    assert {:ok, %{"enabled" => true, "triggerError" => message}} = Task.await(on)
    assert message =~ "could not start"
    assert message =~ "tries again"

    github(github, %{issues: [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(1, "opened")]
    assert Flows.get(flow_id)["triggerError"] == nil
  end

  # Regression: a turning off whose Live could not start dropped the flow's arm
  # records outside any Live, and could take those of a turning on that armed
  # meanwhile.
  test "a flow turned on while its turning off fails to start a Live stays armed",
       %{github: github} do
    flow_id = flow(%{})
    :ok = GitHubPoll.poll_now()
    kill_live(flow_id)
    stream = Flows.stream_id(flow_id)
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :fail_once, [self(), stream]})

    # The turning off starts a Live, held as it takes over its flow.
    off = Task.async(fn -> Flows.set_enabled(flow_id, false) end)
    assert_receive {:starting, starting}
    Application.delete_env(:hal_c2, :streams_hook)

    lives = Process.whereis(HalC2.Flows.Lives)
    :erlang.trace(lives, true, [:receive])
    on = Task.async(fn -> Flows.set_enabled(flow_id, true) end)
    assert_receive {:trace, ^lives, :receive, {:"$gen_call", _, {:start_child, _}}}, 5_000
    :erlang.trace(lives, false, [:receive])

    send(starting, :fail)
    {:ok, _} = Task.await(off, 10_000)
    {:ok, _} = Task.await(on, 10_000)
    assert Flows.get(flow_id)["enabled"]

    github(github, %{issues: [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(1, "opened")]
  end

  # Regression: an off flow whose Live could not start kept its arm records, and
  # the look held its cursor for it, so a flow on the same repository that was on
  # heard the first page again and again and never reached the next.
  test "an off flow whose Live cannot start holds back no flow that is on",
       %{github: github} do
    per_page(2)
    on = flow(%{"events" => ["opened"]})
    off = flow(%{"events" => ["opened"]})
    :ok = GitHubPoll.poll_now()
    kill_live(off)
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :fail, [Flows.stream_id(off)]})
    {:ok, _} = Flows.set_enabled(off, false)
    refute HalC2.Store.metas(HalC2.Store.path(), "flow-github-arm:#{off}:") |> Enum.empty?()

    # More than a look reads: each look goes on from where the last one got to.
    github(github, %{issues: Enum.map(1..14, &item(&1, [], 60 + &1))})
    for _ <- 1..3, do: :ok = GitHubPoll.poll_now()

    assert Enum.sort(receipts(on)) == Enum.sort(Enum.map(1..14, &key(&1, "opened")))
    assert heard(off) == []
    assert Flows.get(off)["triggerError"] == nil
  end

  # Regression: a delivery a Live took after its flow was turned off and on, but
  # before the Live had armed it again, was taken under the arm it had, and wrote
  # its receipt: the flow, armed again, never heard it.
  test "a delivery under an arm its flow was turned on again since is taken by none" do
    flow_id = flow(%{})
    [{live, _}] = Registry.lookup(HalC2.Flows.Registry, flow_id)
    node_id = trigger_of(flow_id)
    arm = :sys.get_state(live).github[node_id]

    trigger = %{
      node_id: node_id,
      payload: %{"kind" => "opened"},
      key: "github:#{node_id}:x",
      arm: arm,
      summary: "Opened",
      coalesce: false
    }

    :ok = :sys.suspend(live)
    :erlang.trace(live, true, [:receive])
    fire = Task.async(fn -> HalC2.Flows.Live.fire(flow_id, trigger) end)
    assert_receive {:trace, ^live, :receive, {:"$gen_call", _, _}}, 5_000
    off = Task.async(fn -> Flows.set_enabled(flow_id, false) end)
    assert_receive {:trace, ^live, :receive, {:"$gen_call", _, _}}, 5_000
    on = Task.async(fn -> Flows.set_enabled(flow_id, true) end)
    assert_receive {:trace, ^live, :receive, {:"$gen_call", _, _}}, 5_000
    :erlang.trace(live, false, [:receive])
    :ok = :sys.resume(live)

    assert {:error, :rearmed} = Task.await(fire)
    {:ok, _} = Task.await(off)
    {:ok, _} = Task.await(on)
    assert HalC2.Flows.Live.receipt(flow_id, trigger.key) == nil
  end

  # Regression: a look that paged through comments all changed in one second
  # lost one when a comment above it went between asks, and with a later one
  # read too, moved its cursor past where the next look could find it.
  test "a comment deleted above a second's next page hides none in it", %{github: github} do
    per_page(2)
    flow_id = flow(%{"events" => ["commented"]})
    :ok = GitHubPoll.poll_now()

    comments = [comment(3001, 7), comment(3002, 7), comment(3003, 7), comment(3004, 7, 800)]
    github(github, %{comments: comments, items: %{7 => item(7)}})
    test = self()

    # The ask stepping through second 60 lists from 59.
    on_ask(github, fn
      {:comments, 1, since} when since == @joined + 59 ->
        github(github, %{comments: tl(comments), items: %{7 => item(7)}})
        send(test, :deleted)

      _ ->
        :ok
    end)

    :ok = GitHubPoll.poll_now()
    assert_received :deleted

    assert key(7, "commented", 3003) in heard(flow_id)
    assert key(7, "commented", 3004) in heard(flow_id)
  end

  # Regression: a look compared the ask it stepped from (a second before) with
  # its cursor, so a second paged through at the cursor itself held nothing, and
  # a later row moved the cursor past a comment a deletion had shifted.
  test "a comment shifted in a paged second at the cursor is heard", %{github: github} do
    per_page(2)
    flow_id = flow(%{"events" => ["commented"]})
    :ok = GitHubPoll.poll_now()

    items = %{7 => item(7)}
    github(github, %{comments: [comment(3001, 7, 100)], items: items})
    :ok = GitHubPoll.poll_now()

    rest = [comment(3002, 7, 100), comment(3003, 7, 100), comment(4001, 7, 800)]
    github(github, %{comments: [comment(3001, 7, 100) | rest], items: items})
    test = self()

    on_ask(github, fn
      {:comments, 1, since} when since == @joined + 99 ->
        github(github, %{comments: rest, items: items})
        send(test, :deleted)

      _ ->
        :ok
    end)

    :ok = GitHubPoll.poll_now()
    assert_received :deleted

    assert key(7, "commented", 3003) in heard(flow_id)
    assert key(7, "commented", 4001) in heard(flow_id)
  end

  # Regression: a look reading a held second again let its cursor go on however
  # that read went, so a second deletion while it paged through hid a comment
  # for good.
  test "two deletions while a look pages through a second hide none", %{github: github} do
    per_page(2)
    flow_id = flow(%{"events" => ["commented"]})
    :ok = GitHubPoll.poll_now()

    items = %{7 => item(7)}
    all = for(id <- 3001..3007, do: comment(id, 7)) ++ [comment(4001, 7, 800)]
    without = fn ids -> %{comments: Enum.reject(all, &(&1["id"] in ids)), items: items} end
    github(github, without.([]))

    # Read forward only, 3003 and 3006 would each move onto a page already read.
    on_ask(github, fn
      {:comments, 1, since} when since == @joined + 59 -> github(github, without.([3001]))
      {:comments, 2, since} when since == @joined + 59 -> github(github, without.([3001, 3002]))
      _ -> :ok
    end)

    :ok = GitHubPoll.poll_now()
    on_ask(github, nil)

    heard = heard(flow_id)
    for id <- [3003, 3006, 4001], do: assert(key(7, "commented", id) in heard)
  end

  # Regression (hal-c2#2143): a look paging through a second whose pages it had
  # read held only rows read before, so when one deletion moved the one unread
  # row onto a page already read, it found nothing new there and moved its
  # cursor past it for good.
  test "one deletion in a second read before hides no row there", %{github: github} do
    per_page(2)
    flow_id = flow(%{"events" => ["commented"]})
    :ok = GitHubPoll.poll_now()

    items = %{7 => item(7)}
    all = for(id <- 3001..3011, do: comment(id, 7)) ++ [comment(4001, 7, 800)]
    github(github, %{comments: all, items: items})

    # The first look stops at its five pages, with 3011 unread.
    :ok = GitHubPoll.poll_now()
    refute key(7, "commented", 3011) in heard(flow_id)
    assert key(7, "commented", 3010) in heard(flow_id)

    # The next reads those five pages again; 3001 goes before it asks the sixth.
    on_ask(github, fn
      {:comments, 5, since} when since == @joined + 59 ->
        github(github, %{comments: tl(all), items: items})

      _ ->
        :ok
    end)

    :ok = GitHubPoll.poll_now()
    on_ask(github, nil)

    assert key(7, "commented", 3011) in heard(flow_id)
    assert key(7, "commented", 4001) in heard(flow_id)
  end

  # Regression: a look capped its cursor only for the first second it paged
  # through, and only when that was past the cursor, so a row shifted onto a page
  # read already in a later second was behind the next look; and a look so capped
  # dropped its floor, so the next one, reading it, took it as made before it.
  test "a row shifted in a later paged second is heard, though made before it",
       %{github: github} do
    per_page(2)
    flow_id = flow(%{"events" => ["commented"]})
    :ok = GitHubPoll.poll_now()

    items = %{7 => item(7)}
    github(github, %{comments: [comment(1000, 7, 100)], items: items})
    :ok = GitHubPoll.poll_now()

    # A full page in a second behind the cursor, a full page in one past it, a
    # comment above that one deleted between its pages, and one ten minutes on.
    edited = %{comment(3003, 7, 150) | "created_at" => at(120)}
    shown = for(id <- 2001..2003, do: comment(id, 7, 90)) ++ [comment(1000, 7, 100)]
    later = [comment(3002, 7, 150), edited, comment(4001, 7, 800)]
    github(github, %{comments: shown ++ [comment(3001, 7, 150) | later], items: items})

    on_ask(github, fn
      {:comments, 1, since} when since == @joined + 149 ->
        github(github, %{comments: shown ++ later, items: items})

      _ ->
        :ok
    end)

    :ok = GitHubPoll.poll_now()
    on_ask(github, nil)

    assert key(7, "commented", 3003) in heard(flow_id)
    assert key(7, "commented", 4001) in heard(flow_id)
  end

  # Regression: an item read again with its labels changed in the second it was
  # read had the same change, so its new label's event was never asked for.
  test "a label put on in the second its item was read is heard", %{github: github} do
    flow_id = flow(%{"events" => ["labelled"]})
    :ok = GitHubPoll.poll_now()

    github(github, %{issues: [item(7, [], -3600, 70)]})
    :ok = GitHubPoll.poll_now()
    :ok = GitHubPoll.poll_now()
    # Read new, then once more as of the newest second read.
    assert [_, _] = asked(github, {:events, 7})

    github(github, %{
      issues: [item(7, ["bug"], -3600, 70)],
      events: %{7 => [labelled(5001, "bug", 70)]}
    })

    :ok = GitHubPoll.poll_now()
    assert [_, _, _] = asked(github, {:events, 7})
    assert heard(flow_id) == [key(7, "labelled", 5001)]

    # Once a look reads that second again and finds nothing new, no more.
    for _ <- 1..3, do: :ok = GitHubPoll.poll_now()
    assert [_, _, _, _] = asked(github, {:events, 7})
  end

  defp unlabelled(id, label, at),
    do: %{labelled(id, label, at) | "event" => "unlabeled"}

  # Regression: a label put on and taken off in the second the look read its
  # item left the item as read, so its event was never asked for.
  for variant <- [:changed, :unchanged] do
    test "a label put on and off in the second its item was read is heard (#{variant} feed)",
         %{github: github} do
      flow_id = flow(%{"events" => ["labelled"]})
      :ok = GitHubPoll.poll_now()

      # A 304 answers only an ask from where the last one asked, so the cursor is
      # at 70 before the look that reads 7.
      shown = [item(6, [], -3600, 70), item(7, [], -3600, 70)]
      github(github, %{issues: [hd(shown)]})
      :ok = GitHubPoll.poll_now()
      github(github, %{issues: shown})
      :ok = GitHubPoll.poll_now()
      forget(github)

      events = %{7 => [labelled(5001, "bug", 70), unlabelled(5002, "bug", 70)]}

      if unquote(variant) == :changed,
        do: github(github, %{issues: shown ++ [item(8, [], 90)], events: events}),
        else: github(github, %{issues: shown, events: events})

      :ok = GitHubPoll.poll_now()

      if unquote(variant) == :unchanged do
        tag = "\"#{:erlang.phash2(shown)}\""
        assert [{1, ^tag}] = asked(github, :issues)
      end

      assert [_] = asked(github, {:events, 7})
      assert heard(flow_id) == [key(7, "labelled", 5001)]

      # A one-time read: the second is over.
      :ok = GitHubPoll.poll_now()
      :ok = GitHubPoll.poll_now()
      assert [_] = asked(github, {:events, 7})
      assert heard(flow_id) == [key(7, "labelled", 5001)]
    end
  end

  # Regression: an item's issue events were read to their end in one look, so one
  # long item cost more than the twenty pages a look may ask.
  test "a look asks at most twenty pages of one item's events, and the next reads on",
       %{github: github} do
    per_page(2)
    flow_id = flow(%{"events" => ["labelled"]})
    :ok = GitHubPoll.poll_now()

    history = for(n <- 1..44, do: closed(6000 + n, 70)) ++ [labelled(5001, "bug", 70)]
    github(github, %{issues: [item(7, ["bug"], -3600, 70)], events: %{7 => history}})
    forget(github)

    :ok = GitHubPoll.poll_now()
    assert length(asked(github, {:events, 7})) == 20
    assert heard(flow_id) == []
    forget(github)

    :ok = GitHubPoll.poll_now()
    assert Enum.map(asked(github, {:events, 7}), &elem(&1, 0)) == [21, 22, 23]
    assert heard(flow_id) == [key(7, "labelled", 5001)]
  end

  # Regression: a flow that is on with no arm record yet (its Live never started)
  # held back no look, so the cursor, what was read and the ETag moved on, and
  # the flow, once started, never heard what happened before.
  test "a flow on with no arm yet holds the cursor until it hears", %{github: github} do
    healthy = flow(%{})
    :ok = GitHubPoll.poll_now()
    stored = HalC2.Store.meta(HalC2.Store.path(), "flow-github:" <> @watch)

    {:ok, %{"id" => waiting}} = Flows.create("Waiting")
    trigger(waiting, %{})
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :fail, [Flows.stream_id(waiting)]})
    {:ok, _} = Flows.set_enabled(waiting, true)

    github(github, %{issues: [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()
    # One ten minutes and more on, past what a look reads again behind its cursor.
    github(github, %{issues: [item(1, [], 60), item(2, [], 1000)]})
    :ok = GitHubPoll.poll_now()
    :ok = GitHubPoll.poll_now()

    assert HalC2.Store.meta(HalC2.Store.path(), "flow-github:" <> @watch) == stored
    assert Enum.sort(heard(healthy)) == [key(1, "opened"), key(2, "opened")]

    Application.delete_env(:hal_c2, :streams_hook)
    :ok = GitHubPoll.poll_now()

    assert Enum.sort(heard(waiting)) == [key(1, "opened"), key(2, "opened")]
    assert Enum.sort(heard(healthy)) == [key(1, "opened"), key(2, "opened")]
  end

  # Regression: a label put on just after an opening the node heard under an
  # earlier turning on was taken as part of that run, though the node was turned
  # off and on since.
  test "a label after a turning off and on starts its own run though the opening ran",
       %{github: github, clock: clock} do
    flow_id = flow(%{})
    :ok = GitHubPoll.poll_now()

    tick(clock, 60)
    github(github, %{issues: [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(1, "opened")]

    {:ok, _} = Flows.set_enabled(flow_id, false)
    tick(clock, 2)
    {:ok, _} = Flows.set_enabled(flow_id, true)

    github(github, %{
      issues: [item(1, ["bug"], 60, 63)],
      events: %{1 => [labelled(5001, "bug", 63)]}
    })

    :ok = GitHubPoll.poll_now()
    assert Enum.sort(heard(flow_id)) == [key(1, "labelled", 5001), key(1, "opened")]
  end

  # Regression: a startup failure of one turning on was written on the flow after
  # it had been turned off and on again, and showed on the later turning on.
  test "a trigger error of an earlier turning on is not shown on a later one" do
    flow_id = flow(%{})
    earlier = Flows.get(flow_id)["enabledId"]
    {:ok, _} = Flows.set_enabled(flow_id, false)
    {:ok, _} = Flows.set_enabled(flow_id, true)
    now = Flows.get(flow_id)["enabledId"]

    Flows.set_trigger_error(flow_id, "could not start", earlier)
    assert Flows.get(flow_id)["triggerError"] == nil
    Flows.set_trigger_error(flow_id, "could not start", now)
    assert Flows.get(flow_id)["triggerError"] == "could not start"
  end

  # Regression: an edit commits before the flow's Live arms again, so a delivery
  # the Live took in between was taken under the settings the node had left.
  test "a delivery taken before an edited node is armed again is refused" do
    flow_id = flow(%{})
    [{live, _}] = Registry.lookup(HalC2.Flows.Registry, flow_id)
    node_id = trigger_of(flow_id)
    arm = :sys.get_state(live).github[node_id]

    trigger = %{
      node_id: node_id,
      payload: %{"kind" => "opened"},
      key: "github:#{node_id}:x",
      arm: arm,
      summary: "Opened",
      coalesce: false
    }

    :ok = :sys.suspend(live)
    :erlang.trace(live, true, [:receive])
    fire = Task.async(fn -> HalC2.Flows.Live.fire(flow_id, trigger) end)
    assert_receive {:trace, ^live, :receive, {:"$gen_call", _, {:fire, _, _}}}, 5_000

    edit =
      Task.async(fn ->
        Flows.update_node(%{
          "flowId" => flow_id,
          "nodeId" => node_id,
          "config" => %{"repository" => "acme/gadgets"}
        })
      end)

    assert_receive {:trace, ^live, :receive, {:"$gen_call", _, :rearm}}, 5_000
    :erlang.trace(live, false, [:receive])
    :ok = :sys.resume(live)

    assert {:error, :rearmed} = Task.await(fire)
    {:ok, _} = Task.await(edit)
    assert HalC2.Flows.Live.receipt(flow_id, trigger.key) == nil

    # A delivery whose key already started a run is still answered with it.
    {:ok, _} =
      Flows.update_node(%{
        "flowId" => flow_id,
        "nodeId" => node_id,
        "config" => %{"repository" => @repo}
      })

    arm = :sys.get_state(live).github[node_id]
    assert {:ok, run} = HalC2.Flows.Live.fire(flow_id, %{trigger | arm: arm})
    assert {:ok, ^run} = HalC2.Flows.Live.fire(flow_id, %{trigger | arm: :gone})
  end

  # Regression: a look read the issue events of every item changed, however many,
  # before delivering anything or looking at another repository.
  test "a look reads the labels of twenty items, and the next reads on", %{github: github} do
    flow_id = flow(%{"events" => ["labelled"]})
    :ok = GitHubPoll.poll_now()

    github(github, %{
      issues: for(n <- 1..22, do: item(n, ["bug"], -3600, 60 + n)),
      events: Map.new(1..22, &{&1, [labelled(5000 + &1, "bug", 60 + &1)]})
    })

    :ok = GitHubPoll.poll_now()
    assert length(heard(flow_id)) == 20
    assert asked(github, {:events, 21}) == []

    # Twenty runs are kept; a receipt each says all were started.
    :ok = GitHubPoll.poll_now()

    assert Enum.sort(receipts(flow_id)) ==
             Enum.sort(for n <- 1..22, do: key(n, "labelled", 5000 + n))

    assert [_] = asked(github, {:events, 1})
  end

  # Regression: an item read again in case whose events failed on a late page
  # counted one ask, not every page asked before it, so the next item read on
  # past the twenty pages a look may ask.
  test "a late page failing for an item read again counts every page asked",
       %{github: github} do
    per_page(2)
    flow_id = flow(%{"events" => ["labelled"]})
    :ok = GitHubPoll.poll_now()

    issues = [item(7, [], -3600, 70), item(8, [], -3600, 70)]
    github(github, %{issues: issues})
    :ok = GitHubPoll.poll_now()

    # The next look reads both again in case, and 7 fails on its nineteenth page.
    long = fn n -> for i <- 1..44, do: closed(n * 1000 + i, 70) end

    github(github, %{
      issues: issues,
      events: %{7 => long.(7), 8 => long.(8)},
      failing: [{{:events, 7}, 19}]
    })

    forget(github)
    :ok = GitHubPoll.poll_now()

    assert length(asked(github, {:events, 7})) == 19
    assert length(asked(github, {:events, 8})) == 1
    assert heard(flow_id) == []
  end

  # Regression: turned off and on within the second its item opened, a node took
  # a label put on just after as part of the opening its earlier turning on
  # heard, as both turnings on hear from that second.
  test "a label after a turning off and on in the opening's second starts its own run",
       %{github: github, clock: clock} do
    flow_id = flow(%{})
    :ok = GitHubPoll.poll_now()

    tick(clock, 60)
    github(github, %{issues: [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(1, "opened")]

    {:ok, _} = Flows.set_enabled(flow_id, false)
    {:ok, _} = Flows.set_enabled(flow_id, true)

    github(github, %{
      issues: [item(1, ["bug"], 60, 61)],
      events: %{1 => [labelled(5001, "bug", 61)]}
    })

    :ok = GitHubPoll.poll_now()
    assert Enum.sort(heard(flow_id)) == [key(1, "labelled", 5001), key(1, "opened")]
  end

  # Holds the flow's Live as it is to append a run to the flow's stream (the
  # streams_hook stage), until the test lets it go.
  def hold_queue(test, :ensured, _stream) do
    {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)

    if Enum.any?(stack, &match?({HalC2.Flows.Live, :queue, 3, _}, &1)) do
      send(test, {:queue_held, self()})

      receive do
        :queue_go -> :ok
      after
        10_000 -> :ok
      end
    end

    :ok
  end

  def hold_queue(_test, _stage, _stream), do: :ok

  # Regression: an edit committed after the Live compared the node's settings
  # but before it queued the run, which then ran the edited node on the payload
  # of the repository it had left.
  test "an edit committed as a delivery's run is queued refuses the delivery" do
    flow_id = flow(%{})
    [{live, _}] = Registry.lookup(HalC2.Flows.Registry, flow_id)
    node_id = trigger_of(flow_id)
    stream = Flows.stream_id(flow_id)

    trigger = %{
      node_id: node_id,
      payload: %{"kind" => "opened"},
      key: "github:#{node_id}:x",
      arm: :sys.get_state(live).github[node_id],
      summary: "Opened",
      coalesce: false
    }

    :ok = Streams.watch(stream, self())
    assert_receive {:hal_c2_stream, _, {:live, _}}
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :hold_queue, [self()]})
    fire = Task.async(fn -> HalC2.Flows.Live.fire(flow_id, trigger) end)
    assert_receive {:queue_held, ^live}, 5_000
    Application.delete_env(:hal_c2, :streams_hook)

    # The edit commits, then waits for the held Live to arm the node again.
    edit =
      Task.async(fn ->
        Flows.update_node(%{
          "flowId" => flow_id,
          "nodeId" => node_id,
          "config" => %{"repository" => "acme/gadgets"}
        })
      end)

    assert_receive {:hal_c2_stream, _, {:changed, _}}, 5_000
    send(live, :queue_go)

    assert {:error, :rearmed} = Task.await(fire)
    {:ok, _} = Task.await(edit)
    assert HalC2.Flows.Live.receipt(flow_id, trigger.key) == nil
    assert heard(flow_id) == []
  end

  # Regression: a look held only seconds at or past its cursor, so one paged
  # through behind it, where comments GitHub showed late lost one to a deletion,
  # let a later comment move the cursor past it.
  test "a comment shifted in a paged second behind the cursor is heard", %{github: github} do
    per_page(2)
    flow_id = flow(%{"events" => ["commented"]})
    :ok = GitHubPoll.poll_now()

    items = %{7 => item(7)}
    github(github, %{comments: [comment(1000, 7, 100)], items: items})
    :ok = GitHubPoll.poll_now()

    # Shown late at 90, behind the cursor at 100: one above goes as the look
    # pages through 90, and one comes ten minutes on.
    late = for id <- 2001..2003, do: comment(id, 7, 90)
    rest = tl(late) ++ [comment(1000, 7, 100), comment(4001, 7, 800)]
    github(github, %{comments: [hd(late) | rest], items: items})

    on_ask(github, fn
      {:comments, 1, since} when since == @joined + 89 ->
        github(github, %{comments: rest, items: items})

      _ ->
        :ok
    end)

    :ok = GitHubPoll.poll_now()
    on_ask(github, nil)

    assert key(7, "commented", 2003) in heard(flow_id)
    assert key(7, "commented", 4001) in heard(flow_id)
  end

  # Regression: the poller's own rounds looked on an MC started with
  # HAL_C2_MC_NO_AUTO_ACTIONS, so a scratch copy of real data started agents.
  test "an MC without auto actions looks only when asked", %{github: github} do
    flow_id = flow(%{})
    previous = Application.fetch_env(:hal_c2, :auto_actions)
    Application.put_env(:hal_c2, :auto_actions, false)

    on_exit(fn ->
      with {:ok, value} <- previous, do: Application.put_env(:hal_c2, :auto_actions, value)
      if previous == :error, do: Application.delete_env(:hal_c2, :auto_actions)
    end)

    github(github, %{issues: [item(1, [], 60)]})
    forget(github)
    send(GitHubPoll, :tick)
    _ = :sys.get_state(GitHubPoll)

    assert asked(github, :issues) == []
    assert heard(flow_id) == []

    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(1, "opened")]
  end

  # Regression: an item read again for its newest second that ran out of pages was
  # all a look kept, so one finished before it was read again from its start, and
  # two long items took turns without end.
  test "two long items read across looks are each read once to their end",
       %{github: github} do
    per_page(2)
    flow_id = flow(%{"events" => ["labelled"]})
    :ok = GitHubPoll.poll_now()

    long = fn n ->
      for(i <- 1..44, do: closed(n * 1000 + i, 70)) ++ [labelled(n * 1000 + 99, "bug", 70)]
    end

    github(github, %{
      issues: [item(7, ["bug"], -3600, 70), item(8, ["bug"], -3600, 70)],
      events: %{7 => long.(7), 8 => long.(8)}
    })

    forget(github)
    for _ <- 1..5, do: :ok = GitHubPoll.poll_now()

    assert length(asked(github, {:events, 7})) == 23
    assert length(asked(github, {:events, 8})) == 23
    assert Enum.sort(heard(flow_id)) == [key(7, "labelled", 7099), key(8, "labelled", 8099)]
  end

  # Regression: an item whose events failed as it was read again for its newest
  # second was dropped once a look read a later item, so a label put on and off in
  # that second was never heard.
  test "an item whose events fail is read again once they answer, after newer items",
       %{github: github} do
    flow_id = flow(%{"events" => ["labelled"]})
    :ok = GitHubPoll.poll_now()

    github(github, %{issues: [item(7, [], -3600, 70)]})
    :ok = GitHubPoll.poll_now()

    issues = [item(7, [], -3600, 70), item(8, [], -3600, 870)]
    events = %{7 => [labelled(5001, "bug", 70), unlabelled(5002, "bug", 70)]}
    github(github, %{issues: issues, events: events, failing: [{{:events, 7}, 1}]})
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == []
    assert Flows.get(flow_id)["triggerError"] =~ "#7"

    github(github, %{issues: issues, events: events})
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(7, "labelled", 5001)]
    assert Flows.get(flow_id)["triggerError"] == nil
  end

  # Regression: a look while a node's new settings were committed but not yet armed
  # heard under the old ones, and moved the cursor past what the new ones hear.
  test "a look while a node's new settings wait to be armed holds the cursor",
       %{github: github} do
    flow_id = flow(%{"events" => ["commented"], "label" => "nope"})
    node_id = trigger_of(flow_id)
    :ok = GitHubPoll.poll_now()

    [{live, _}] = Registry.lookup(HalC2.Flows.Registry, flow_id)
    :ok = :sys.suspend(live)
    :erlang.trace(live, true, [:receive])

    edit =
      Task.async(fn ->
        Flows.update_node(%{
          "flowId" => flow_id,
          "nodeId" => node_id,
          "config" => %{"repository" => @repo, "events" => ["opened"], "label" => nil}
        })
      end)

    assert_receive {:trace, ^live, :receive, {:"$gen_call", _, :rearm}}, 5_000
    :erlang.trace(live, false, [:receive])

    # Ten minutes and more apart, past what a look reads again behind its cursor.
    github(github, %{issues: [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()
    github(github, %{issues: [item(1, [], 60), item(2, [], 1000)]})
    :ok = GitHubPoll.poll_now()

    :ok = :sys.resume(live)
    {:ok, _} = Task.await(edit)
    :ok = GitHubPoll.poll_now()

    assert Enum.sort(heard(flow_id)) == [key(1, "opened"), key(2, "opened")]
  end

  # Regression: a Live started again after a crash took a node pointed elsewhere
  # while it was down for its turning on's first arming, so the node heard the new
  # repository from when the flow was turned on.
  test "a node pointed elsewhere while its Live is down hears from when it is armed",
       %{github: github, clock: clock} do
    flow_id = flow(%{"repository" => "acme/gadgets"})
    node_id = trigger_of(flow_id)
    :ok = GitHubPoll.poll_now()

    kill_live(flow_id)
    tick(clock, 100)

    {:ok, _} =
      Flows.update_node(%{
        "flowId" => flow_id,
        "nodeId" => node_id,
        "config" => %{"repository" => @repo}
      })

    github(github, %{issues: [item(1, [], 50), item(2, [], 150)]})
    :ok = GitHubPoll.poll_now()
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(2, "opened")]
  end

  # Regression: a node pointed away and back before its flow's Live ever armed
  # heard its repository from when the flow was turned on, so what happened while
  # it watched another.
  test "a node pointed away and back before its Live arms hears from its return",
       %{github: github, clock: clock} do
    {:ok, %{"id" => flow_id}} = Flows.create("Triage")
    node_id = trigger(flow_id, %{})
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :fail, [Flows.stream_id(flow_id)]})
    {:ok, %{"enabled" => true}} = Flows.set_enabled(flow_id, true)

    for {repository, wait} <- [{"acme/gadgets", 100}, {@repo, 100}] do
      tick(clock, wait)

      {:ok, _} =
        Flows.update_node(%{
          "flowId" => flow_id,
          "nodeId" => node_id,
          "config" => %{"repository" => repository}
        })
    end

    tick(clock, 100)
    github(github, %{issues: [item(1, [], 150), item(2, [], 250)]})
    Application.delete_env(:hal_c2, :streams_hook)
    :ok = GitHubPoll.poll_now()
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(2, "opened")]
  end

  # Regression: turning on a flow already on answered the flow as read before its
  # Live armed, an earlier start's error still on it.
  test "a flow turned on again that arms answers without its old error" do
    flow_id = flow(%{})
    on = Flows.get(flow_id)["enabledId"]
    {:ok, _} = Flows.set_trigger_error(flow_id, "The flow could not start: busy", on)

    {:ok, shown} = Flows.set_enabled(flow_id, true)

    assert shown["triggerError"] == nil
    assert Flows.get(flow_id)["triggerError"] == nil
  end

  # Regression: a look that cleared its flow's trigger error cleared it for a
  # turning on after the one it looked under.
  test "a trigger error of a later turning on is not cleared by an earlier one" do
    flow_id = flow(%{})
    earlier = Flows.get(flow_id)["enabledId"]
    {:ok, _} = Flows.set_enabled(flow_id, false)
    {:ok, _} = Flows.set_enabled(flow_id, true)
    now = Flows.get(flow_id)["enabledId"]
    {:ok, _} = Flows.set_trigger_error(flow_id, "could not start", now)

    Flows.set_trigger_error(flow_id, nil, earlier)
    assert Flows.get(flow_id)["triggerError"] == "could not start"
    Flows.set_trigger_error(flow_id, nil, now)
    assert Flows.get(flow_id)["triggerError"] == nil
  end

  # Regression: GitHub answers an item gone and a repository this sign-in no longer
  # sees alike, so an item waiting on its labels was dropped for good when the
  # repository went out of sight.
  test "an item waiting on its labels while the repository is out of sight is read once it is back",
       %{github: github} do
    flow_id = flow(%{"events" => ["labelled"]})
    :ok = GitHubPoll.poll_now()

    # Item 8 is the newest, so only what waits reads item 7 again.
    issues = [item(7, [], -3600, 70), item(8, [], -3600, 870)]
    events = %{7 => [labelled(5001, "bug", 70)]}
    github(github, %{issues: issues, events: events})
    hidden = [{:events, 7}, {:events, 8}, :repository]

    on_ask(github, fn
      {:comments, _, _} -> github(github, %{issues: issues, events: events, gone: hidden})
      _ -> :ok
    end)

    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == []
    assert Flows.get(flow_id)["triggerError"] =~ "#7"

    on_ask(github, nil)
    github(github, %{issues: issues, events: events})
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(7, "labelled", 5001)]
    assert Flows.get(flow_id)["triggerError"] == nil
  end

  test "an item GitHub has no more, in a repository it answers, is dropped", %{github: github} do
    flow_id = flow(%{"events" => ["labelled"]})
    :ok = GitHubPoll.poll_now()

    github(github, %{
      issues: [item(7, [], -3600, 70), item(8, [], -3600, 870)],
      gone: [{:events, 7}]
    })

    :ok = GitHubPoll.poll_now()
    assert Flows.get(flow_id)["triggerError"] == nil
    forget(github)

    :ok = GitHubPoll.poll_now()
    assert asked(github, {:events, 7}) == []
  end

  # Regression: a node's binding took the time after its edit committed, so a Live
  # that armed it late missed what happened while the edit committed.
  test "a node pointed at a repository hears from before its edit committed",
       %{github: github, clock: clock} do
    {:ok, %{"id" => flow_id}} = Flows.create("Triage")
    node_id = trigger(flow_id, %{"repository" => nil})
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :fail, [Flows.stream_id(flow_id)]})
    {:ok, %{"enabled" => true}} = Flows.set_enabled(flow_id, true)
    tick(clock, 100)

    # The edit's own clock reads a minute on once it has committed.
    Application.put_env(:hal_c2, :flow_github_clock, fn ->
      committed? =
        Process.get(:edit) &&
          Streams.get(Flows.stream_id(flow_id), "flowNode", node_id)["config"]["repository"] ==
            @repo

      DateTime.from_unix!(Agent.get(clock, & &1) + if(committed?, do: 60, else: 0))
    end)

    Process.put(:edit, true)

    {:ok, _} =
      Flows.update_node(%{
        "flowId" => flow_id,
        "nodeId" => node_id,
        "config" => %{"repository" => @repo}
      })

    Process.delete(:edit)
    tick(clock, 100)
    github(github, %{issues: [item(1, [], 130)]})
    Application.delete_env(:hal_c2, :streams_hook)
    :ok = GitHubPoll.poll_now()
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(1, "opened")]
  end

  # Regression: a node's binding was written after its edit committed, in the
  # order edits got there, so an edit keeping its repository that committed after
  # the pointing but got there first bound the node from its own, later, time.
  test "an edit that keeps a node's repository keeps when it was pointed there",
       %{github: github, clock: clock} do
    {:ok, %{"id" => flow_id}} = Flows.create("Triage")
    node_id = trigger(flow_id, %{"repository" => nil})
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :fail, [Flows.stream_id(flow_id)]})
    {:ok, %{"enabled" => true}} = Flows.set_enabled(flow_id, true)
    tick(clock, 100)

    # The pointing commits, then waits while a later edit commits and returns.
    stream = Streams.ensure(Flows.stream_id(flow_id))
    :ok = Streams.watch(Flows.stream_id(flow_id), self())
    assert_receive {:hal_c2_stream, _, {:live, _}}
    :ok = :sys.suspend(stream)
    :erlang.trace(stream, true, [:receive])

    edit = fn input ->
      Flows.update_node(Map.merge(%{"flowId" => flow_id, "nodeId" => node_id}, input))
    end

    point = Task.async(fn -> edit.(%{"config" => %{"repository" => @repo}}) end)
    pid = point.pid

    assert_receive {:trace, ^stream, :receive, {:"$gen_call", {^pid, _}, {:transact, _, _, _}}},
                   5_000

    :erlang.trace(stream, false, [:receive])
    :erlang.suspend_process(pid)
    :ok = :sys.resume(stream)
    assert_receive {:hal_c2_stream, _, {:changed, _}}, 5_000

    tick(clock, 100)
    {:ok, _} = edit.(%{"collapsed" => true})
    true = :erlang.resume_process(pid)
    {:ok, _} = Task.await(point)

    github(github, %{issues: [item(1, [], 150)]})
    Application.delete_env(:hal_c2, :streams_hook)
    :ok = GitHubPoll.poll_now()
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(1, "opened")]
  end

  # Regression: a node pointed at nothing kept when it was first pointed at its
  # repository, so pointed back before its Live armed it, it heard what happened
  # while it watched nothing.
  test "a node pointed at nothing and back hears from when it was pointed back",
       %{github: github, clock: clock} do
    {:ok, %{"id" => flow_id}} = Flows.create("Triage")
    node_id = trigger(flow_id, %{})
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :fail, [Flows.stream_id(flow_id)]})
    {:ok, %{"enabled" => true}} = Flows.set_enabled(flow_id, true)

    tick(clock, 100)
    point(flow_id, node_id, nil)
    tick(clock, 100)
    point(flow_id, node_id, @repo)
    tick(clock, 100)
    github(github, %{issues: [item(1, [], 150), item(2, [], 250)]})
    Application.delete_env(:hal_c2, :streams_hook)
    :ok = GitHubPoll.poll_now()
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(2, "opened")]
  end

  # Regression: and pointed back after its Live armed it, but while the Live was
  # down, it kept its arm, and heard the same.
  test "a node armed, then pointed at nothing and back while its Live is down, hears no gap",
       %{github: github, clock: clock} do
    flow_id = flow(%{})
    node_id = trigger_of(flow_id)
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :fail, [Flows.stream_id(flow_id)]})
    kill_live(flow_id)
    tick(clock, 100)
    point(flow_id, node_id, nil)
    tick(clock, 100)
    point(flow_id, node_id, @repo)
    tick(clock, 100)
    github(github, %{issues: [item(1, [], 150)]})
    Application.delete_env(:hal_c2, :streams_hook)
    :ok = GitHubPoll.poll_now()
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == []
  end

  # Regression: arm meta keys were split on `:` into three parts, which dropped
  # shipped plugin flows whose ids contain colons (`plugin:<pluginId>:<flowId>`).
  test "a shipped plugin flow whose id contains colons arms and hears events",
       %{github: github} do
    flow_id = HalC2.Flows.Shipped.id("issue-tracker", "triage")
    at = HalC2.Orchestration.Entities.now()

    flow = %{
      "id" => flow_id,
      "name" => "Triage opened issues",
      "enabled" => false,
      "concurrency" => 1,
      "owner" => nil,
      "held" => nil,
      "createdAt" => at,
      "updatedAt" => at
    }

    {:ok, _} =
      Streams.transact(Flows.index(), :flow, fn _ ->
        {[{"flow", flow_id, HalC2.Patch.diff(nil, flow)}], {:ok, flow}}
      end)

    trigger_id = trigger(flow_id, %{"events" => ["opened"]})

    {:ok, writer} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => "state.write",
        "position" => %{"x" => 300, "y" => 0}
      })

    {:ok, _} =
      Flows.connect(%{
        "flowId" => flow_id,
        "from" => %{"nodeId" => trigger_id, "port" => "text"},
        "to" => %{"nodeId" => writer["id"], "port" => "value"}
      })

    {:ok, _} = Flows.set_enabled(flow_id, true)
    :ok = GitHubPoll.poll_now()

    github(github, %{issues: [item(12, [], 60)]})
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(12, "opened")]
  end

  test "armed_watch_info/0 returns %{} and armed_repositories/0 returns [] when :auto_actions is false" do
    repo_key = "github.com/#{@repo}"
    _flow_id = flow(%{"everyMinutes" => 3})
    assert %{^repo_key => %{every_ms: 180_000}} = GitHubPoll.armed_watch_info()
    assert repo_key in GitHubPoll.armed_repositories()

    previous = Application.fetch_env(:hal_c2, :auto_actions)
    Application.put_env(:hal_c2, :auto_actions, false)

    on_exit(fn ->
      with {:ok, value} <- previous, do: Application.put_env(:hal_c2, :auto_actions, value)
      if previous == :error, do: Application.delete_env(:hal_c2, :auto_actions)
    end)

    assert GitHubPoll.armed_watch_info() == %{}
    assert GitHubPoll.armed_repositories() == []
  end

  test "armed_watch_info/0 reports the shortest every_ms across local flows watching a repository" do
    repo_key = "github.com/#{@repo}"
    _slow = flow(%{"everyMinutes" => 60})
    assert %{^repo_key => %{every_ms: 3_600_000}} = GitHubPoll.armed_watch_info()

    _fast = flow(%{"everyMinutes" => 2})
    assert %{^repo_key => %{every_ms: 120_000}} = GitHubPoll.armed_watch_info()
  end

  # A leader reads pull request heads for a peer whose nodes hear `pushed`, though
  # none of its own do.
  test "armed_watch_info/0 tells a peer whether some local node hears pushes" do
    repo_key = "github.com/#{@repo}"
    _opened = flow(%{"events" => ["opened"]})
    assert %{^repo_key => %{hears_pushed: false}} = GitHubPoll.armed_watch_info()

    _pushed = flow(%{"events" => ["pushed"]})
    assert %{^repo_key => %{hears_pushed: true}} = GitHubPoll.armed_watch_info()
  end

  test "deliver_peer_events/2 returns an error instead of :ok when wake/0 fails for a flow watching the repo" do
    healthy = flow(%{})
    failing = flow(%{})
    :ok = GitHubPoll.poll_now()
    kill_live(failing)
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :fail, [Flows.stream_id(failing)]})

    {repo, event} = peer_event()
    assert {:error, message} = GitHubPoll.deliver_peer_events(repo, [event])
    assert message =~ "could not start"
    assert heard(healthy) == [key(42, "opened")]
    assert heard(failing) == []
  end

  # Regression: it answered `:rearmed`, as the flow still counted as running.
  test "deliver_peer_events/2 returns the error of a flow whose Live died a moment ago" do
    healthy = flow(%{})
    failing = flow(%{})
    :ok = GitHubPoll.poll_now()
    names = kill_live_still_named(failing)
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :fail, [Flows.stream_id(failing)]})

    {repo, event} = peer_event()
    assert {:error, message} = GitHubPoll.deliver_peer_events(repo, [event])
    :ok = :sys.resume(names)

    assert message =~ "could not start"
    assert heard(healthy) == [key(42, "opened")]
    assert heard(failing) == []
  end

  # A repository and an item opened in it, as its leader sends them to a peer.
  defp peer_event do
    repo = %{"key" => @watch, "host" => "github.com", "owner" => "acme", "name" => "widgets"}

    event = %{
      "type" => "github.opened",
      "kind" => "opened",
      "repository" => @repo,
      "number" => 42,
      "item" => HalC2.Flows.GitHubEvents.item(item(42, [], 60), @repo),
      "label" => nil,
      "comment" => nil,
      "at" => at(60)
    }

    {repo, event}
  end

  test "reduce_fan_out_results/3 distinguishes unreachable/incompatible peers from reachable failures" do
    repo_key = "github.com/#{@repo}"

    assert GitHubPoll.reduce_fan_out_results(
             [:a@host, :b@host, :c@host],
             [
               {:ok, :ok},
               {:error, {:erpc, :noconnection}},
               {:error, {:exception, :undef, []}}
             ],
             repo_key
           ) == {[:a@host], false}

    for failure <- [
          {:ok, :rearmed},
          {:ok, {:error, "flow failed"}},
          {:error, {:erpc, :timeout}},
          {:exit, {:exception, :killed}}
        ] do
      assert GitHubPoll.reduce_fan_out_results(
               [:a@host, :b@host],
               [{:ok, :ok}, failure],
               repo_key
             ) == {[:a@host], true}
    end
  end

  defp point(flow_id, node_id, repo) do
    {:ok, _} =
      Flows.update_node(%{
        "flowId" => flow_id,
        "nodeId" => node_id,
        "config" => %{"repository" => repo}
      })
  end

  defp pr_item(number, labels, created, updated) do
    item(number, labels, created, updated)
    |> Map.put("html_url", "https://github.com/#{@repo}/pull/#{number}")
    |> Map.put("pull_request", %{})
  end

  defp pull(number, sha, updated, state \\ "open") do
    %{
      "number" => number,
      "title" => "Item #{number}",
      "html_url" => "https://github.com/#{@repo}/pull/#{number}",
      "state" => state,
      "labels" => [],
      "user" => %{"login" => "dana"},
      "created_at" => at(-3600),
      "updated_at" => at(updated),
      "head" => %{"sha" => sha}
    }
  end

  test "a flow listening for pushed hears new commits on a PR without firing on open, comments, or close",
       %{github: github} do
    flow_id = flow(%{"events" => ["opened", "pushed"]})
    :ok = GitHubPoll.poll_now()

    # Opening PR #1 records sha1 and fires only opened (not pushed).
    github(github, %{
      issues: [pr_item(1, [], 60, 60)],
      pulls: %{1 => pull(1, "sha1", 60)}
    })

    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(1, "opened")]

    # A comment updates the PR row without changing head.sha: no pushed event.
    github(github, %{
      issues: [pr_item(1, [], 60, 90)],
      pulls: %{1 => pull(1, "sha1", 90)}
    })

    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(1, "opened")]

    # Pushing sha2 fires pushed once, keyed by sha2.
    github(github, %{
      issues: [pr_item(1, [], 60, 120)],
      pulls: %{1 => pull(1, "sha2", 120)}
    })

    :ok = GitHubPoll.poll_now()
    assert Enum.sort(heard(flow_id)) == [key(1, "opened"), key(1, "pushed", "sha2")]

    # Polling again with no changes does not refire; closing does not fire pushed.
    github(github, %{
      issues: [pr_item(1, [], 60, 150) |> Map.put("state", "closed")],
      pulls: %{1 => pull(1, "sha2", 150, "closed")}
    })

    :ok = GitHubPoll.poll_now()
    assert Enum.sort(heard(flow_id)) == [key(1, "opened"), key(1, "pushed", "sha2")]
  end

  test "a pre-existing PR pushed after arming fires pushed, and a transient PR read failure retries",
       %{github: github} do
    # PR #2 is open before the flow arms: arming reads its head as it stands.
    github(github, %{pulls: %{2 => pull(2, "sha-old", -3600)}})
    flow_id = flow(%{"events" => ["pushed"]})
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == []

    # A push updates it, but the first /pulls/2 call fails.
    github(github, %{
      issues: [pr_item(2, [], -3600, 60)],
      pulls: %{2 => pull(2, "sha-new", 60)},
      failing: [{{:pull, 2}, 1}]
    })

    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == []

    # On the next look, /pulls/2 succeeds and the pending push is delivered.
    github(github, %{
      issues: [pr_item(2, [], -3600, 60)],
      pulls: %{2 => pull(2, "sha-new", 60)}
    })

    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(2, "pushed", "sha-new")]

    # A later update with the same SHA does not fire again.
    github(github, %{
      issues: [pr_item(2, [], -3600, 90)],
      pulls: %{2 => pull(2, "sha-new", 90)}
    })

    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(2, "pushed", "sha-new")]
  end

  test "a comment on a PR open before the flow armed does not fire pushed", %{github: github} do
    github(github, %{pulls: %{4 => pull(4, "sha1", -3600)}})
    flow_id = flow(%{"events" => ["pushed"]})
    :ok = GitHubPoll.poll_now()

    # The comment moves the PR's row, not its head.
    github(github, %{
      issues: [pr_item(4, [], -3600, 60)],
      pulls: %{4 => pull(4, "sha1", 60)}
    })

    :ok = GitHubPoll.poll_now()
    assert asked(github, {:pull, 4}) != []
    assert heard(flow_id) == []

    # Its first push after that fires.
    github(github, %{
      issues: [pr_item(4, [], -3600, 90)],
      pulls: %{4 => pull(4, "sha2", 90)}
    })

    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(4, "pushed", "sha2")]
  end

  test "the open PRs' heads are read again from the page GitHub refused", %{github: github} do
    per_page(1)
    pulls = %{5 => pull(5, "sha1", -3600), 6 => pull(6, "sha1", -3600)}
    github(github, %{pulls: pulls, failing: [{:open_pulls, 2}]})
    flow_id = flow(%{"events" => ["pushed"]})
    :ok = GitHubPoll.poll_now()
    assert Flows.get(flow_id)["triggerError"] =~ "open pull requests"

    github(github, %{pulls: pulls})
    forget(github)
    :ok = GitHubPoll.poll_now()
    assert asked(github, :open_pulls) |> Enum.map(&elem(&1, 0)) == [2, 3]
    assert Flows.get(flow_id)["triggerError"] == nil

    # Neither PR's comment fires pushed: both heads were read in before it.
    github(github, %{
      issues: [pr_item(5, [], -3600, 60), pr_item(6, [], -3600, 60)],
      pulls: %{5 => pull(5, "sha1", 60), 6 => pull(6, "sha1", 60)}
    })

    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == []
  end

  # A baseline cut short by a refused page goes on at the next look, reading heads the
  # scan may already have recorded since. The head the scan saw stays, so a push
  # between the two looks is still heard.
  test "a baseline page read late keeps the head a look recorded, and its push fires",
       %{github: github} do
    per_page(1)

    github(github, %{
      issues: [pr_item(6, [], -3600, 60)],
      pulls: %{5 => pull(5, "sha1", -3600), 6 => pull(6, "sha1", 60)},
      failing: [{:open_pulls, 2}]
    })

    flow_id = flow(%{"events" => ["pushed"]})
    :ok = GitHubPoll.poll_now()
    assert Flows.get(flow_id)["triggerError"] =~ "open pull requests"
    assert heard(flow_id) == []

    github(github, %{
      issues: [pr_item(6, [], -3600, 120)],
      pulls: %{5 => pull(5, "sha1", -3600), 6 => pull(6, "sha2", 120)}
    })

    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(6, "pushed", "sha2")]
  end

  test "a flow with default events never fetches pull request heads", %{github: github} do
    flow_id = flow(%{})
    :ok = GitHubPoll.poll_now()
    forget(github)

    github(github, %{
      issues: [pr_item(3, [], 60, 60)],
      pulls: %{3 => pull(3, "sha1", 60)}
    })

    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(3, "opened")]
    assert asked(github, {:pull, 3}) == []
  end
end
