defmodule HalC2.Steps.SourceControl.PullRequestPeople do
  @moduledoc """
  The reviewer and label suggestion steps of
  `features/source-control/pull-request-actions.feature`, and the reference suggestion
  steps of `pull-request-review.feature`. A Given names who the host
  lets be asked (`people`), who has been asked (`asked`) or which labels it answers
  (`labels_read`); a When reads the suggestions (`suggested`, with the whole reply as
  `suggestions`). GitHub is the fake `gh`; Forgejo's Givens are in
  `pull_request_actions_forgejo_steps.exs`.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.Mc.World

  @number 42

  # --- who has been asked ---------------------------------------------------------------

  step ~r/^"(?<one>[^"]+)" and "(?<other>[^"]+)" (?:have been asked to review|are listed as reviewers of) a change request$/,
       %{args: [one, other]} = context do
    context
    |> Map.merge(%{people: [one, other, "hal"], asked: [one, other]})
    |> answer_people()
  end

  # Whoever has reviewed is no longer among those GitHub waits for.
  step "{string} has already reviewed it", %{args: [login]} = context do
    context |> Map.update!(:asked, &(&1 -- [login])) |> answer_people()
  end

  step "{string} and the team {string} have been asked to review pull request {int}",
       %{args: [login, "acme/" <> team, @number]} = context do
    context
    |> Map.merge(%{people: [login, "hal", "octo"], asked: [login], teams: [team]})
    |> answer_people()
  end

  step "{string} could not be asked again because they no longer have access to {string}",
       %{args: [login, "acme/shop"]} = context do
    context |> Map.update!(:people, &(&1 -- [login])) |> answer_people()
  end

  step "the organization has the team {string}, which has not been asked to review pull request {int}",
       %{args: ["acme/" <> _, @number]} = context do
    context |> Map.merge(%{people: ["hal"], asked: [], teams: ["core"]}) |> answer_people()
  end

  step ~r/^an open change request on (?<host>GitHub) opened by "(?<author>[^"]+)"$/,
       %{args: [_host, author]} = context do
    context
    |> Shared.reshape_pr(%{"author" => %{"login" => author, "avatarUrl" => nil}})
    |> Map.merge(%{people: ["hubot", "hal"], asked: ["hubot"], author: author})
    |> answer_people()
  end

  step ~r/^a change request on (?<host>GitHub) in a project with more people to ask than one read holds$/,
       context do
    context |> Map.merge(%{people: many(100), asked: [], more: true}) |> answer_people()
  end

  # GitHub answers the first 100 of them, or those a search names.
  step ~r/^a pull request on (?<host>GitHub) whose repository has 300 people who may be asked to review$/,
       context do
    context
    |> Map.merge(%{people: many(99) ++ ["zeke"], asked: [], more: true})
    |> answer_people()
  end

  step "{string} is not among the first 100 the menu loaded", %{args: [login]} = context do
    context = context |> Map.put(:beyond, login) |> answer_people() |> suggest()
    assert length(context.suggested) == 100
    refute login in logins(context)
    Map.put(context, :loaded, context.suggested)
  end

  # --- asking ---------------------------------------------------------------------------

  step "the user takes back the request to {string}", %{args: [login]} = context do
    context |> Map.put(:taken_back, login) |> request(login, false)
  end

  step ~r/^the user asks "(?<login>[^"]+)" to review it(?: again)?$/,
       %{args: [login]} = context do
    request(context, login, true)
  end

  step "{string} is still a requested reviewer", %{args: [login]} = context do
    assert {:ok, _} = context.reply
    assert [call] = World.cli_calls(context, "requested_reviewers")
    # Named in no call, so nothing about them changes on GitHub.
    refute call["stdin"] =~ login
    assert login in asked_now(context)

    refute context[:taken_back] in asked_now(context)
    context
  end

  step "{string} is asked again", %{args: [login]} = context do
    assert {:ok, _} = context.reply
    refute login in context.asked
    assert login in asked_now(context)
    context
  end

  # --- the suggestions ------------------------------------------------------------------

  step "the user opens the reviewer suggestions of pull request {int}",
       %{args: [@number]} = context do
    suggest(context)
  end

  step ~r/^the user opens (?:its reviewer suggestions|the reviewer menu)$/, context do
    suggest(context)
  end

  # The menu keeps what it loaded and adds the people the search found past that.
  step "the user searches the reviewer menu for {string}", %{args: [query]} = context do
    matching = Enum.filter(context.loaded, &String.contains?(&1["login"], query))
    context = suggest(context, %{"query" => query})
    found = Enum.reject(context.suggested, &(&1["login"] in for(c <- matching, do: c["login"])))
    Map.merge(context, %{matching: matching, menu: matching ++ found})
  end

  step "{string} is offered below the loaded people who match", %{args: [login]} = context do
    assert context.matching != []
    assert Enum.drop(context.menu, length(context.matching)) |> Enum.map(& &1["login"]) == [login]
    context
  end

  step "{string} is marked as requested in the reviewer menu", %{args: [login]} = context do
    assert {:ok, _} = context.reply
    context = context |> Map.put(:asked, asked_now(context)) |> answer_people() |> suggest()
    assert %{"login" => ^login, "isRequested" => true} = hd(context.suggested)
    context
  end

  step "{string} and the team {string} are listed first, marked as requested",
       %{args: [login, "acme/" <> team]} = context do
    assert [
             %{"login" => ^login, "kind" => "user", "isRequested" => true},
             %{"id" => ^team, "kind" => "team", "isRequested" => true} | rest
           ] = context.suggested

    refute Enum.any?(rest, & &1["isRequested"])
    context
  end

  step "the other people who may be asked follow them", context do
    assert context.suggested |> Enum.drop(2) |> Enum.map(& &1["login"]) == context.people
    context
  end

  step "the team {string} is not suggested", %{args: ["acme/" <> team]} = context do
    assert context.suggested != []
    refute Enum.any?(context.suggested, &(&1["id"] == team))
    context
  end

  step "a team already asked is listed, so that its request can be taken back", context do
    assert [%{"id" => id, "isRequested" => true}] =
             Enum.filter(context.suggested, &(&1["kind"] == "team"))

    assert [id] == context.teams
    {reply, context} = ask(context, %{"kind" => "team", "id" => id}, false)
    assert {:ok, _} = reply
    assert [%{"stdin" => body}] = World.cli_calls(context, "requested_reviewers")
    assert JSON.decode!(body) == %{"reviewers" => [], "team_reviewers" => [id]}
    context
  end

  step ~r/^the people (?:who may be assigned in the repository|the repository may assign issues to) are suggested$/,
       context do
    assert Enum.sort(logins(context)) == Enum.sort(context.people)
    context
  end

  step "those already asked are marked as requested", context do
    assert for(%{"isRequested" => true} = c <- context.suggested, do: c["login"]) == context.asked
    context
  end

  step "the people read so far are suggested", context do
    assert logins(context) == context.people
    context
  end

  step "the suggestions say they were cut short", context do
    assert context.suggestions["truncated"] == true
    context
  end

  # --- labels ---------------------------------------------------------------------------

  step "pull request {int} carries the label {string}, which {string} no longer defines",
       %{args: [@number, label, "acme/shop"]} = context do
    answer_labels(context, ["bug", "tax"], [label], false)
  end

  step ~r/^a change request on (?<host>GitHub) in a repository with more labels than one read holds$/,
       context do
    answer_labels(context, many(100), [], true)
  end

  step "the user opens the label suggestions of pull request {int}",
       %{args: [@number]} = context do
    suggest_labels(context)
  end

  step "the user opens its label suggestions", context do
    suggest_labels(context)
  end

  step "{string} is listed first, marked as applied", %{args: [label]} = context do
    assert [%{"name" => ^label, "isApplied" => true} | _] = context.suggested
    context
  end

  step "the labels the repository defines follow", context do
    assert for(l <- tl(context.suggested), do: {l["name"], l["isApplied"]}) ==
             for(name <- context.labels_read, do: {name, false})

    context
  end

  step "the labels read so far are suggested", context do
    assert Enum.map(context.suggested, & &1["name"]) == context.labels_read
    context
  end

  # --- references -----------------------------------------------------------------------

  # GitHub finds titles by their words and answers the last updated first, so neither
  # search puts them in the order suggested.
  step "{string} has issue {int}, pull request {int} and issue {int} titled {string}",
       %{args: ["acme/shop", exact, prefixed, titled, title]} = context do
    item =
      &%{"__typename" => &1, "number" => &2, "title" => &3, "state" => "OPEN"}

    titled = item.("Issue", titled, title)

    World.cli_rules(context, %{
      "args" => ["api graphql"],
      "stdin" => ["query PullRequestReferences", ~s("number":#{exact}), ~s("exact":true)],
      "stdout" => %{
        "data" => %{
          "repository" => %{"issueOrPullRequest" => item.("Issue", exact, "Tax rounding")},
          "titled" => %{"nodes" => [titled]},
          "recent" => %{
            "nodes" => [
              item.("Issue", 7, "Unrelated"),
              titled,
              item.("PullRequest", prefixed, "Tax fix"),
              item.("Issue", exact, "Tax rounding")
            ]
          }
        }
      }
    })
  end

  step "the user types {string} in a comment on pull request {int}",
       %{args: ["#" <> typed, @number]} = context do
    read(context, "pullRequests.referenceCandidates", %{"query" => typed})
  end

  step "issue {int} is suggested first, then pull request {int}, then issue {int}",
       %{args: [first, second, third]} = context do
    assert for(c <- context.suggested, do: {c["kind"], c["reference"]}) ==
             [
               {"issue", "##{first}"},
               {"change-request", "##{second}"},
               {"issue", "##{third}"}
             ]

    context
  end

  # A host with no reference search of its own: the project alone says it is Forgejo. Its
  # fake CLIs record whatever is run, so a later step can hold the MC to asking the host
  # nothing at all.
  step "a Forgejo project", context do
    context = World.create_project(context, "acme/shop")
    root = World.project(context, "acme/shop").root
    World.git!(root, ["remote", "add", "origin", "git@codeberg.org:acme/shop.git"])

    context
    |> World.fake_cli(["fj", "gh"])
    |> Map.merge(%{pr_repository: "acme/shop", pr_number: @number})
  end

  step "the user types {string} in a comment on one of its pull requests",
       %{args: ["#" <> typed]} = context do
    read(context, "pullRequests.referenceCandidates", %{"query" => typed})
  end

  step "nothing is suggested", context do
    assert context.suggested == []
    context
  end

  # On the MC the typed text is left alone by a read that neither refuses nor offers
  # anything to put in its place, and that asks the host nothing.
  step "{string} stays as typed", context do
    assert context.suggestions == %{"candidates" => []}
    assert World.cli_calls(context) == []
    context
  end

  # --- helpers --------------------------------------------------------------------------

  defp many(count), do: for(n <- 1..count, do: "name-#{n}")

  defp logins(context), do: Enum.map(context.suggested, & &1["login"])

  defp suggest(context, extra \\ %{}),
    do: read(context, "pullRequests.reviewerCandidates", extra)

  defp suggest_labels(context), do: read(context, "pullRequests.labelCandidates", %{})

  defp read(context, method, extra) do
    {reply, context} = World.call(context, method, Map.merge(Shared.pr_ref(context), extra))
    assert {:ok, %{"candidates" => candidates} = suggestions} = reply
    Map.merge(context, %{suggestions: suggestions, suggested: candidates})
  end

  defp request(context, login, requested) do
    {reply, context} = ask(context, %{"kind" => "user", "id" => login}, requested)
    Map.put(context, :reply, reply)
  end

  defp ask(context, reviewer, requested) do
    context
    |> World.cli_rules(%{"args" => ["pulls/#{@number}/requested_reviewers"], "stdout" => "{}"})
    |> World.call(
      "pullRequests.requestReviewers",
      Map.merge(Shared.pr_ref(context), %{"reviewers" => [reviewer], "requested" => requested})
    )
  end

  # Whom GitHub waits for once the calls so far are applied: a POST adds, a DELETE takes off.
  defp asked_now(context) do
    for call <- World.cli_calls(context, "requested_reviewers"), reduce: context.asked do
      asked ->
        named = JSON.decode!(call["stdin"])["reviewers"]
        if "DELETE" in call["args"], do: asked -- named, else: Enum.uniq(asked ++ named)
    end
  end

  # GitHub's reviewer read of `people`, with `asked` and `teams` waited for, `more` past
  # them, and `beyond` found only by a search.
  defp answer_people(context) do
    author = context[:author] || "mona"
    person = &%{"login" => &1, "name" => nil, "avatarUrl" => nil}

    asked =
      for(login <- context.asked, do: %{"requestedReviewer" => person.(login)}) ++
        for team <- context[:teams] || [] do
          %{"requestedReviewer" => %{"slug" => team, "name" => team, "avatarUrl" => nil}}
        end

    answer = fn people, more, asked ->
      %{
        "data" => %{
          "repository" => %{
            "assignableUsers" => %{
              "pageInfo" => %{"hasNextPage" => more},
              "nodes" => Enum.map(people, person)
            },
            "pullRequest" => %{
              "author" => %{"login" => author},
              "reviewRequests" => %{"nodes" => asked}
            }
          }
        }
      }
    end

    all = if context[:author], do: [author | context.people], else: context.people
    rule = %{"args" => ["api graphql"], "stdin" => ["assignableUsers"]}

    search =
      if login = context[:beyond] do
        [
          Map.merge(rule, %{
            "stdin" => ["assignableUsers", ~s("query":"ze")],
            "stdout" => answer.(["zeke", login], false, asked)
          })
        ]
      end

    World.cli_rules(
      context,
      (search || []) ++
        [Map.put(rule, "stdout", answer.(all, context[:more] == true, asked))]
    )
  end

  defp answer_labels(context, defined, applied, more) do
    label = &%{"name" => &1, "color" => "0e8a16", "description" => nil}

    context
    |> Map.put(:labels_read, defined)
    |> World.cli_rules(%{
      "args" => ["api graphql"],
      "stdin" => ["orderBy: { field: NAME"],
      "stdout" => %{
        "data" => %{
          "repository" => %{
            "labels" => %{
              "pageInfo" => %{"hasNextPage" => more},
              "nodes" => Enum.map(defined, label)
            },
            "pullRequest" => %{
              "labels" => %{"nodes" => for(name <- applied, do: %{"name" => name})}
            }
          }
        }
      }
    })
  end
end
