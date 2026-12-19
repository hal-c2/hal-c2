defmodule HalC2.Flows.GitHubEventsTest do
  use ExUnit.Case, async: true

  alias HalC2.Flows.GitHubEvents
  alias HalC2.Flows.Nodes.GitHub

  @repo "acme/widgets"
  @watched %{"key" => "github.com/acme/widgets"}

  defp at(minute), do: DateTime.from_unix!(1_767_225_600 + minute * 60) |> DateTime.to_iso8601()

  defp raw(number, opts) do
    base = %{
      "number" => number,
      "title" => "Thing #{number}",
      "body" => "Body",
      "html_url" => "https://github.com/acme/widgets/issues/#{number}",
      "state" => "open",
      "labels" => Enum.map(Keyword.get(opts, :labels, []), &%{"name" => &1}),
      "user" => %{"login" => "dana"},
      "created_at" => at(Keyword.get(opts, :created, 0)),
      "updated_at" => at(Keyword.get(opts, :updated, Keyword.get(opts, :created, 0)))
    }

    if opts[:pr], do: Map.put(base, "pull_request", %{}), else: base
  end

  defp item(number, opts \\ []), do: GitHubEvents.item(raw(number, opts), @repo)

  defp comment(number, id, minute) do
    GitHubEvents.comment(
      %{
        "id" => id,
        "body" => "Hi",
        "html_url" => "https://github.com/acme/widgets/issues/#{number}#c#{id}",
        "issue_url" => "https://api.github.com/repos/acme/widgets/issues/#{number}",
        "user" => %{"login" => "dana"},
        "created_at" => at(minute),
        "updated_at" => at(minute)
      },
      @repo
    )
  end

  # A label put on an item, from one of the item's issue events.
  defp labelled(id, number, label, minute, opts \\ []) do
    GitHubEvents.labelled(
      %{
        "id" => id,
        "event" => "labeled",
        "label" => %{"name" => label},
        "created_at" => at(minute)
      },
      item(number, Keyword.put(opts, :labels, [label]))
    )
  end

  test "a pull request is told from an issue, and only labels put on are label events" do
    assert item(1)["kind"] == "issue"
    assert item(2, pr: true)["kind"] == "pullRequest"
    assert comment(2, 9, 0)["number"] == 2
    assert labelled(1, 2, "bug", 0, pr: true)["item"]["kind"] == "pullRequest"
    assert GitHubEvents.labelled(%{"event" => "closed"}, item(1)) == nil
  end

  test "each new row is one event, oldest first, and a comment carries the item it is on" do
    known = [item(1, updated: 5)]
    items = [item(2, created: 3)]
    comments = [comment(1, 8, 4)]
    labels = [labelled(41, 1, "bug", 5)]

    assert [opened, commented, label] = GitHubEvents.derive(items, comments, labels, known)

    assert {opened["kind"], opened["number"], opened["item"]["title"]} == {"opened", 2, "Thing 2"}
    assert {commented["kind"], commented["comment"]["id"]} == {"commented", 8}
    # The comment carries its item, labels and all, as GitHub listed it.
    assert commented["item"]["title"] == "Thing 1"
    assert {label["kind"], label["label"], label["id"]} == {"labelled", "bug", 41}
  end

  test "a label put on an issue nobody touched for years is still found" do
    old = labelled(41, 3, "bug", 11, created: -2_000_000)

    assert [%{"kind" => "labelled", "number" => 3, "label" => "bug"}] =
             GitHubEvents.derive([], [], [old])
  end

  test "a comment whose item GitHub did not send carries the number alone" do
    assert [%{"item" => item} = event] = GitHubEvents.derive([], [comment(4, 2, 1)], [])

    assert item == GitHubEvents.bare(@repo, 4)
    assert GitHubEvents.with_item(event, item(4))["item"]["title"] == "Thing 4"
  end

  test "a node hears only what happened from when it was armed" do
    events = GitHubEvents.derive([item(1, created: 4), item(2, created: 5)], [], [])
    assert Enum.map(events, &GitHubEvents.heard_since?(&1, at(5))) == [false, true]
  end

  test "each happening has its own receipt key" do
    events =
      GitHubEvents.derive(
        [item(1)],
        [comment(1, 7, 1), comment(1, 8, 2)],
        [labelled(40, 1, "bug", 3), labelled(41, 1, "bug", 4)]
      )

    keys = Enum.map(events, &GitHub.key("node-1", @watched, &1))
    assert "github:node-1:github.com/acme/widgets:1:opened" in keys
    assert "github:node-1:github.com/acme/widgets:1:labelled:41" in keys
    assert keys == Enum.uniq(keys)

    # Two nodes of one flow hearing the same event each start it.
    refute GitHub.key("node-2", @watched, hd(events)) in keys
  end

  test "a node filters by event and label" do
    [opened, label] =
      GitHubEvents.derive([item(1, labels: ["bug"])], [], [labelled(40, 1, "bug", 0)])

    assert GitHub.hears?(%{}, opened)
    refute GitHub.hears?(%{"events" => ["opened"]}, label)
    assert GitHub.hears?(%{"events" => ["labelled"]}, label)
    assert GitHub.hears?(%{"label" => "bug"}, opened)
    refute GitHub.hears?(%{"label" => "docs"}, opened)
    refute GitHub.hears?(%{"events" => ["commented"]}, opened)

    [later] = GitHubEvents.derive([], [], [labelled(41, 1, "docs", 9)])
    assert GitHub.hears?(%{"label" => "docs"}, later)
    refute GitHub.hears?(%{"label" => "bug"}, later)
  end

  test "each label put on is keyed by its own id, apart from its item's opening" do
    [opened, label] =
      GitHubEvents.derive([item(1, labels: ["bug"])], [], [labelled(40, 1, "bug", 0)])

    base = "github:n:github.com/acme/widgets:1"
    assert GitHub.key("n", @watched, opened) == base <> ":opened"
    assert GitHub.key("n", @watched, label) == base <> ":labelled:40"

    [later] = GitHubEvents.derive([], [], [labelled(41, 1, "bug", 9)])
    assert GitHub.key("n", @watched, later) == base <> ":labelled:41"
  end

  # Regression: `"events": "commented"` was saved and heard as every event.
  test "the events a node hears are a list of opened, labelled and commented" do
    assert {:error, _} = GitHub.validate(%{"events" => "commented"})
    assert {:error, _} = GitHub.validate(%{"events" => ["closed"]})
    assert :ok = GitHub.validate(%{"events" => ["commented"]})
    assert :ok = GitHub.validate(%{"events" => []})
    assert :ok = GitHub.validate(%{})
  end

  test "how often a node looks is between a minute and a week" do
    assert GitHub.every_ms(%{"everyMinutes" => 1.0e308}) == 10_080 * 60_000
    assert GitHub.every_ms(%{"everyMinutes" => 2}) == 120_000
    assert GitHub.every_ms(%{}) == 300_000
    assert {:error, _} = GitHub.validate(%{"everyMinutes" => 1.0e308})
    assert :ok = GitHub.validate(%{"everyMinutes" => 10_080})
  end

  # Regression: GitHub names repositories without regard to case, but the poller
  # looked at each spelling of one as its own repository.
  test "a repository spelled in another case is the same watch" do
    assert GitHub.repository(%{"repository" => "Acme/Widgets"})["key"] ==
             GitHub.repository(%{"repository" => "acme/widgets"})["key"]

    assert GitHub.repository(%{"repository" => "GHE.Example.com/Acme/Widgets"})["key"] ==
             "ghe.example.com/acme/widgets"
  end

  test "pull request pushes are opt-in, keyed by head SHA, and ordered after opening" do
    pr = item(9, pr: true, created: 2, updated: 5)
    push1 = GitHubEvents.pushed(%{"head" => %{"sha" => "aaa111"}, "updated_at" => at(5)}, pr)
    push2 = GitHubEvents.pushed(%{"head" => %{"sha" => "bbb222"}, "updated_at" => at(6)}, pr)
    assert GitHubEvents.pushed(%{"head" => %{}}, pr) == nil

    assert [opened, first, second] = GitHubEvents.derive([pr], [], [], [], [push2, push1])
    assert opened["kind"] == "opened"

    assert {first["type"], first["kind"], first["headSha"]} ==
             {"github.pushed", "pushed", "aaa111"}

    assert {second["kind"], second["headSha"]} == {"pushed", "bbb222"}

    assert GitHub.key("n", @watched, first) == "github:n:github.com/acme/widgets:9:pushed:aaa111"
    assert GitHub.key("n", @watched, second) == "github:n:github.com/acme/widgets:9:pushed:bbb222"
    assert GitHub.text(first) == "New commits pushed to pull request #9 in acme/widgets: Thing 9"

    assert :ok = GitHub.validate(%{"events" => ["opened", "pushed"]})
    refute GitHub.hears?(%{}, first)
    refute GitHub.hears?(%{"events" => []}, first)
    assert GitHub.hears?(%{"events" => ["pushed"]}, first)
    assert GitHub.hears?(%{"events" => ["opened", "pushed"]}, first)
  end
end
