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
  # under `{what, :all}` are paged as GitHub would, a hundred at a time.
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

  defp comment(id, number) do
    %{
      "id" => id,
      "body" => "A comment",
      "issue_url" => "https://api.github.com/repos/#{@repo}/issues/#{number}",
      "user" => %{"login" => "dana"},
      "created_at" => at(60),
      "updated_at" => at(60)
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
  test "a look stops at a page holding an event it has read", %{github: github} do
    flow(%{"label" => "bug"})
    :ok = GitHubPoll.poll_now()
    github(github, %{{:events, 1} => [closed(1000)]})
    :ok = GitHubPoll.poll_now()
    forget(github)

    github(github, %{
      {:events, 1} => Enum.map(1099..1000//-1, &closed/1),
      {:events, 2} => [labelled(999, 1, "bug")]
    })

    :ok = GitHubPoll.poll_now()
    assert pages(github, :events) == [1]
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

  test "a look reads at most five pages, and the next reads on from there",
       %{github: github} do
    flow_id = flow(%{"label" => "bug"})
    :ok = GitHubPoll.poll_now()
    forget(github)

    # Six pages of new events: a bug on the fifth and on the sixth.
    events =
      for id <- 10_000..9_401//-1 do
        case id do
          9_600 -> labelled(id, 1, "bug")
          9_500 -> labelled(id, 2, "bug")
          _ -> closed(id)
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
          do: if(id == 10_040, do: labelled(id, 3, "bug"), else: closed(id))

    github(github, %{{:events, :all} => newer ++ events})
    :ok = GitHubPoll.poll_now()

    assert pages(github, :events) == [5, 6, 7]
    assert Enum.sort(heard(flow_id)) == [key(1, "labelled", 9_600), key(2, "labelled", 9_500)]
    forget(github)

    # The range read whole, the next look starts at the top again.
    :ok = GitHubPoll.poll_now()
    assert pages(github, :events) == [1]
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
  test "two GitHub triggers of one flow each start it", %{github: github} do
    flow_id = flow(%{})
    trigger(flow_id, %{})
    :ok = GitHubPoll.poll_now()

    github(github, %{{:issues, 1} => [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == [key(1, "opened"), key(1, "opened")]
  end

  # Regression: a label put on within ten seconds of the opening was taken as
  # one the opening carried, even when this node had not heard the opening.
  test "a label put on just after an opening the node did not hear starts it",
       %{github: github} do
    flow_id = flow(%{"label" => "bug"})
    :ok = GitHubPoll.poll_now()

    github(github, %{{:issues, 1} => [item(1, [], 60)]})
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == []

    github(github, %{{:events, 1} => [labelled(5001, 1, "bug", 65, 60)]})
    :ok = GitHubPoll.poll_now()
    assert heard(flow_id) == [key(1, "labelled", "opening:bug")]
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

    github(github, %{{:issues, 1} => [item(1, [], 60)]})
    tick(clock, 120)
    {:ok, _} = Flows.set_enabled(flow_id, true)
    :ok = GitHubPoll.poll_now()

    assert heard(flow_id) == []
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
end
