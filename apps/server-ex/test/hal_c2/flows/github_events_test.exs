defmodule HalC2.Flows.GitHubEventsTest do
  use ExUnit.Case, async: true

  alias HalC2.Flows.GitHubEvents
  alias HalC2.Flows.Nodes.GitHub

  @repo "acme/widgets"
  @watched %{"key" => "github.com/acme/widgets"}

  defp at(minute), do: DateTime.from_unix!(1_767_225_600 + minute * 60) |> DateTime.to_iso8601()

  defp raw(number, opts \\ []) do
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

  defp labelled(id, number, label, minute, opts \\ []) do
    GitHubEvents.labelled(
      %{
        "id" => id,
        "event" => "labeled",
        "label" => %{"name" => label},
        "issue" => raw(number, Keyword.put(opts, :labels, [label])),
        "created_at" => at(minute)
      },
      @repo
    )
  end

  test "a pull request is told from an issue, and only labels put on are label events" do
    assert item(1)["kind"] == "issue"
    assert item(2, pr: true)["kind"] == "pullRequest"
    assert comment(2, 9, 0)["number"] == 2
    assert labelled(1, 2, "bug", 0, pr: true)["item"]["kind"] == "pullRequest"
    assert GitHubEvents.labelled(%{"event" => "closed", "issue" => raw(1)}, @repo) == nil
  end

  test "what passes the cursor's ids is new, and the same answer again is not" do
    cursor = %{"number" => 1, "comment" => 7, "event" => 40, "at" => at(1)}
    items = [item(1, updated: 5), item(2, created: 3)]
    comments = [comment(1, 7, 1), comment(1, 8, 4)]
    labels = [labelled(40, 1, "docs", 1), labelled(41, 1, "bug", 5)]

    assert {[opened, commented, label], next} =
             GitHubEvents.derive(cursor, items, comments, labels)

    assert {opened["kind"], opened["number"], opened["item"]["title"]} == {"opened", 2, "Thing 2"}
    assert {commented["kind"], commented["comment"]["id"]} == {"commented", 8}
    # The comment carries its item, labels and all, as GitHub listed it.
    assert commented["item"]["title"] == "Thing 1"
    assert {label["kind"], label["label"], label["id"]} == {"labelled", "bug", 41}
    assert next == %{"number" => 2, "comment" => 8, "event" => 41, "at" => at(5)}
    assert {[], ^next} = GitHubEvents.derive(next, items, comments, labels)
  end

  test "a label put on an issue nobody touched for years is still found" do
    cursor = %{"number" => 500, "comment" => nil, "event" => 40, "at" => at(10)}
    old = labelled(41, 3, "bug", 11, created: -2_000_000)

    assert {[%{"kind" => "labelled", "number" => 3, "label" => "bug"}], _} =
             GitHubEvents.derive(cursor, [], [], [old])
  end

  test "a comment whose item GitHub did not send carries the number alone" do
    assert {[%{"item" => item} = event], _} =
             GitHubEvents.derive(%{"comment" => 1}, [], [comment(4, 2, 1)], [])

    assert item == GitHubEvents.bare(@repo, 4)
    assert GitHubEvents.with_item(event, item(4))["item"]["title"] == "Thing 4"
  end

  test "a member hears only what happened from when it joined" do
    watch = GitHubEvents.watch() |> GitHubEvents.join("f n", at(5))
    # Joining again (the MC restarted) keeps when it first joined.
    assert GitHubEvents.join(watch, "f n", at(9))["members"]["f n"] == at(5)
    assert GitHubEvents.floor(GitHubEvents.join(watch, "g n", at(2))) == at(2)

    {events, _} = GitHubEvents.derive(nil, [item(1, created: 4), item(2, created: 5)], [], [])
    assert Enum.map(events, &GitHubEvents.heard_since?(&1, at(5))) == [false, true]
    assert GitHubEvents.leave(watch, "f n")["members"] == %{}
    assert GitHubEvents.member_flow(GitHubEvents.member("flow-1", "node-1")) == "flow-1"
  end

  test "each happening has its own receipt key" do
    {events, _} =
      GitHubEvents.derive(
        %{},
        [item(1)],
        [comment(1, 7, 1), comment(1, 8, 2)],
        [labelled(40, 1, "bug", 3), labelled(41, 1, "bug", 4)]
      )

    keys = Enum.map(events, &GitHub.key(@watched, &1))
    assert "github:github.com/acme/widgets:1:opened" in keys
    assert "github:github.com/acme/widgets:1:labelled:41" in keys
    assert keys == Enum.uniq(keys)
  end

  test "a node filters by event and label, and an opening's own labels start it once" do
    {[opened, label], _} =
      GitHubEvents.derive(nil, [item(1, labels: ["bug"])], [], [labelled(40, 1, "bug", 0)])

    assert GitHub.hears?(%{}, opened)
    refute GitHub.hears?(%{}, label)
    assert GitHub.hears?(%{"events" => ["labelled"]}, label)
    assert GitHub.hears?(%{"label" => "bug"}, opened)
    refute GitHub.hears?(%{"label" => "docs"}, opened)
    refute GitHub.hears?(%{"events" => ["commented"]}, opened)

    {[later], _} = GitHubEvents.derive(%{"event" => 40}, [], [], [labelled(41, 1, "docs", 9)])
    assert GitHub.hears?(%{"label" => "docs"}, later)
    refute GitHub.hears?(%{"label" => "bug"}, later)
  end
end
