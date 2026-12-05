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
    Application.put_env(:hal_c2, :flow_github_clock, fn -> DateTime.from_unix!(@joined) end)

    {:ok, github} = Agent.start_link(fn -> %{answers: %{}, asked: []} end)

    Application.put_env(:hal_c2, :flow_github_api, fn _repo, endpoint, etag ->
      Agent.get_and_update(github, fn state ->
        state = %{state | asked: state.asked ++ [{endpoint, etag}]}
        {answer(state.answers, endpoint, etag), state}
      end)
    end)

    on_exit(fn ->
      for key <- [:flow_github_api, :flow_github_clock, :flow_github_poll_ms],
          do: Application.delete_env(:hal_c2, key)
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(Streams)
    start_supervised!(ScheduledTasks)
    start_supervised!(Flows.Supervisor)
    %{github: github}
  end

  # An answer is looked up by what the endpoint reads (issues, comments, events,
  # or issue/<n>) and its page, and is either rows, `{rows, etag}` (a 304 when
  # asked with that etag) or absent (an empty list).
  defp answer(answers, endpoint, etag) do
    case Map.get(answers, ask(endpoint), []) do
      {_rows, ^etag} when etag != nil -> :not_modified
      {rows, tag} -> {:ok, rows, tag}
      rows -> {:ok, rows}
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

  defp asked(github, what) do
    for {endpoint, etag} <- Agent.get(github, & &1.asked),
        match?({^what, _}, ask(endpoint)),
        do: {elem(ask(endpoint), 1), etag}
  end

  defp forget(github), do: Agent.update(github, &%{&1 | asked: []})

  # A flow turned on, whose GitHub trigger on @repo feeds a state writer.
  defp flow(config) do
    {:ok, %{"id" => flow_id}} = Flows.create("Triage #{System.unique_integer([:positive])}")

    {:ok, trigger} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => "trigger.github",
        "position" => %{"x" => 0, "y" => 0},
        "config" => Map.put(config, "repository", @repo)
      })

    {:ok, writer} =
      Flows.add_node(%{
        "flowId" => flow_id,
        "type" => "state.write",
        "position" => %{"x" => 300, "y" => 0}
      })

    {:ok, _} =
      Flows.connect(%{
        "flowId" => flow_id,
        "from" => %{"nodeId" => trigger["id"], "port" => "text"},
        "to" => %{"nodeId" => writer["id"], "port" => "value"}
      })

    {:ok, _} = Flows.set_enabled(flow_id, true)
    flow_id
  end

  defp heard(flow_id) do
    for run <- StreamState.list(Streams.state(Flows.stream_id(flow_id)), "flowRun"),
        do: run["trigger"]["key"]
  end

  defp at(seconds), do: DateTime.from_unix!(@joined + seconds) |> DateTime.to_iso8601()

  defp item(number, labels \\ []) do
    %{
      "number" => number,
      "title" => "Item #{number}",
      "html_url" => "https://github.com/#{@repo}/issues/#{number}",
      "state" => "open",
      "labels" => Enum.map(labels, &%{"name" => &1}),
      "user" => %{"login" => "dana"},
      "created_at" => at(-3600),
      "updated_at" => at(60)
    }
  end

  # An issue event a trigger never hears: it fills a page and moves nothing.
  defp closed(id), do: %{"id" => id, "event" => "closed", "created_at" => at(60)}

  defp labelled(id, number, label) do
    %{
      "id" => id,
      "event" => "labeled",
      "label" => %{"name" => label},
      "issue" => item(number, [label]),
      "created_at" => at(60)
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
    # The first look only sets the cursor; it never reads a second page.
    :ok = GitHubPoll.poll_now()

    github(github, %{
      {:events, 1} => [labelled(2100, 1, "bug") | Enum.map(2099..2001//-1, &closed/1)],
      {:events, 2} => [labelled(2000, 2, "bug")]
    })

    :ok = GitHubPoll.poll_now()

    assert Enum.map(asked(github, :events), &elem(&1, 0)) == [1, 1, 2]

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
    assert Enum.map(asked(github, :events), &elem(&1, 0)) == [1]
  end

  test "a look reads at most five pages", %{github: github} do
    flow_id = flow(%{"label" => "bug"})
    :ok = GitHubPoll.poll_now()
    forget(github)

    # Six full pages, all new; a bug on the fifth and on the sixth.
    pages =
      for page <- 1..6, into: %{} do
        top = 10_000 - (page - 1) * 100
        rows = Enum.map(top..(top - 99)//-1, &closed/1)

        rows =
          if page in [5, 6], do: [labelled(top, page, "bug") | tl(rows)], else: rows

        {{:events, page}, rows}
      end

    github(github, pages)
    :ok = GitHubPoll.poll_now()

    assert Enum.map(asked(github, :events), &elem(&1, 0)) == [1, 2, 3, 4, 5]
    assert heard(flow_id) == [key(5, "labelled", 9600)]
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
end
