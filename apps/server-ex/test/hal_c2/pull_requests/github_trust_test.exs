defmodule HalC2.PullRequests.GitHubTrustTest do
  # Who stands behind a pull request, read from GitHub's real answers: the fixtures in
  # test/fixtures/github_trust are what github.com gave the trust query for public pull
  # requests (comment bodies cut to their first line), and what its collaborator
  # permission endpoint gives. Synthetic cases say so.
  use ExUnit.Case, async: false

  alias HalC2.PullRequests.GitHub

  @moduletag :tmp_dir
  @fake_gh Path.expand("../../support/fake_gh.py", __DIR__)
  @fixtures Path.expand("../../fixtures/github_trust", __DIR__)

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:hal_c2, :gh_command)
    Application.put_env(:hal_c2, :gh_command, @fake_gh)
    System.put_env("FAKE_GH_RULES", Path.join(dir, "rules.json"))
    System.put_env("FAKE_GH_LOG", Path.join(dir, "gh.log"))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :gh_command, previous),
        else: Application.delete_env(:hal_c2, :gh_command)

      System.delete_env("FAKE_GH_RULES")
      System.delete_env("FAKE_GH_LOG")
    end)

    %{dir: dir}
  end

  # Reads `name`'s trust for `label`, GitHub answering the trust query with the fixture
  # (changed by `edit`) and each login's permission with the named answer. The
  # fixtures predate the query's account ids: a user named in `permissions` is given
  # one where it has none, and a permission answer names the account it is of, as
  # GitHub's does (`ids` overrules which, for an answer of another account).
  defp trust(context, name, label, permissions \\ %{}, edit \\ & &1, ids \\ %{}) do
    answer =
      @fixtures
      |> Path.join("#{name}.json")
      |> File.read!()
      |> JSON.decode!()
      |> edit.()
      |> with_ids(Map.keys(permissions))

    known = @fixtures |> Path.join("permissions.json") |> File.read!() |> JSON.decode!()

    rules =
      for(
        {login, kind} <- permissions,
        do:
          known[kind]
          |> Map.put("args", ["collaborators/#{login}/permission"])
          |> Map.update!("stdout", fn
            %{"permission" => _} = stdout ->
              id = ids[login] || account_id(answer, login)
              Map.put(stdout, "user", %{"login" => login, "node_id" => id})

            stdout ->
              stdout
          end)
      ) ++ [%{"args" => ["api graphql"], "stdin" => ["PullRequestTrust"], "stdout" => answer}]

    File.write!(Path.join(context.dir, "rules.json"), JSON.encode!(rules))
    File.write!(Path.join(context.dir, "gh.log"), "")
    [owner, repo, number] = Regex.run(~r/^(.+)_(.+)_(\d+)$/, name, capture: :all_but_first)

    {:ok, trust} =
      GitHub.trust(
        %{
          cwd: context.dir,
          host: "github.com",
          repository: "#{owner}/#{repo}",
          number: String.to_integer(number)
        },
        label
      )

    trust
  end

  # Every user named `logins` in `answer` without an id has `id-<login>`.
  defp with_ids(%{"__typename" => "User", "login" => login} = map, logins) do
    map = Map.new(map, fn {key, value} -> {key, with_ids(value, logins)} end)
    if login in logins, do: Map.put_new(map, "id", "id-#{login}"), else: map
  end

  defp with_ids(map, logins) when is_map(map),
    do: Map.new(map, fn {key, value} -> {key, with_ids(value, logins)} end)

  defp with_ids(list, logins) when is_list(list), do: Enum.map(list, &with_ids(&1, logins))
  defp with_ids(value, _logins), do: value

  # The id of the first user named `login` in `answer`.
  defp account_id(%{"__typename" => "User", "login" => login, "id" => id}, login), do: id

  defp account_id(map, login) when is_map(map),
    do: Enum.find_value(map, fn {_key, value} -> account_id(value, login) end)

  defp account_id(list, login) when is_list(list),
    do: Enum.find_value(list, &account_id(&1, login))

  defp account_id(_value, _login), do: nil

  defp permission_reads(context) do
    context.dir
    |> Path.join("gh.log")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.filter(&(&1 =~ "/permission"))
  end

  test "a member's own pull request from the repository itself", context do
    trust = trust(context, "hal-c2_hal-c2_1423", nil)

    assert %{
             "viewer" => "olafura",
             "author" => %{
               "login" => "olafura",
               "isUser" => true,
               "isBot" => false,
               "association" => "MEMBER"
             },
             "isCrossRepository" => false,
             "headOwner" => "hal-c2",
             "headSha" => "ea695370b969f690750b29fff859ece7d904dfd0"
           } = trust

    # The user asked a bot for its review, never themselves: GitHub names no user.
    assert trust["requested"] == nil
  end

  # Being a member or collaborator does not say what someone can do, so the author's
  # permission is read, once: it holds for them as a committer too.
  test "a member or collaborator who opened it has the permission GitHub gives them", context do
    signed = fn answer ->
      author = answer["data"]["repository"]["pullRequest"]["author"]

      put_in(answer, ["data", "repository", "pullRequest", "commits"], %{
        "pageInfo" => %{"hasNextPage" => false},
        "nodes" => [
          %{
            "commit" => %{
              "committer" => %{"user" => author},
              "signature" => %{
                "isValid" => true,
                "wasSignedByGitHub" => false,
                "signer" => author
              }
            }
          }
        ]
      })
    end

    for association <- ~w(MEMBER COLLABORATOR),
        {kind, ids, role} <- [
          {"admin", %{}, "admin"},
          {"read", %{}, "read"},
          {"no push access", %{}, nil},
          {"admin", %{"olafura" => "id-new-holder"}, nil}
        ] do
      edit = fn answer ->
        answer
        |> put_in(["data", "repository", "pullRequest", "authorAssociation"], association)
        |> update_in(["data", "repository", "pullRequest", "author"], &Map.put(&1, "id", "U_1"))
        |> signed.()
      end

      trust = trust(context, "hal-c2_hal-c2_1423", nil, %{"olafura" => kind}, edit, ids)

      assert %{"id" => "U_1", "association" => ^association, "role" => ^role} = trust["author"]
      assert [%{"id" => "U_1", "role" => ^role}] = trust["committers"]
      assert [_] = permission_reads(context)
    end
  end

  test "an author whose association says enough has no permission read", context do
    for association <- ~w(OWNER CONTRIBUTOR NONE) do
      edit = fn answer ->
        put_in(
          answer,
          ["data", "repository", "pullRequest", "authorAssociation"],
          association
        )
      end

      trust = trust(context, "hal-c2_hal-c2_1423", nil, %{"olafura" => "admin"}, edit)
      assert %{"association" => ^association, "role" => nil} = trust["author"]
      assert permission_reads(context) == []
    end
  end

  test "a fork deleted since still names whose fork it was", context do
    trust = trust(context, "cli_cli_14823", "external")

    assert %{
             "author" => %{"login" => "Hrushikesh-ramilla", "association" => "NONE"},
             "isCrossRepository" => true,
             "headOwner" => "Hrushikesh-ramilla"
           } = trust

    # Its label was added by an app, whose permission is not read by its login.
    assert %{"login" => "github-actions", "isBot" => true, "isUser" => false, "role" => nil} =
             trust["labeled"]

    assert permission_reads(context) == []

    # A bot's comment carries the association GitHub gives the app, never a trusted one.
    assert [%{"login" => "github-actions", "isBot" => true, "association" => "CONTRIBUTOR"}] =
             trust["comments"]
  end

  test "a fork with neither its repository nor its owner left names no one", context do
    trust =
      trust(context, "cli_cli_14823", nil, %{}, fn answer ->
        put_in(answer, ["data", "repository", "pullRequest", "headRepositoryOwner"], nil)
      end)

    assert %{"isCrossRepository" => true, "headOwner" => nil} = trust
  end

  test "an app's own pull request, labelled and asked for review by the app", context do
    trust = trust(context, "cli_cli_14906", "go")

    assert %{"login" => "dependabot", "isBot" => true, "isUser" => false} = trust["author"]
    assert trust["author"]["association"] == "CONTRIBUTOR"
    assert %{"login" => "dependabot", "isBot" => true, "role" => nil} = trust["labeled"]
    assert trust["requested"] == nil
    assert permission_reads(context) == []
  end

  test "a user's label has the permission GitHub gives them, or none it would not say",
       context do
    for {kind, role} <- [
          {"admin", "admin"},
          {"read", "read"},
          {"no push access", nil},
          {"not a user", nil}
        ] do
      trust = trust(context, "nodejs_node_67326", "invalid", %{"MikeMcC399" => kind})

      assert %{"login" => "MikeMcC399", "isUser" => true, "role" => ^role} = trust["labeled"],
             kind

      assert [_] = permission_reads(context)
    end

    # A machine account is a user, with the permission it has.
    trust = trust(context, "nodejs_node_67326", "needs-ci", %{"nodejs-github-bot" => "read"})

    assert %{"login" => "nodejs-github-bot", "isUser" => true, "role" => "read"} =
             trust["labeled"]

    refute trust["labeled"]["tied"]
  end

  # Synthetic: who supplied the head, from the verified signatures on its commits
  # and its last force-push, each with its immutable id and standing. A GitHub-signed
  # commit linked to no account is whoever can push to the head: on this branch of
  # the repository, its writers, who add no supplier.
  test "who supplied the head: its committers and its last force-pusher", context do
    user = fn login, id -> %{"__typename" => "User", "login" => login, "id" => id} end

    signed = fn signer ->
      %{"isValid" => true, "wasSignedByGitHub" => false, "signer" => signer}
    end

    gh_signed = %{"isValid" => true, "wasSignedByGitHub" => true, "signer" => nil}

    edit = fn answer ->
      answer
      |> put_in(
        ["data", "repository", "pullRequest", "commits"],
        %{
          "pageInfo" => %{"hasNextPage" => true},
          "nodes" => [
            %{
              "commit" => %{
                "committer" => %{"user" => user.("olafura", "U_1")},
                "signature" => signed.(user.("olafura", "U_1"))
              }
            },
            %{
              "commit" => %{
                "committer" => %{"user" => user.("stranger", "U_2")},
                "signature" => signed.(user.("stranger", "U_2"))
              }
            },
            %{
              "commit" => %{
                "committer" => %{"user" => nil},
                "signature" => gh_signed
              }
            }
          ]
        }
      )
      |> update_in(["data", "repository", "pullRequest", "timelineItems", "nodes"], fn nodes ->
        nodes ++
          [
            %{
              "__typename" => "HeadRefForcePushedEvent",
              "createdAt" => "2026-11-07T22:50:50Z",
              "actor" => user.("stranger", "U_2")
            }
          ]
      end)
    end

    trust = trust(context, "hal-c2_hal-c2_1423", nil, %{"stranger" => "read"}, edit)

    # The author by their association, the stranger by their read permission; the
    # commit GitHub signed adds no one.
    assert [
             %{"login" => "olafura", "id" => _, "association" => "MEMBER"},
             %{"login" => "stranger", "id" => "U_2", "type" => "User", "role" => "read"}
           ] = trust["committers"]

    assert trust["committersComplete"] == false
    assert %{"login" => "stranger", "id" => "U_2", "role" => "read"} = trust["pusher"]
  end

  test "the account holding a login, by its immutable id", context do
    rules = [
      %{
        "args" => ["users/hubot"],
        "stdout" => %{"login" => "hubot", "node_id" => "B_1", "type" => "Bot"}
      },
      %{"args" => ["users/gone"], "stderr" => "gh: Not Found (HTTP 404)\n", "exit" => 1}
    ]

    File.write!(Path.join(context.dir, "rules.json"), JSON.encode!(rules))
    ctx = %{cwd: context.dir, host: "github.com", repository: "acme/api", number: 1}

    assert {:ok, %{"login" => "hubot", "id" => "B_1", "type" => "Bot"}} =
             GitHub.account(ctx, "hubot")

    assert {:ok, nil} = GitHub.account(ctx, "gone")
  end

  test "a deleted account's pull request is no one's in particular", context do
    trust = trust(context, "EficodeDemoOrg_mythapi-demo_24", nil)
    assert %{"login" => "ghost", "isUser" => true, "association" => "NONE"} = trust["author"]
  end

  # Synthetic: no public pull request has a mannequin, an imported account standing
  # for someone who never signed in, as its labeller. Its login is the source's.
  test "a mannequin with a user's login has no permission read", context do
    trust =
      trust(context, "nodejs_node_67326", "invalid", %{"MikeMcC399" => "admin"}, fn answer ->
        update_in(answer, ["data", "repository", "pullRequest", "timelineItems", "nodes"], fn
          nodes ->
            Enum.map(nodes, fn
              %{"label" => %{"name" => "invalid"}} = event ->
                put_in(event, ["actor", "__typename"], "Mannequin")

              event ->
                event
            end)
        end)
      end)

    assert %{"login" => "MikeMcC399", "isUser" => false, "isBot" => false, "role" => nil} =
             trust["labeled"]

    assert permission_reads(context) == []
  end

  # Synthetic: a user with the login of the bot that opened the pull request labels it.
  # They go by their own permission, never by the bot's association, low or high.
  test "a user with a bot author's login goes by their own permission", context do
    for {association, kind, role} <- [
          {"CONTRIBUTOR", "admin", "admin"},
          {"MEMBER", "read", "read"}
        ] do
      trust =
        trust(context, "cli_cli_14906", "go", %{"dependabot" => kind}, fn answer ->
          answer
          |> put_in(["data", "repository", "pullRequest", "authorAssociation"], association)
          |> update_in(["data", "repository", "pullRequest", "timelineItems", "nodes"], fn
            nodes ->
              Enum.map(nodes, fn
                %{"label" => %{"name" => "go"}} = event ->
                  put_in(event, ["actor", "__typename"], "User")

                event ->
                  event
              end)
          end)
        end)

      assert %{"login" => "dependabot", "isBot" => true, "association" => ^association} =
               trust["author"]

      assert %{"login" => "dependabot", "isUser" => true, "association" => nil, "role" => ^role} =
               trust["labeled"]

      assert [_] = permission_reads(context)
    end
  end

  # Synthetic: a bot with the login of the user who labelled at the same second.
  test "a bot with a user's login at the same time is someone else", context do
    trust =
      trust(context, "nodejs_node_67326", "invalid", %{"MikeMcC399" => "admin"}, fn answer ->
        update_in(answer, ["data", "repository", "pullRequest", "timelineItems", "nodes"], fn
          nodes ->
            bot =
              nodes
              |> List.last()
              |> put_in(["actor", "__typename"], "Bot")

            nodes ++ [bot]
        end)
      end)

    assert %{"login" => "MikeMcC399", "isBot" => true, "role" => nil} = trust["labeled"]

    assert [%{"login" => "MikeMcC399", "isUser" => true, "role" => "admin"}] =
             trust["labeled"]["tied"]
  end

  # Synthetic: the trigger label's second is the earliest of a full page, so GitHub may
  # have left out an event of the same second, by anyone. One unseen counts among the
  # tied, unless GitHub says the page is all there is.
  test "a trigger at the earliest time of a full page has an unseen actor tied", context do
    page = fn has_previous, unrelated_at ->
      fn answer ->
        update_in(answer, ["data", "repository", "pullRequest", "timelineItems"], fn items ->
          trigger = Enum.find(items["nodes"], &(&1["label"]["name"] == "invalid"))

          unrelated =
            for n <- 1..99,
                do: %{trigger | "createdAt" => unrelated_at, "label" => %{"name" => "l#{n}"}}

          %{
            "pageInfo" => %{"hasPreviousPage" => has_previous},
            "nodes" => [trigger | unrelated]
          }
        end)
      end
    end

    at = "2026-11-07T22:50:50Z"

    trust =
      trust(context, "nodejs_node_67326", "invalid", %{"MikeMcC399" => "admin"}, page.(true, at))

    assert %{"login" => "MikeMcC399", "role" => "admin"} = trust["labeled"]
    assert [%{"login" => nil}] = trust["labeled"]["tied"]

    # Not said either way, a full page is taken as cut.
    trust =
      trust(context, "nodejs_node_67326", "invalid", %{"MikeMcC399" => "admin"}, fn answer ->
        answer
        |> page.(true, at).()
        |> update_in(
          ["data", "repository", "pullRequest", "timelineItems"],
          &Map.delete(&1, "pageInfo")
        )
      end)

    assert [%{"login" => nil}] = trust["labeled"]["tied"]

    trust =
      trust(context, "nodejs_node_67326", "invalid", %{"MikeMcC399" => "admin"}, page.(false, at))

    refute trust["labeled"]["tied"]

    # The page's earliest time is before the trigger's, so nothing left out ties with it.
    trust =
      trust(
        context,
        "nodejs_node_67326",
        "invalid",
        %{"MikeMcC399" => "admin"},
        page.(true, "2026-11-07T22:50:49Z")
      )

    refute trust["labeled"]["tied"]
  end

  # Synthetic: the login changed hands between the trust read and the permission
  # read, so GitHub's answer is of another account: its role is not this actor's.
  test "a permission GitHub gives of another account is not the actor's", context do
    trust =
      trust(
        context,
        "nodejs_node_67326",
        "invalid",
        %{"MikeMcC399" => "admin"},
        & &1,
        %{"MikeMcC399" => "id-new-holder"}
      )

    assert %{"login" => "MikeMcC399", "id" => "id-MikeMcC399", "role" => nil} = trust["labeled"]
  end

  # Synthetic: GitHub signed a commit whose author links to a member, but whose
  # committer links to no account. Whoever committed it is whoever can push to the
  # head, never the author its email links to: on a branch of the repository its
  # writers, who add no supplier.
  test "an unlinked committer is whoever can push, never the email-linked author", context do
    edit = fn answer ->
      put_in(answer, ["data", "repository", "pullRequest", "commits"], %{
        "pageInfo" => %{"hasNextPage" => false},
        "nodes" => [
          %{
            "commit" => %{
              "committer" => %{"user" => nil},
              "author" => %{
                "user" => %{"__typename" => "User", "login" => "olafura", "id" => "U_1"}
              },
              "signature" => %{"isValid" => true, "wasSignedByGitHub" => true, "signer" => nil}
            }
          }
        ]
      })
    end

    trust = trust(context, "hal-c2_hal-c2_1423", nil, %{}, edit)
    assert trust["committers"] == []
    assert trust["committersComplete"] == true
  end

  # Synthetic (#2094): a stranger can set any member's email (or noreply@github.com
  # for web-flow) on an unsigned commit so GitHub links committer/author to a member.
  # No signature vouching for it, a commit is supplied by whoever can push to the
  # head repository, never the email-linked member.
  defp unsigned_commits(answer, head) do
    member = %{"__typename" => "User", "login" => "olafura", "id" => "U_1"}
    web_flow = %{"__typename" => "User", "login" => "web-flow", "id" => "U_3"}

    answer
    |> update_in(["data", "repository", "pullRequest"], &Map.merge(&1, head))
    |> put_in(["data", "repository", "pullRequest", "commits"], %{
      "pageInfo" => %{"hasNextPage" => false},
      "nodes" => [
        %{
          "commit" => %{
            "committer" => %{"user" => member},
            "author" => %{"user" => member},
            "signature" => nil
          }
        },
        %{
          "commit" => %{
            "committer" => %{"user" => web_flow},
            "author" => %{"user" => member},
            "signature" => %{"isValid" => false, "wasSignedByGitHub" => false, "signer" => member}
          }
        }
      ]
    })
  end

  test "unsigned commits on a branch of the repository add no supplier", context do
    edit = &unsigned_commits(&1, %{"isCrossRepository" => false})
    trust = trust(context, "hal-c2_hal-c2_1423", nil, %{}, edit)
    assert trust["committers"] == []
    assert trust["committersComplete"] == true
    assert trust["committersInferred"] == false
  end

  test "unsigned commits on a fork are its owner's, never the email-linked member", context do
    stranger = %{"__typename" => "User", "login" => "stranger", "id" => "U_2"}

    edit =
      &unsigned_commits(&1, %{"isCrossRepository" => true, "headRepositoryOwner" => stranger})

    trust = trust(context, "hal-c2_hal-c2_1423", nil, %{"stranger" => "read"}, edit)

    assert [%{"login" => "stranger", "id" => "U_2", "type" => "User", "role" => "read"}] =
             trust["committers"]
  end

  # Anyone the author lets push to their fork can add a commit there, and no signature
  # tells whose it is, so naming the author is a guess and says so.
  test "unsigned commits on the author's own fork are put down to the author", context do
    owner = %{"__typename" => "User", "login" => "olafura", "id" => "U_1"}
    edit = &unsigned_commits(&1, %{"isCrossRepository" => true, "headRepositoryOwner" => owner})
    trust = trust(context, "hal-c2_hal-c2_1423", nil, %{}, edit)

    assert [%{"login" => "olafura", "id" => "U_1", "association" => "MEMBER"}] =
             trust["committers"]

    assert trust["committersInferred"] == true
    # The author's own, which holds for them as the supplier too.
    assert [read] = permission_reads(context)
    assert read =~ "collaborators/olafura/permission"
  end

  test "a head whose every commit on the author's fork is signed is not a guess", context do
    owner = %{"__typename" => "User", "login" => "olafura", "id" => "U_1"}
    signature = %{"isValid" => true, "wasSignedByGitHub" => false, "signer" => owner}
    signed = %{"commit" => %{"committer" => %{"user" => owner}, "signature" => signature}}
    nodes = ["data", "repository", "pullRequest", "commits", "nodes"]

    fork =
      &unsigned_commits(&1, %{"isCrossRepository" => true, "headRepositoryOwner" => owner})

    trust = &trust(context, "hal-c2_hal-c2_1423", nil, %{}, &1)

    all_signed = trust.(&(&1 |> fork.() |> put_in(nodes, [signed])))
    assert [%{"login" => "olafura"}] = all_signed["committers"]
    assert all_signed["committersInferred"] == false

    # One unsigned commit among them is enough, whoever's account it falls together with.
    one_unsigned = trust.(&(&1 |> fork.() |> update_in(nodes, fn all -> [signed | all] end)))
    assert [%{"login" => "olafura"}] = one_unsigned["committers"]
    assert one_unsigned["committersInferred"] == true
  end

  test "unsigned commits on a fork that is gone are no one's", context do
    edit = &unsigned_commits(&1, %{"isCrossRepository" => true, "headRepositoryOwner" => nil})
    trust = trust(context, "hal-c2_hal-c2_1423", nil, %{}, edit)
    assert trust["committers"] == [%{"login" => nil}]
  end

  # Synthetic: a signature GitHub verified overrules who can push: a stranger's
  # signed commit on a branch of the repository is the stranger's.
  test "a signed commit on a branch of the repository is its signer's", context do
    stranger = %{"__typename" => "User", "login" => "stranger", "id" => "U_2"}

    edit = fn answer ->
      answer
      |> unsigned_commits(%{"isCrossRepository" => false})
      |> update_in(["data", "repository", "pullRequest", "commits", "nodes"], fn nodes ->
        nodes ++
          [
            %{
              "commit" => %{
                "committer" => %{"user" => stranger},
                "signature" => %{
                  "isValid" => true,
                  "wasSignedByGitHub" => false,
                  "signer" => stranger
                }
              }
            }
          ]
      end)
    end

    trust = trust(context, "hal-c2_hal-c2_1423", nil, %{"stranger" => "read"}, edit)
    assert [%{"login" => "stranger", "id" => "U_2", "role" => "read"}] = trust["committers"]
  end

  # Synthetic (#2094): a commit signed by a stranger whose commit email links to a
  # member names the verified signer (the stranger), never the email-linked member.
  test "a commit signed by a stranger with a member's email names the signer", context do
    member = %{"__typename" => "User", "login" => "olafura", "id" => "U_1"}
    stranger = %{"__typename" => "User", "login" => "stranger", "id" => "U_2"}

    edit = fn answer ->
      put_in(answer, ["data", "repository", "pullRequest", "commits"], %{
        "pageInfo" => %{"hasNextPage" => false},
        "nodes" => [
          %{
            "commit" => %{
              "committer" => %{"user" => member},
              "author" => %{"user" => member},
              "signature" => %{
                "isValid" => true,
                "wasSignedByGitHub" => false,
                "signer" => stranger
              }
            }
          }
        ]
      })
    end

    trust = trust(context, "hal-c2_hal-c2_1423", nil, %{"stranger" => "read"}, edit)
    assert [%{"login" => "stranger", "id" => "U_2", "role" => "read"}] = trust["committers"]
  end

  # Dependabot's pull request on cli/cli (#2207): GitHub signed its commit (signer
  # `web-flow`), the committer `GitHub <noreply@github.com>` links no account, and the
  # author's `user` is a `User`-typed `dependabot[bot]` with the bot's node id, linked
  # by its noreply email alone. On a branch of the repository, which only its
  # writers can push to, the commit adds no supplier: the bot that opened it stands
  # behind it.
  test "a GitHub-signed bot commit on a branch of the repository adds no supplier",
       context do
    trust = trust(context, "cli_cli_15302", nil)

    assert %{"login" => "dependabot", "id" => "MDM6Qm90NDk2OTkzMzM=", "type" => "Bot"} =
             trust["author"]

    assert trust["isCrossRepository"] == false
    assert trust["committers"] == []
    assert trust["committersComplete"] == true
    assert trust["pusher"] == nil
  end

  # Dependabot's commit as GitHub returns it, on someone else's head.
  defp bot_commit(answer, head) do
    commit =
      answer
      |> get_in(["data", "repository", "pullRequest", "commits", "nodes"])
      |> hd()

    answer
    |> update_in(["data", "repository", "pullRequest"], &Map.merge(&1, head))
    |> put_in(["data", "repository", "pullRequest", "commits", "nodes"], [commit])
  end

  @stranger %{"__typename" => "User", "login" => "stranger", "id" => "U_2"}

  # Synthetic: GitHub signs a squash merge with its own key and names whoever opened
  # the pull request as the author, whoever merged it and whatever its commits were.
  # So its signature vouches for no author or committer: on a fork, the owner is a guess.
  test "a commit GitHub signed itself is never put down to the author it names", context do
    owner = %{"__typename" => "User", "login" => "olafura", "id" => "U_1"}
    web_flow = %{"__typename" => "User", "login" => "web-flow", "id" => "U_3"}

    for committer <- [nil, web_flow, owner] do
      edit = fn answer ->
        answer
        |> update_in(
          ["data", "repository", "pullRequest"],
          &Map.merge(&1, %{"isCrossRepository" => true, "headRepositoryOwner" => @stranger})
        )
        |> put_in(["data", "repository", "pullRequest", "commits"], %{
          "pageInfo" => %{"hasNextPage" => false},
          "nodes" => [
            %{
              "commit" => %{
                "committer" => %{"user" => committer},
                "author" => %{"user" => owner},
                "signature" => %{
                  "isValid" => true,
                  "wasSignedByGitHub" => true,
                  "signer" => web_flow
                }
              }
            }
          ]
        })
      end

      trust = trust(context, "hal-c2_hal-c2_1423", nil, %{"stranger" => "read"}, edit)
      assert [%{"login" => "stranger", "id" => "U_2"}] = trust["committers"]
      assert trust["committersInferred"] == true
    end
  end

  # Synthetic (#2207): a stranger makes GitHub sign a commit on their fork carrying
  # Dependabot's noreply email, which links its author to the bot. The fork's owner
  # supplied it, never the bot.
  test "a GitHub-signed commit with a bot's email on a fork is the fork owner's", context do
    edit =
      &bot_commit(&1, %{
        "isCrossRepository" => true,
        "headRepositoryOwner" => @stranger
      })

    trust = trust(context, "cli_cli_15302", nil, %{"stranger" => "read"}, edit)
    assert [%{"login" => "stranger", "id" => "U_2", "role" => "read"}] = trust["committers"]
  end

  # Synthetic (#2207): an unsigned commit carrying Dependabot's name and email on a
  # stranger's fork is the stranger's.
  test "an unsigned commit with a bot's name on a fork is the fork owner's", context do
    edit = fn answer ->
      answer
      |> bot_commit(%{"isCrossRepository" => true, "headRepositoryOwner" => @stranger})
      |> put_in(
        [
          "data",
          "repository",
          "pullRequest",
          "commits",
          "nodes",
          Access.at(0),
          "commit",
          "signature"
        ],
        nil
      )
    end

    trust = trust(context, "cli_cli_15302", nil, %{"stranger" => "read"}, edit)
    assert [%{"login" => "stranger", "id" => "U_2", "role" => "read"}] = trust["committers"]
  end

  # Synthetic (#2207): someone rebases Dependabot's commit, signing it themself, and
  # force-pushes it. The commit keeps the bot's email, but it and the head are theirs.
  test "a bot's commit rebased by a person is that person's", context do
    edit = fn answer ->
      answer
      |> bot_commit(%{})
      |> update_in(
        ["data", "repository", "pullRequest", "commits", "nodes", Access.at(0), "commit"],
        &Map.merge(&1, %{
          "committer" => %{"user" => @stranger},
          "signature" => %{"isValid" => true, "wasSignedByGitHub" => false, "signer" => @stranger}
        })
      )
      |> update_in(["data", "repository", "pullRequest", "timelineItems", "nodes"], fn nodes ->
        nodes ++
          [
            %{
              "__typename" => "HeadRefForcePushedEvent",
              "createdAt" => "2026-12-10T00:00:00Z",
              "actor" => @stranger
            }
          ]
      end)
    end

    trust = trust(context, "cli_cli_15302", nil, %{"stranger" => "read"}, edit)
    assert [%{"login" => "stranger", "id" => "U_2", "role" => "read"}] = trust["committers"]
    assert %{"login" => "stranger", "id" => "U_2", "role" => "read"} = trust["pusher"]
  end

  # Synthetic: a hundred later label events push the last force-push out of the page
  # GitHub gives. Who force-pushed is unknown then, never no one.
  test "a force-push older than the page read is someone unknown", context do
    page = fn has_previous ->
      fn answer ->
        update_in(answer, ["data", "repository", "pullRequest", "timelineItems"], fn items ->
          trigger = Enum.find(items["nodes"], &(&1["label"]["name"] == "invalid"))

          labels =
            for n <- 1..100,
                do: %{
                  trigger
                  | "createdAt" => "2026-11-07T22:50:50Z",
                    "label" => %{"name" => "l#{n}"}
                }

          %{"pageInfo" => %{"hasPreviousPage" => has_previous}, "nodes" => labels}
        end)
      end
    end

    assert %{"login" => nil} =
             trust(context, "nodejs_node_67326", nil, %{}, page.(true))["pusher"]

    # A page GitHub says is all there is shows every force-push: there was none.
    assert trust(context, "nodejs_node_67326", nil, %{}, page.(false))["pusher"] == nil
  end

  # GitHub gives an event of an account since deleted no actor: its force-push is
  # someone's all the same, not none.
  test "a force-push by a deleted account is someone unknown", context do
    edit = fn answer ->
      update_in(
        answer,
        ["data", "repository", "pullRequest", "timelineItems", "nodes"],
        fn nodes ->
          nodes ++
            [
              %{
                "__typename" => "HeadRefForcePushedEvent",
                "createdAt" => "2026-11-07T22:50:50Z",
                "actor" => nil
              }
            ]
        end
      )
    end

    assert %{"login" => nil} = trust(context, "hal-c2_hal-c2_1423", nil, %{}, edit)["pusher"]
  end

  # Synthetic: whose comments a review may be told of is judged by what each can do. Each
  # is a request, so only ten members or collaborators are asked about.
  test "what the authors of comments can do is read for ten members or collaborators",
       context do
    actor = fn login, association ->
      %{"login" => login, "id" => "id-#{login}", "isUser" => true, "association" => association}
    end

    permission = fn login, role, id ->
      %{
        "args" => ["collaborators/#{login}/permission"],
        "stdout" => %{
          "permission" => if(role == "triage", do: "read", else: role),
          "role_name" => role,
          "user" => %{"login" => login, "node_id" => id}
        }
      }
    end

    read = fn rules, actors ->
      File.write!(Path.join(context.dir, "rules.json"), JSON.encode!(rules))
      File.write!(Path.join(context.dir, "gh.log"), "")
      ref = %{cwd: context.dir, host: "github.com", repository: "acme/api", number: 12}
      GitHub.roles(ref, actors)
    end

    refused = %{
      "args" => ["collaborators/hidden/permission"],
      "exit" => 1,
      "stderr" => "gh: Must have push access to view collaborator permission. (HTTP 403)\n"
    }

    assert {:ok, roles} =
             read.(
               [
                 permission.("writer", "write", "id-writer"),
                 permission.("triager", "triage", "id-triager"),
                 # The login changed hands since the comment was read.
                 permission.("renamed", "admin", "id-another"),
                 refused
               ],
               [
                 actor.("writer", "MEMBER"),
                 actor.("triager", "COLLABORATOR"),
                 actor.("renamed", "MEMBER"),
                 actor.("hidden", "MEMBER"),
                 actor.("passer", "NONE"),
                 actor.("past", "CONTRIBUTOR")
               ]
             )

    assert roles == %{"id-writer" => "write", "id-triager" => "triage"}
    assert length(permission_reads(context)) == 4

    many = for n <- 1..12, do: "m#{n}"

    assert {:ok, roles} =
             read.(
               for(login <- many, do: permission.(login, "write", "id-#{login}")),
               for(login <- many, do: actor.(login, "MEMBER"))
             )

    assert roles == Map.new(Enum.take(many, 10), &{"id-#{&1}", "write"})
    assert length(permission_reads(context)) == 10
  end
end
