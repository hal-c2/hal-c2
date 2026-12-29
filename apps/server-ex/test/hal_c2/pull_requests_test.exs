defmodule HalC2.PullRequestsTest do
  use ExUnit.Case, async: false

  alias HalC2.PullRequests
  alias HalC2.PullRequests.GitHub

  @moduletag :tmp_dir
  @fake_gh Path.expand("../support/fake_gh.py", __DIR__)
  @ref %{"projectId" => "p1", "repository" => "acme/widgets", "number" => 5}

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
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

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.PullRequests.Refreshes)
    # Forgets who is signed in, which other tests may have cached.
    {:ok, nil} = PullRequests.invalidate(%{})

    :ok = HalC2.Shell.subscribe(self())
    project!(dir, "p1", "https://github.com/acme/widgets.git")
    File.write!(Path.join(dir, "gh.log"), "")
    %{dir: dir}
  end

  test "checks are one per check, the newest run of each, qualified when names clash" do
    raw = [
      %{
        "__typename" => "CheckRun",
        "name" => "test",
        "workflowName" => "CI",
        "status" => "COMPLETED",
        "conclusion" => "FAILURE",
        "completedAt" => "2026-01-01T00:00:00Z"
      },
      %{
        "__typename" => "CheckRun",
        "name" => "test",
        "workflowName" => "CI",
        "status" => "COMPLETED",
        "conclusion" => "SUCCESS",
        "completedAt" => "2026-01-02T00:00:00Z",
        "detailsUrl" => "https://ci/2"
      },
      %{
        "__typename" => "CheckRun",
        "name" => "test",
        "workflowName" => "Nightly",
        "status" => "IN_PROGRESS",
        "conclusion" => ""
      },
      %{
        "__typename" => "StatusContext",
        "context" => "deploy",
        "state" => "ERROR",
        "targetUrl" => "https://deploy"
      },
      %{"__typename" => "CheckRun", "name" => "", "context" => nil},
      # A failing context blank once trimmed is not named either, and a named
      # one is stored trimmed: `failedChecks` come from these names.
      %{"__typename" => "StatusContext", "context" => "  ", "state" => "FAILURE"},
      %{
        "__typename" => "CheckRun",
        "name" => " lint ",
        "status" => "COMPLETED",
        "conclusion" => "FAILURE"
      }
    ]

    assert GitHub.checks(raw) == [
             %{
               "name" => "CI / test",
               "status" => "success",
               "description" => nil,
               "url" => "https://ci/2"
             },
             %{
               "name" => "Nightly / test",
               "status" => "pending",
               "description" => nil,
               "url" => nil
             },
             %{
               "name" => "deploy",
               "status" => "failure",
               "description" => nil,
               "url" => "https://deploy"
             },
             %{"name" => "lint", "status" => "failure", "description" => nil, "url" => nil}
           ]

    # A run still going outranks a finished run of the same check, in either order.
    for raw <- [
          [
            %{
              "name" => "build",
              "status" => "COMPLETED",
              "conclusion" => "SUCCESS",
              "completedAt" => "2026-01-02T00:00:00Z"
            },
            %{"name" => "build", "status" => "IN_PROGRESS", "startedAt" => "2026-01-01T00:00:00Z"}
          ],
          [
            %{"name" => "build", "status" => "QUEUED"},
            %{
              "name" => "build",
              "status" => "COMPLETED",
              "conclusion" => "SUCCESS",
              "completedAt" => "2026-01-02T00:00:00Z"
            }
          ]
        ] do
      assert [%{"name" => "build", "status" => "pending"}] = GitHub.checks(raw)
    end

    # The newest run wins however its time is spelled (".500Z" sorts before "Z").
    assert [%{"name" => "build", "status" => "failure"}] =
             GitHub.checks([
               %{
                 "name" => "build",
                 "status" => "COMPLETED",
                 "conclusion" => "SUCCESS",
                 "completedAt" => "2026-10-16T12:00:00Z"
               },
               %{
                 "name" => "build",
                 "status" => "COMPLETED",
                 "conclusion" => "FAILURE",
                 "completedAt" => "2026-10-16T12:00:00.500Z"
               }
             ])

    assert %{kind: "github", host: "github.com", repository: "acme/widgets"} =
             PullRequests.parse_remote("git@github.com:acme/widgets.git")

    assert %{kind: "gitlab", repository: "group/sub/app"} =
             PullRequests.parse_remote("https://gitlab.com/group/sub/app")
  end

  # Upstream #31781: ssh_config can name the user, so `host:path` alone is SSH.
  test "an SSH remote needs no user and may name a single repository" do
    assert %{host: "gitserver", repository: "repo", kind: "unknown"} =
             PullRequests.parse_remote("gitserver:repo.git")

    assert %{host: "gitserver", repository: "srv/repo"} =
             PullRequests.parse_remote("gitserver:/srv/repo.git/")

    assert %{host: "github.com", repository: "acme/widgets", kind: "github"} =
             PullRequests.parse_remote("github.com:acme/widgets.git")

    # A Windows drive, a local path, an empty path and a remote helper are not SSH.
    for url <- ["C:\\repo", "./work:repo.git", "gitserver:", "persistent::https://x/y"],
        do: assert(PullRequests.parse_remote(url) == nil, url)
  end

  test "a remote on an IPv6 host names its repository in ssh's form and in a URL" do
    for url <- [
          "git@[2001:db8::1]:org/repo.git",
          "[2001:DB8::1]:org/repo.git",
          "git@[2001:db8:0:0:0:0:0:1]:org/repo",
          "ssh://git@[2001:db8::1]:2222/org/repo.git",
          "https://[2001:db8::1]:3000/org/repo.git"
        ] do
      assert %{host: "2001:db8::1", repository: "org/repo", kind: "unknown"} =
               PullRequests.parse_remote(url),
             url
    end

    # What stands in brackets is an address, never another host's name with a port.
    refute match?(%{kind: "github"}, PullRequests.parse_remote("[git@github.com:22]:o/r.git"))
    refute match?(%{kind: "github"}, PullRequests.parse_remote("git@[github.com]:o/r.git"))

    for host <- ["2001:db8::1", "[2001:db8::1]", "[2001:db8::1]:3000"],
        do: assert(PullRequests.host_kind(host) == "unknown", host)

    assert PullRequests.host_kind("GitHub.com:443") == "github"
    assert PullRequests.host_kind("[github.com]:443") == "unknown"
  end

  test "a web server's name keeps its port, and an IPv6 address its brackets with one" do
    for {url, server} <- [
          {"https://[2001:DB8::1]:8443/a/b", "[2001:db8::1]:8443"},
          {"https://[2001:db8:0:0:0:0:0:1]/a/b", "2001:db8::1"},
          {"https://GitHub.Acme.dev:8443/a/b", "github.acme.dev:8443"},
          {"https://github.acme.dev:443/a/b", "github.acme.dev"}
        ],
        do: assert(PullRequests.web_server(url) == server, url)
  end

  test "GitHub Enterprise hosts need an explicit gh host entry", %{dir: dir} do
    config = Path.join(dir, "gh-config")
    File.mkdir_p!(config)
    previous = System.get_env("GH_CONFIG_DIR")
    System.put_env("GH_CONFIG_DIR", config)

    on_exit(fn ->
      if previous,
        do: System.put_env("GH_CONFIG_DIR", previous),
        else: System.delete_env("GH_CONFIG_DIR")
    end)

    assert %{kind: "unknown"} =
             PullRequests.parse_remote("git@github.example.com:acme/widgets.git")

    assert %{kind: "unknown"} =
             PullRequests.parse_remote("git@github.attacker.example:acme/widgets.git")

    File.write!(Path.join(config, "hosts.yml"), "github.example.com:\n    user: octo\n")

    assert %{kind: "github"} =
             PullRequests.parse_remote("git@github.example.com:acme/widgets.git")

    # Its web address says the server's port; that of an SSH one is no web port.
    for {remote, host} <- [
          {"https://github.example.com:8443/acme/widgets.git", "github.example.com:8443"},
          {"https://github.example.com:443/acme/widgets.git", "github.example.com"},
          {"ssh://git@github.example.com:2222/acme/widgets.git", "github.example.com"}
        ],
        do: assert(%{kind: "github", host: ^host} = PullRequests.parse_remote(remote))

    assert %{kind: "unknown"} =
             PullRequests.parse_remote("git@github.attacker.example:acme/widgets.git")

    project!(dir, "attacker", "git@github.attacker.example:acme/widgets.git")

    assert {:error, %{"_tag" => "PullRequestUnavailableError", "provider" => "unknown"}} =
             PullRequests.detail(%{
               "projectId" => "attacker",
               "repository" => "acme/widgets",
               "number" => 1
             })

    assert File.read!(Path.join(dir, "gh.log")) == ""
  end

  test "a listing reads each repository, newest first, and carries on from a cursor", %{dir: dir} do
    rules!(dir, [
      viewer_rule(),
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestList", "repo:acme/widgets"],
        "pulls" => [
          pr(5, "2026-03-02T00:00:00Z", %{
            "reviewRequests" => [%{"login" => "octo"}],
            "latestReviews" => [%{"state" => "APPROVED", "author" => %{"login" => "bot"}}],
            "statusCheckRollup" => [
              %{"name" => "ci", "status" => "COMPLETED", "conclusion" => "SUCCESS"}
            ],
            "labels" => [%{"name" => "bug", "color" => "ff0000"}]
          }),
          pr(4, "2026-03-01T00:00:00Z", %{"isDraft" => true}),
          %{"number" => "malformed"}
        ]
      }
    ])

    assert {:ok, result} = PullRequests.list(%{"state" => "open", "limit" => 1})
    assert result["viewers"] == %{"github.com" => "octo"}

    assert [
             %{
               "host" => "github.com",
               "kind" => "github",
               "configured" => true,
               "projectCount" => 1
             }
           ] =
             result["providers"]

    assert [entry] = result["entries"]

    assert %{
             "number" => 5,
             "projectId" => "p1",
             "repository" => "acme/widgets",
             "viewerReviewRequested" => true,
             "reviewDecision" => "approved",
             "checksState" => "passing",
             "labels" => [%{"name" => "bug", "color" => "ff0000"}],
             "author" => %{
               "login" => "someone",
               "avatarUrl" => "https://github.com/someone.png?size=80"
             }
           } = entry

    assert result["truncated"]
    assert %{"github.com acme/widgets" => cursor} = result["nextCursors"]
    assert cursor == "2026-03-02T00:00:00Z|1|5"

    [list | _] = listings(dir)
    assert list["variables"]["q"] =~ ~r/^repo:acme\/widgets is:pr is:open .*sort:updated-desc$/

    assert {:ok, next} =
             PullRequests.list(%{
               "state" => "open",
               "limit" => 2,
               "cursors" => result["nextCursors"]
             })

    # The row already sent at the boundary is not sent again.
    assert Enum.map(next["entries"], & &1["number"]) == [4]

    assert Enum.any?(listings(dir), &(&1["variables"]["q"] =~ "updated:<=2026-03-02T00:00:00Z"))

    assert {:error, %{"_tag" => "PullRequestOperationError", "operation" => "list"}} =
             PullRequests.list(%{"state" => "open", "cursors" => %{"x" => "nonsense"}})
  end

  test "a signed-out gh is reported as the fix", %{dir: dir} do
    rules!(dir, [
      %{
        "args" => ["api user"],
        "exit" => 1,
        "stderr" => "To get started with GitHub CLI, please run:  gh auth login\n"
      }
    ])

    assert {:error,
            %{
              "_tag" => "PullRequestUnavailableError",
              "reason" => "cli-unauthenticated",
              "provider" => "github"
            }} =
             PullRequests.list(%{"state" => "open"})
  end

  test "a host that fails is answered in words to act on, with its own text kept apart",
       %{dir: dir} do
    rules!(dir, [
      viewer_rule(),
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestList", "repo:acme/widgets"],
        "exit" => 1,
        "stderr" => "HTTP 504: 504 Gateway Timeout (https://api.github.com/graphql)\n"
      }
    ])

    assert {:ok, %{"entries" => [], "errors" => [error]}} =
             PullRequests.list(%{"state" => "open"})

    # Each smaller page was tried before giving up.
    assert Enum.map(listings(dir), & &1["variables"]["first"]) == [50, 25, 12, 10]

    assert error["reason"] == "github.com did not answer in time. Try again."
    assert error["message"] == "acme/widgets could not be read: #{error["reason"]}"
    assert error["detail"] =~ "https://api.github.com/graphql"
    refute error["message"] =~ "http"
  end

  # `HalC2.GitHub.gh/3` picks the credential; the message has to name that one.
  test "a repository GitHub hides names the credential it refused, not its value", %{dir: dir} do
    names = ~w(GH_TOKEN GITHUB_TOKEN GH_CONFIG_DIR)
    was = Map.new(names, &{&1, System.get_env(&1)})

    on_exit(fn ->
      for {n, v} <- was, do: if(v, do: System.put_env(n, v), else: System.delete_env(n))
    end)

    Enum.each(names, &System.delete_env/1)
    System.put_env("GH_CONFIG_DIR", dir)

    reason = fn stderr ->
      rules!(dir, [
        viewer_rule(),
        %{
          "args" => ["api graphql"],
          "stdin" => ["PullRequestList"],
          "exit" => 1,
          "stderr" => stderr
        }
      ])

      {:ok, nil} = PullRequests.invalidate(%{})
      assert {:ok, %{"errors" => [error]}} = PullRequests.list(%{"state" => "open"})
      error["reason"]
    end

    hidden = "gh: Could not resolve to a Repository with the name 'acme/widgets'.\n"
    sso = "gh: Resource protected by organization SAML enforcement. (HTTP 403)\n"

    for stderr <- [hidden, sso, "gh: Not Found (HTTP 404)\n"],
        do: assert(reason.(stderr) =~ "the GitHub CLI's login cannot see it.")

    System.put_env("GITHUB_TOKEN", "s3cret-value")
    named = reason.(hidden)
    assert named =~ "the MC's environment token (GITHUB_TOKEN) cannot see it."
    refute named =~ "s3cret"

    # gh takes GH_TOKEN first.
    System.put_env("GH_TOKEN", "s3cret-other")
    assert reason.(hidden) =~ "(GH_TOKEN) cannot see it."
    System.delete_env("GH_TOKEN")

    # The one the command started with, whatever is set by the time it answers.
    [asked, answer] = fifos = Enum.map(~w(asked answer), &Path.join(dir, &1))
    {_, 0} = System.cmd("mkfifo", fifos)

    rules!(dir, [
      viewer_rule(),
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestList"],
        "run" => "echo > '#{asked}'; cat '#{answer}'",
        "exit" => 1,
        "stderr" => hidden
      }
    ])

    {:ok, nil} = PullRequests.invalidate(%{})
    listing = Task.async(fn -> PullRequests.list(%{"state" => "open"}) end)
    {_, 0} = System.cmd("cat", [asked])
    System.put_env("GH_TOKEN", "s3cret-other")
    {_, 0} = System.cmd("sh", ["-c", "echo > '#{answer}'"])
    assert {:ok, %{"errors" => [error]}} = Task.await(listing, :infinity)
    assert error["reason"] =~ "(GITHUB_TOKEN) cannot see it."
  end

  test "a hiccup is worth trying again, a refusal is not, whatever names it quotes" do
    for detail <- [
          "HTTP 502: Bad Gateway (https://api.github.com/graphql)",
          "gh: unexpected end of JSON input",
          "gh: unexpected EOF",
          "dial tcp: lookup api.github.com: no such host",
          "error connecting to api.github.com: could not resolve host",
          # GitHub sends its own hiccup as a 422 that says to try again.
          "Pull request operation submitReview failed: Unprocessable Entity: An internal error occurred, please try again. (HTTP 422)"
        ],
        do: assert(PullRequests.transient?(detail), detail)

    for detail <- [
          "GraphQL: Could not resolve to a Repository with the name 'acme/timeout'. (repository)",
          "GraphQL: Could not resolve to a PullRequest with the number of 7. (repository.pullRequest)",
          "gh: Not Found (HTTP 404) https://api.github.com/repos/acme/timeout/pulls/7",
          "gh: Unprocessable Entity (HTTP 422)",
          "Pull request operation submitReview failed: Unprocessable Entity: Validation Failed (HTTP 422)",
          "gh: Bad credentials (HTTP 401)",
          "gh: Resource not accessible by integration (HTTP 403)"
        ],
        do: refute(PullRequests.transient?(detail), detail)
  end

  test "a repository too busy to list in one page is read in smaller pages", %{dir: dir} do
    rows =
      for n <- 30..1//-1,
          do: pr(n, "2026-03-#{String.pad_leading("#{n}", 2, "0")}T00:00:00Z", %{})

    rules!(dir, [
      viewer_rule(),
      # GitHub gives up on a page of fifty, and once cuts a smaller one short.
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestList", ~s("first":50)],
        "exit" => 1,
        "stderr" => "HTTP 504: 504 Gateway Timeout (https://api.github.com/graphql)\n"
      },
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestList", ~s("first":25), ~s("after":null)],
        "exit" => 1,
        "stderr" => "unexpected end of JSON input\n"
      },
      %{"args" => ["api graphql"], "stdin" => ["PullRequestList"], "pulls" => rows}
    ])

    assert {:ok, %{"entries" => entries, "errors" => [], "truncated" => false}} =
             PullRequests.list(%{"state" => "open"})

    assert Enum.map(entries, & &1["number"]) == Enum.to_list(30..1//-1)

    # The page that answered sets the size of the rest.
    assert Enum.map(listings(dir), &{&1["variables"]["first"], &1["variables"]["after"]}) ==
             [{50, nil}, {25, nil}, {12, nil}, {12, "12"}, {12, "24"}]
  end

  test "an empty search is read again from the repository only when the index holds none of it",
       %{dir: dir} do
    rows = for n <- 300..1//-1, do: pr(n, "2026-03-01T00:00:00Z", %{})
    own = %{"args" => ["api graphql"], "stdin" => ["PullRequestListRepository"], "pulls" => rows}

    # Nothing of the viewer's, in a repository the index holds: the empty answer stands.
    rules!(dir, [
      viewer_rule(),
      %{"args" => ["api graphql"], "stdin" => ["PullRequestListIndexed"], "pulls" => rows},
      %{"args" => ["api graphql"], "stdin" => ["PullRequestListSearch"], "pulls" => []},
      own
    ])

    assert {:ok, %{"entries" => [], "errors" => [], "truncated" => false}} =
             PullRequests.list(%{"state" => "closed", "involvement" => "authored"})

    refute Enum.any?(listings(dir), &(&1["query"] =~ "PullRequestListRepository"))

    # A repository the index leaves out is read from its own list.
    File.rm!(Path.join(dir, "gh.log"))

    rules!(dir, [
      viewer_rule(),
      %{"args" => ["api graphql"], "stdin" => ["PullRequestListSearch"], "pulls" => []},
      %{"args" => ["api graphql"], "stdin" => ["PullRequestListIndexed"], "pulls" => []},
      own
    ])

    assert {:ok, %{"entries" => [_ | _]}} = PullRequests.list(%{"state" => "open"})
    assert Enum.any?(listings(dir), &(&1["query"] =~ "PullRequestListRepository"))
  end

  describe "a search by part of a word" do
    setup do
      start_supervised!(HalC2.PullRequests.Reads)
      :ok = clock(0)
      on_exit(fn -> Application.delete_env(:hal_c2, :pull_requests_clock) end)
    end

    @toast "2026-03-05T00:00:00Z"

    # GitHub lists `rows`, and answers a search for words with `found`.
    defp partial_rules!(dir, rows, found) do
      # A continuation asks for those last updated up to where the page before ended.
      after_page =
        for %{"updatedAt" => at} <- found do
          up_to = Enum.filter(found, &(&1["updatedAt"] <= at))
          %{"args" => ["api graphql"], "stdin" => ["updated:<=#{at}"], "pulls" => up_to}
        end

      rules!(
        dir,
        after_page ++
          [
            viewer_rule(),
            %{"args" => ["api graphql"], "stdin" => ["PullRequestListIndexed"], "pulls" => rows},
            %{
              "args" => ["api graphql"],
              "stdin" => ["PullRequestListSearch", ~S(\")],
              "pulls" => found
            },
            %{"args" => ["api graphql"], "stdin" => ["PullRequestList"], "pulls" => rows}
          ]
      )
    end

    defp numbers(input) do
      assert {:ok, %{"errors" => [], "entries" => entries} = listing} =
               PullRequests.list(Map.put(input, "state", "open"))

      {Enum.map(entries, & &1["number"]), listing}
    end

    test "keeps the rows already listed that hold it, beside what GitHub found", %{dir: dir} do
      toast = pr(42, @toast, %{"title" => "Completed Toast"})
      branch = pr(41, "2026-03-04T00:00:00Z", %{"headRefName" => "fix/toaster"})
      other = pr(40, "2026-03-03T00:00:00Z", %{"title" => "Charge tax"})
      body = pr(39, "2026-03-02T00:00:00Z", %{"title" => "Notices"})
      partial_rules!(dir, [toast, branch, other, body], [toast, body])

      # Nothing was listed before: what GitHub finds is all there is.
      assert {[42, 39], _} = numbers(%{"query" => "toa"})

      assert {[42, 41, 40, 39], _} = numbers(%{})
      asked = length(listings(dir))
      clock(31_000)
      assert {[42, 41, 39], _} = numbers(%{"query" => " TOA "})
      assert {[42], _} = numbers(%{"query" => "#42"}) |> then(fn {all, l} -> {all -- [39], l} end)
      # The rows it kept were read before, so the searches are all it asked.
      assert length(listings(dir)) == asked + 2
    end

    test "says nothing of a row's checks, nor of rows no longer remembered", %{dir: dir} do
      partial_rules!(dir, [pr(42, @toast, %{"title" => "Completed toast"})], [])
      assert {[42], _} = numbers(%{})
      assert {[], _} = numbers(%{"query" => "toa", "filters" => %{"checks" => "failure"}})
      assert {[42], _} = numbers(%{"query" => "toa"})
      assert {:ok, nil} = PullRequests.invalidate(%{})
      assert {[], _} = numbers(%{"query" => "toa"})
    end

    test "puts each row on the one page its update time belongs to", %{dir: dir} do
      day = fn n -> "2026-03-#{String.pad_leading("#{n}", 2, "0")}T00:00:00Z" end
      found = for n <- 28..1//-1, do: pr(n, day.(n), %{"title" => "toa #{n}"})
      newer = pr(101, "2026-03-27T12:00:00Z", %{"title" => "Completed toast"})
      older = pr(102, "2026-03-01T12:00:00Z", %{"title" => "Another toast"})
      partial_rules!(dir, [newer, older], found)
      assert {[101, 102], _} = numbers(%{"limit" => 10})

      pages =
        Stream.unfold(%{}, fn
          nil ->
            nil

          input ->
            {page, listing} = numbers(Map.merge(%{"query" => "toa", "limit" => 10}, input))
            next = listing["nextCursors"]
            {page, if(next != %{}, do: %{"cursors" => next})}
        end)
        |> Enum.take(6)

      # Each page holds as many as were asked for, the rows the search missed among them.
      assert Enum.map(pages, &length/1) == [10, 10, 10]
      assert 101 in hd(pages) and 102 in List.last(pages)
      assert List.flatten(pages) == [28, 101] ++ Enum.to_list(27..2//-1) ++ [102, 1]
    end

    # CodeRabbit on #4256: a page found again by its older remembered copy.
    test "a row the search found is not listed again where it was last remembered",
         %{dir: dir} do
      day = fn n -> "2026-03-#{String.pad_leading("#{n}", 2, "0")}T00:00:00Z" end
      toast = fn n, at -> pr(n, day.(at), %{"title" => "toa #{n}"}) end
      missed = pr(50, day.(3), %{"title" => "Completed toast"})
      partial_rules!(dir, [toast.(7, 5), missed, toast.(8, 2)], [])
      assert {[7, 50, 8], _} = numbers(%{"limit" => 3})

      # Both were updated since: one leads the search, one is on its second page.
      found = [toast.(7, 28)] ++ for(n <- 20..17//-1, do: toast.(n, n)) ++ [toast.(8, 16)]
      partial_rules!(dir, [], found)

      pages =
        Stream.unfold(%{}, fn
          nil ->
            nil

          input ->
            {page, listing} = numbers(Map.merge(%{"query" => "toa", "limit" => 3}, input))
            next = listing["nextCursors"]
            {page, if(next != %{}, do: %{"cursors" => next})}
        end)
        |> Enum.take(6)

      assert List.flatten(pages) == [7, 20, 19, 18, 17, 8, 50]
    end

    # #4272: a row the search answered for was remembered only after the page that held
    # it, so the page after that offered it again, as it was before its last update.
    test "a row the search found is not listed again once it is remembered mid-list",
         %{dir: dir} do
      day = fn n -> "2026-03-#{String.pad_leading("#{n}", 2, "0")}T00:00:00Z" end
      toast = fn n, at -> pr(n, day.(at), %{"title" => "toa #{n}"}) end
      found = for n <- 28..24//-1, do: toast.(n, n)

      # Nothing the search could miss is remembered when it starts. The list the MC
      # remembers is the one read for as many rows as the search asks for.
      partial_rules!(dir, [pr(9, day.(2), %{"title" => "Charge tax"})], found)
      assert {[9], _} = numbers(%{"limit" => 3})
      clock(31_000)

      pages =
        Stream.unfold({%{}, 1}, fn
          nil ->
            nil

          {input, page} ->
            {listed, listing} = numbers(Map.merge(%{"query" => "toa", "limit" => 3}, input))

            # Once the first page is out, the listing without words is read again, and
            # holds a row the search has already answered for, as it was before its last
            # update. It belongs further down the list by that copy alone.
            if page == 1 do
              partial_rules!(dir, [toast.(27, 10)], found)
              clock(62_000)
              assert {[27], _} = numbers(%{"limit" => 3})
              clock(93_000)
            end

            next = listing["nextCursors"]
            {listed, if(next != %{}, do: {%{"cursors" => next}, page + 1})}
        end)
        |> Enum.take(6)
        |> List.flatten()

      assert pages == [28, 27, 26, 25, 24]
    end

    # The search property: a row dropped from a page as sent before, for having the
    # boundary's instant, was forgotten once the boundary moved on.
    test "a row at the instant a page ended is not listed again two pages later",
         %{dir: dir} do
      day = fn n -> "2026-03-#{String.pad_leading("#{n}", 2, "0")}T00:00:00Z" end
      toast = fn n, at -> pr(n, day.(at), %{"title" => "toa #{n}"}) end

      # #7 is remembered as it was before its last update, which only the search tells of.
      partial_rules!(dir, [toast.(7, 2)], [])
      assert {[7], _} = numbers(%{"limit" => 1})
      partial_rules!(dir, [], [toast.(7, 20), toast.(6, 19), toast.(5, 18), toast.(4, 17)])
      clock(31_000)

      pages =
        Stream.unfold(%{}, fn
          nil ->
            nil

          input ->
            {page, listing} = numbers(Map.merge(%{"query" => "toa", "limit" => 1}, input))
            next = listing["nextCursors"]
            {page, if(next != %{}, do: %{"cursors" => next})}
        end)
        |> Enum.take(8)

      assert List.flatten(pages) == [7, 6, 5, 4]
    end

    test "carries what a full page left out on to the next, though GitHub has no more",
         %{dir: dir} do
      # All of one instant but the last: a boundary the pages share.
      missed = for n <- 11..13, do: pr(n, @toast, %{"title" => "Completed toast"})
      found = for n <- 1..2, do: pr(n, @toast, %{"title" => "toa #{n}"})
      last = pr(9, "2026-03-01T00:00:00Z", %{"title" => "Another toast"})
      partial_rules!(dir, missed ++ [last], found)
      assert {[_, _, _, 9], _} = numbers(%{"limit" => 4})

      search = %{"query" => "toa", "limit" => 4}
      assert {first, %{"truncated" => true, "nextCursors" => next}} = numbers(search)
      assert length(first) == 4

      assert {rest, %{"truncated" => false, "nextCursors" => none}} =
               numbers(Map.put(search, "cursors", next))

      assert none == %{} and List.last(rest) == 9
      assert Enum.sort(first ++ rest) == [1, 2, 9, 11, 12, 13]
    end
  end

  test "a project on another host is unsupported", %{dir: dir} do
    project!(dir, "p2", "https://gitlab.com/acme/app.git")

    assert {:error,
            %{
              "_tag" => "PullRequestUnavailableError",
              "reason" => "provider-unsupported",
              "provider" => "gitlab"
            }} =
             PullRequests.thread_comments(%{
               "projectId" => "p2",
               "repository" => "acme/app",
               "number" => 1,
               "threadId" => "t1"
             })

    assert {:error, %{"_tag" => "PullRequestOperationError", "operation" => "resolveRepository"}} =
             PullRequests.detail(%{@ref | "repository" => "someone/else"})
  end

  test "a host the project is not on is named, with what to do", %{dir: dir} do
    told = fn host, more ->
      ref = Map.merge(%{"host" => host, "repository" => "acme/shop", "number" => 7}, more)
      assert {:error, %{"reason" => "provider-unsupported"} = error} = PullRequests.detail(ref)
      error["message"]
    end

    listed = fn input ->
      {:ok, %{"entries" => [], "errors" => errors}} = PullRequests.list(input)
      Enum.map(errors, & &1["message"])
    end

    project!(dir, "notes", "https://gitlab.com/acme/notes.git")
    notes = %{"projectId" => "notes"}

    said =
      "No Bitbucket repository remote was detected for notes, whose remote is on gitlab.com. " <>
        "Use a project cloned from Bitbucket, or point this one's origin there."

    assert told.("bitbucket.org", notes) == said
    assert listed.(Map.merge(notes, %{"host" => "Bitbucket.org", "state" => "open"})) == [said]

    assert told.("dev.azure.com", %{}) ==
             "No dev.azure.com repository remote was detected for any project on this machine. " <>
               "Add a project cloned from dev.azure.com."

    # Another server of the project's own kind is told apart by its name.
    assert told.("gitlab.acme.test", notes) =~
             "No gitlab.acme.test repository remote was detected for notes, whose remote is on gitlab.com."

    # A host nothing tells the kind of, and a project left out for another reason.
    assert told.("git.example.test", notes) ==
             "Change requests cannot be browsed for this project's host yet."

    assert listed.(Map.merge(notes, %{"host" => "git.example.test", "state" => "open"})) == []

    left_out = %{"host" => "gitlab.com", "projectIds" => ["other"], "state" => "open"}
    assert listed.(Map.merge(notes, left_out)) == []

    # Nor when it is on another host: another connection was asked about it.
    for ids <- [[], ["other"]] do
      left_out = %{"host" => "bitbucket.org", "projectIds" => ids, "state" => "open"}
      assert listed.(Map.merge(notes, left_out)) == []
    end

    assert listed.(%{"host" => "bitbucket.org", "state" => "open"}) == []
  end

  test "a server on a port of its own is told apart in a listing", %{dir: dir} do
    glab = Path.join(dir, "glab")
    File.ln_s!(@fake_gh, glab)
    Application.put_env(:hal_c2, :glab_command, glab)
    on_exit(fn -> Application.delete_env(:hal_c2, :glab_command) end)

    rules!(dir, [
      %{"args" => ["api", "merge_requests"], "stdout" => []},
      %{"args" => ["api", "user"], "stdout" => %{"username" => "ada"}}
    ])

    project!(dir, "notes", "https://gitlab.acme.test:8443/acme/notes.git")
    asked = %{"projectId" => "notes", "state" => "open"}
    list = fn host -> PullRequests.list(Map.put(asked, "host", host)) end

    # By its server, and as `providers` names it.
    for host <- ["gitlab.acme.test:8443", "gitlab.acme.test"] do
      assert {:ok, %{"errors" => [], "providers" => [%{"host" => "gitlab.acme.test"}]}} =
               list.(host)
    end

    said =
      "No gitlab.acme.test:9000 repository remote was detected for notes, whose remote is on " <>
        "gitlab.acme.test:8443. Use a project cloned from gitlab.acme.test:9000, or point this " <>
        "one's origin there."

    # However it is typed, and as one pull request there is refused.
    assert {:ok, %{"providers" => [], "errors" => [%{"message" => ^said}]}} =
             list.(" GitLab.Acme.test:9000")

    ref = %{"host" => "GitLab.Acme.test:9000", "repository" => "acme/notes", "number" => 7}

    assert {:error, %{"message" => ^said}} =
             PullRequests.detail(Map.put(ref, "projectId", "notes"))
  end

  # The pipeline's jobs are read after the merge request, so a push in between makes
  # GraphQL's head pipeline the new head's. Those jobs are not the reported head's.
  test "a GitLab merge request's checks are of the head it was read at", %{dir: dir} do
    glab = Path.join(dir, "glab")
    File.ln_s!(@fake_gh, glab)
    Application.put_env(:hal_c2, :glab_command, glab)
    on_exit(fn -> Application.delete_env(:hal_c2, :glab_command) end)
    project!(dir, "p2", "https://gitlab.com/acme/app.git")
    ref = %{"projectId" => "p2", "repository" => "acme/app", "number" => 3}

    merge_request = %{
      "cmd" => "glab",
      "args" => ["api projects/acme%2Fapp/merge_requests/3"],
      "stdout" => %{
        "iid" => 3,
        "state" => "opened",
        "sha" => "aaa111",
        "web_url" => "https://gitlab.com/acme/app/-/merge_requests/3",
        "head_pipeline" => %{
          "id" => 31,
          "project_id" => 9,
          "sha" => "aaa111",
          "status" => "failed",
          "web_url" => "https://gitlab.com/acme/app/-/pipelines/31"
        }
      }
    }

    head_pipeline = fn sha ->
      job = %{"name" => "unit", "status" => "SUCCESS", "webPath" => "/acme/app/-/jobs/1"}

      stage = %{
        "name" => "test",
        "status" => "success",
        "jobs" => %{"nodes" => [job], "pageInfo" => %{"hasNextPage" => false}}
      }

      pipeline = %{
        "sha" => sha,
        "path" => "/acme/app/-/pipelines/32",
        "stages" => %{"nodes" => [stage], "pageInfo" => %{"hasNextPage" => false}}
      }

      %{
        "cmd" => "glab",
        "args" => ["api graphql", "headPipeline"],
        "stdout" => %{
          "data" => %{"project" => %{"mergeRequest" => %{"headPipeline" => pipeline}}}
        }
      }
    end

    bridges = %{"cmd" => "glab", "args" => ["/pipelines/31/bridges"], "stdout" => []}

    rules!(dir, [merge_request, head_pipeline.("bbb222"), bridges])

    pipeline = %{
      "name" => "Pipeline",
      "status" => "failure",
      "description" => nil,
      "url" => "https://gitlab.com/acme/app/-/pipelines/31"
    }

    assert {:ok, %{"headSha" => "aaa111", "checks" => [^pipeline]}} = PullRequests.detail(ref)
    assert {:ok, %{"checks" => [^pipeline]}} = PullRequests.checks(ref)

    # The same head's pipeline is a check per job.
    rules!(dir, [merge_request, head_pipeline.("aaa111"), bridges])

    assert {:ok, %{"checks" => [%{"name" => "test / unit", "status" => "success"}]}} =
             PullRequests.detail(ref)
  end

  # Upstream #23695: glab picks the host of a command that names none from the checkout's
  # remotes (a `gitlab` remote before `origin`) or the environment, so a merge request
  # found on `origin` was read from another server.
  test "a GitLab merge request is read and merged on the host it was found on", %{dir: dir} do
    glab = Path.join(dir, "glab")
    File.ln_s!(@fake_gh, glab)
    Application.put_env(:hal_c2, :glab_command, glab)
    previous = System.get_env("GITLAB_HOST")
    System.put_env("GITLAB_HOST", "gitlab.com")

    on_exit(fn ->
      Application.delete_env(:hal_c2, :glab_command)

      if previous,
        do: System.put_env("GITLAB_HOST", previous),
        else: System.delete_env("GITLAB_HOST")
    end)

    project!(dir, "shop", "https://gitlab.acme.dev/acme/shop.git")

    {_, 0} =
      System.cmd("git", ~w(remote add gitlab https://gitlab.com/acme/shop.git),
        cd: Path.join(dir, "shop")
      )

    path = "api projects/acme%2Fshop/merge_requests/7"

    read = %{
      "cmd" => "glab",
      "args" => [path],
      "stdout" => %{
        "iid" => 7,
        "state" => "opened",
        "sha" => "aaa111",
        "web_url" => "https://gitlab.acme.dev/acme/shop/-/merge_requests/7",
        "user" => %{"can_merge" => true}
      }
    }

    project = %{
      "cmd" => "glab",
      "args" => ["api projects/acme%2Fshop?license=false"],
      "stdout" => %{"merge_method" => "merge", "squash_option" => "default_off"}
    }

    merged = %{"cmd" => "glab", "args" => [path <> "/merge", "PUT"], "stdout" => %{}}
    rules!(dir, [merged, project, read])
    ref = %{"projectId" => "shop", "repository" => "acme/shop", "number" => 7}
    assert {:ok, %{"number" => 7} = detail} = PullRequests.detail(ref)
    whoever = ~w(ready draft close reopen)
    auto = ~w(enable-auto-merge disable-auto-merge)
    assert detail["viewerPermissions"]["actions"] == ["merge", "update-branch"] ++ auto ++ whoever

    assert detail["mergeCapabilities"] == %{"merge" => true, "squash" => true, "rebase" => false}

    merge = Map.merge(ref, %{"action" => "merge", "mergeMethod" => "squash"})
    assert {:ok, nil} = PullRequests.run_action(merge)
    assert [%{"stdin" => sent}] = calls(dir, path <> "/merge")
    assert JSON.decode!(sent) == %{"sha" => "aaa111", "squash" => true}

    assert [_ | _] = asked = Enum.filter(calls(dir, "api "), &(&1["cmd"] == "glab"))
    assert Enum.all?(asked, &(&1["gitlabHost"] == "gitlab.acme.dev"))

    # What GitLab cannot do here, or not by that method, is not asked of it.
    asked = length(calls(dir, "api "))

    assert {:error, %{"detail" => "This host cannot update a branch by merge."}} =
             PullRequests.run_action(
               Map.merge(ref, %{"action" => "update-branch", "updateMethod" => "merge"})
             )

    assert {:error, %{"detail" => "This host cannot merge with the rebase strategy."}} =
             PullRequests.run_action(%{merge | "mergeMethod" => "rebase"})

    assert length(calls(dir, "api ")) == asked

    # Who may not merge is not offered it, and neither is a merge request that is over.
    for change <- [%{"user" => %{"can_merge" => false}}, %{"state" => "merged"}] do
      rules!(dir, [project, Map.update!(read, "stdout", &Map.merge(&1, change))])
      PullRequests.invalidate(%{})
      assert {:ok, detail} = PullRequests.detail(ref)
      assert %{"actions" => ^whoever, "updateMethods" => []} = detail["viewerPermissions"]
      assert %{"merge" => false, "squash" => false} = detail["mergeCapabilities"]
    end
  end

  test "an operation for an account on a host with no checkout is not run", %{dir: dir} do
    rules!(dir, [])
    ref = Map.merge(@ref, %{"host" => "git.example.test", "action" => "merge"})
    ref = Map.delete(ref, "projectId")

    assert {:error, %{"_tag" => "PullRequestOperationError", "detail" => detail}} =
             PullRequests.run_action(Map.put(ref, "expectedAccountId", "7"))

    assert detail == "The GitHub account could not be verified before starting the operation."

    # One that says no account is only of a host nothing here reads.
    assert {:error, %{"reason" => "provider-unsupported"}} = PullRequests.run_action(ref)
    assert calls(dir, "") == []
  end

  # Legacy GitHubCli (executeRaw env): a routed operation acts with the token its account
  # was verified by, not one the environment sets, and only on that token's host.
  test "a routed GitHub read runs with the verified credential alone", %{dir: dir} do
    previous = System.get_env("GH_TOKEN")
    System.put_env("GH_TOKEN", "gho_ambient")

    on_exit(fn ->
      if previous, do: System.put_env("GH_TOKEN", previous), else: System.delete_env("GH_TOKEN")
    end)

    rules!(dir, [
      %{"args" => ["auth token"], "stdout" => "gho_verified\n"},
      viewer_rule(),
      core_rule("WRITE")
    ])

    ref = Map.merge(@ref, %{"host" => "github.com", "expectedAccountId" => "7"})
    assert {:ok, %{"number" => 5}} = PullRequests.detail(ref)

    # The token is read once with the ambient sign-in; everything after runs pinned.
    assert [%{"args" => ["auth", "token" | _]} | pinned] = calls(dir, "")
    assert Enum.any?(pinned, &match?(["api", "user", "--hostname", "github.com" | _], &1["args"]))
    assert Enum.all?(pinned, &(&1["ghToken"] == "gho_verified"))

    assert {:error, {:failed, message}} =
             HalC2.GitHub.pinned("github.com", "gho_verified", fn ->
               HalC2.GitHub.gh(dir, ~w(api user))
             end)

    assert message == "The GitHub command does not target the verified credential's host."
    assert length(calls(dir, "")) == length(pinned) + 1
  end

  test "detail and checks read the pull request, its permissions and base comparison", %{dir: dir} do
    rules!(dir, [viewer_rule(), core_rule("WRITE")])

    assert {:ok, detail} = PullRequests.detail(@ref)

    assert %{
             "provider" => "github",
             "projectTitle" => "p1",
             "number" => 5,
             "title" => "Widgets",
             "body" => "Adds widgets.",
             "state" => "open",
             "mergeability" => "mergeable",
             "baseComparison" => "behind",
             "behindBy" => 2,
             "autoMergeEnabled" => false,
             "viewer" => "octo",
             "mergeCapabilities" => %{"merge" => true, "squash" => true, "rebase" => false},
             "reviewers" => [%{"login" => "reviewer", "name" => nil, "avatarUrl" => nil}],
             "checks" => [%{"name" => "build", "status" => "success"}],
             "workflowApprovalsRequired" => 0,
             "viewerPermissions" => %{
               "comment" => true,
               "resolve" => true,
               "requestReviewers" => true
             }
           } = detail

    assert "update-branch" in detail["viewerPermissions"]["actions"]
    assert "merge" in detail["viewerPermissions"]["actions"]
    assert detail["capabilities"]["viewedFiles"] == "host"

    assert {:ok, %{"state" => "open", "checks" => [%{"name" => "build"}]}} =
             PullRequests.checks(@ref)

    [query] =
      calls(dir, "graphql")
      |> Enum.filter(&String.contains?(&1["stdin"], "viewerCanUpdateBranch"))
      |> Enum.take(1)

    assert JSON.decode!(query["stdin"])["variables"] == %{
             "owner" => "acme",
             "name" => "widgets",
             "number" => 5,
             "headRef" => "refs/pull/5/head"
           }
  end

  test "a comment travels over stdin and tells readers to refresh", %{dir: dir} do
    rules!(dir, [%{"args" => ["pr comment 5", "--repo github.com/acme/widgets", "--body-file -"]}])

    {:ok, revision} = HalC2.PullRequests.Refreshes.subscribe(self())
    next = revision + 1

    assert {:ok, nil} = PullRequests.comment(Map.put(@ref, "body", "  looks *good*\n"))
    assert [%{"stdin" => "  looks *good*\n", "args" => args}] = calls(dir, "pr comment")
    refute Enum.any?(args, &String.contains?(&1, "looks"))
    assert_receive {:hal_c2_pull_request_refreshes, _, ^next}

    assert {:error,
            %{"_tag" => "PullRequestOperationError", "detail" => "A comment cannot be empty."}} =
             PullRequests.comment(Map.put(@ref, "body", "   "))
  end

  test "a merge runs only for someone who may merge", %{dir: dir} do
    rules!(dir, [permissions_rule("WRITE"), %{"args" => ["pr merge 5", "--squash"]}])

    assert {:ok, nil} =
             PullRequests.run_action(
               Map.merge(@ref, %{"action" => "merge", "mergeMethod" => "squash"})
             )

    assert [%{"args" => ["pr", "merge", "5", "--repo", "github.com/acme/widgets", "--squash"]}] =
             calls(dir, "pr merge")

    rules!(dir, [permissions_rule("READ")])

    assert {:error,
            %{
              "_tag" => "PullRequestOperationError",
              "detail" => "You need write access on this repository to merge."
            }} =
             PullRequests.run_action(Map.put(@ref, "action", "merge"))

    assert {:error,
            %{"detail" => "This stack action is not supported or has no expected head revision."}} =
             PullRequests.run_action(Map.merge(@ref, %{"action" => "merge", "stackNumber" => 3}))
  end

  test "a review without a verdict is refused before it reaches the host", %{dir: dir} do
    rules!(dir, [])

    for verdict <- [nil, "merge"] do
      assert {:error,
              %{"detail" => "A review needs a verdict: approve, request changes or comment."}} =
               PullRequests.submit_review(Map.merge(@ref, %{"verdict" => verdict, "body" => "x"}))
    end

    assert calls(dir, "") == []
  end

  # gh prints only "gh: Unprocessable Entity (HTTP 422)" when GitHub's answer has both a
  # message and an `errors` list; the reason is in the body, on stdout.
  defp refused_review(errors, message \\ "Unprocessable Entity"),
    do: [
      permissions_rule("WRITE"),
      %{
        "args" => ["--method POST", "pulls/5/reviews"],
        "head" => %{"status" => "HTTP/2.0 422 Unprocessable Entity"}
      },
      %{
        "args" => ["--method POST", "pulls/5/reviews"],
        "exit" => 1,
        "stderr" => "gh: Unprocessable Entity (HTTP 422)\n",
        "stdout" => %{
          "message" => message,
          "errors" => errors,
          "documentation_url" => "https://docs.github.com/rest/pulls/reviews",
          "status" => "422"
        }
      }
    ]

  test "a call GitHub refuses says GitHub's reason, not only its status", %{dir: dir} do
    rules!(dir, refused_review(["Can not approve your own pull request"]))

    assert {:error,
            %{
              "message" =>
                "Pull request operation submitReview failed: Unprocessable Entity: " <>
                  "Can not approve your own pull request (HTTP 422)"
            }} =
             PullRequests.submit_review(Map.merge(@ref, %{"verdict" => "approve", "body" => "x"}))

    rules!(
      dir,
      refused_review([%{"resource" => "PullRequestReview", "message" => "Line is gone"}])
    )

    assert {:error, %{"detail" => "Unprocessable Entity: Line is gone (HTTP 422)"}} =
             PullRequests.submit_review(Map.merge(@ref, %{"verdict" => "comment", "body" => "x"}))

    rules!(
      dir,
      refused_review([%{"resource" => "Label", "field" => "name", "code" => "invalid"}])
    )

    assert {:error, %{"detail" => "Unprocessable Entity: Label name invalid (HTTP 422)"}} =
             PullRequests.submit_review(Map.merge(@ref, %{"verdict" => "comment", "body" => "x"}))

    # A long message and a long reason are each cut to 200 characters.
    rules!(dir, refused_review([String.duplicate("r", 500)], String.duplicate("m", 500)))
    clipped = fn char -> String.duplicate(char, 199) <> "…" end

    assert {:error, %{"detail" => detail}} =
             PullRequests.submit_review(Map.merge(@ref, %{"verdict" => "comment", "body" => "x"}))

    assert detail == "#{clipped.("m")}: #{clipped.("r")} (HTTP 422)"
  end

  test "a review GitHub refuses for a draft left on GitHub says to finish that draft",
       %{dir: dir} do
    rules!(dir, refused_review(["User can only have one pending review per pull request"]))

    assert {:error, %{"detail" => detail}} =
             PullRequests.submit_review(Map.merge(@ref, %{"verdict" => "comment", "body" => "x"}))

    assert detail ==
             "This account has an unsubmitted draft review on this pull request on GitHub. " <>
               "Submit or discard it there, then publish again."

    # The draft is the user's: nothing else is sent to GitHub to clear it.
    assert [_] = calls(dir, "reviews")
  end

  test "expanding reads only the two sides of one changed file", %{dir: dir} do
    base = String.duplicate("a", 40)
    head = String.duplicate("b", 40)

    rules!(dir, [
      %{"args" => ["repos/acme/widgets/pulls/5", "--jq"], "stdout" => "#{base}\t#{head}\n"},
      %{
        "args" => ["pulls/5/files?per_page=100&page=1"],
        "stdout" => [
          %{
            "filename" => "src/basket.ts",
            "previous_filename" => "src/cart.ts",
            "status" => "renamed"
          }
        ]
      },
      %{"args" => ["contents/src/cart.ts?ref=#{base}"], "stdout" => "old\n"},
      %{"args" => ["contents/src/basket.ts?ref=#{head}"], "stdout" => "new\n"},
      %{"args" => ["contents/config/secrets.yml"], "stdout" => "token: hunter2\n"}
    ])

    expand = fn old, new ->
      PullRequests.diff_file_contents(
        Map.merge(@ref, %{"changeType" => "rename-changed", "oldPath" => old, "newPath" => new})
      )
    end

    assert {:ok, %{"oldContents" => "old\n", "newContents" => "new\n"}} =
             expand.("src/cart.ts", "src/basket.ts")

    # Either side naming a changed file is not enough: the other is not read.
    for {old, new} <- [
          {"config/secrets.yml", "src/basket.ts"},
          {"src/cart.ts", "config/secrets.yml"},
          {"src/basket.ts", "src/basket.ts"}
        ] do
      assert {:error, %{"detail" => "The file was not found."}} = expand.(old, new)
    end

    assert calls(dir, "contents/config/secrets.yml") == []
  end

  test "merging a stack layer merges the open layers below it, once GitHub's stack matches",
       %{dir: dir} do
    layer = fn number, sha ->
      %{"number" => number, "state" => "open", "head" => %{"ref" => "l#{number}", "sha" => sha}}
    end

    stack = %{"number" => 3, "pull_requests" => [layer.(4, "aaa"), layer.(5, "bbb")]}

    rules!(dir, [
      permissions_rule("WRITE"),
      %{"args" => ["repos/acme/widgets/stacks?pull_request=5"], "stdout" => [stack]},
      %{"args" => ["merge-async/job-1"], "stdout" => %{"status" => "merged", "details" => %{}}},
      %{
        "args" => ["--method PUT", "repos/acme/widgets/pulls/5/merge-async"],
        "stdin" => ["\"sha\":\"bbb\""],
        "stdout" => %{"status" => "pending", "details" => %{"uuid" => "job-1"}}
      }
    ])

    Application.put_env(:hal_c2, :stack_merge_clock, fn asked -> if asked == :now, do: 0 end)
    on_exit(fn -> Application.delete_env(:hal_c2, :stack_merge_clock) end)
    heads = [%{"number" => 4, "headSha" => "aaa"}, %{"number" => 5, "headSha" => "bbb"}]
    input = %{"action" => "merge", "stackNumber" => 3, "expectedStackHeads" => heads}

    assert {:ok, nil} = PullRequests.run_action(Map.merge(@ref, input))
    assert [_] = calls(dir, "merge-async/job-1")

    # A layer that moved since the client looked stops it before anything is sent.
    File.write!(Path.join(dir, "gh.log"), "")

    stale =
      Map.put(input, "expectedStackHeads", [hd(heads), %{"number" => 5, "headSha" => "old"}])

    assert {:error, %{"detail" => "The stack changed. Refresh it before trying again."}} =
             PullRequests.run_action(Map.merge(@ref, stale))

    assert calls(dir, "merge-async") == []
  end

  describe "approving a fork's workflows" do
    @seen String.duplicate("a", 40)
    @pushed String.duplicate("b", 40)

    test "approves every waiting run of the commit the user saw", %{dir: dir} do
      rules!(dir, fork_rules([11, 12]))
      assert {:ok, nil} = approve(@seen)
      assert approved(dir) == [11, 12]
      # Without a commit from the client, the head when the request arrives stands in.
      assert {:ok, nil} = approve(nil)
      assert approved(dir) == [11, 12, 11, 12]
    end

    test "approves nothing when the head moved before the request arrived", %{dir: dir} do
      rules!(dir, fork_rules([11], @pushed))

      assert approval_refusal(@seen) ==
               "The head revision of #5 changed before its workflows could be approved."

      # Nor is it called done when the new commit has nothing waiting.
      rules!(dir, fork_rules([], @pushed))
      assert approval_refusal(@seen) =~ "changed before its workflows could be approved"
      assert approved(dir) == []
    end

    # The push lands after the runs were listed for the commit seen, before any approval.
    test "approves nothing when the head moves between the read and the approval", %{dir: dir} do
      [runs | rules] = fork_rules([11, 12])
      rules!(dir, [Map.put(runs, "run", push()) | rules])

      assert approval_refusal(@seen) =~ "changed before its workflows could be approved"
      assert approved(dir) == []
      assert [_] = calls(dir, "run list")
    end

    test "stops at the run a push came before", %{dir: dir} do
      first = %{
        "args" => ["--method POST", "actions/runs/11/approve"],
        "run" => push(),
        "stdout" => ""
      }

      rules!(dir, [first | fork_rules([11, 12])])
      assert approval_refusal(@seen) =~ "changed before its workflows could be approved"
      assert approved(dir) == [11]
    end

    test "says why a head that cannot be told apart is not approved", %{dir: dir} do
      head = fork_head(5)
      many = for n <- 1..1001, do: %{head | "number" => n, "headRefOid" => "#{n}"}
      list = &%{"args" => ["pr list"], "stdout" => &1}
      gone = %{fork_view(@seen) | "headRepositoryOwner" => nil}

      for {rule, said} <- [
            {list.(many), "GitHub returned more than 1000 pull requests for this head branch."},
            {list.([head, %{head | "number" => 6}]),
             "The head revision matched 2 pull requests instead of uniquely matching #5."},
            {list.([]),
             "The head revision matched 0 pull requests instead of uniquely matching #5."},
            {%{
               "args" => ["run list"],
               "stdout" => for(id <- 1..1001, do: %{"databaseId" => id})
             }, "GitHub returned more than 1000 workflow runs awaiting approval."},
            {%{"args" => ["pr view 5"], "stdout" => gone},
             "GitHub did not report a complete head revision for #5."}
          ] do
        rules!(dir, [rule | fork_rules([11])])
        assert approval_refusal(@seen) == said
      end

      assert approved(dir) == []
    end

    test "asks nothing of a pull request from the repository itself", %{dir: dir} do
      own = %{fork_view(@seen) | "isCrossRepository" => false}
      rules!(dir, [%{"args" => ["pr view 5"], "stdout" => own} | fork_rules([11])])
      assert {:ok, nil} = approve(@seen)
      assert approved(dir) == []
    end
  end

  # Upstream #25947: the comparison fails beside the rest of the answer.
  test "a pull request without its head ref opens, its base comparison unknown", %{dir: dir} do
    pull = ["data", "repository", "pullRequest"]
    gone = put_in(core_rule("WRITE")["stdout"], pull ++ ["baseRef"], %{"compare" => nil})

    answer = fn path, type ->
      errors = [%{"type" => type, "path" => path, "message" => "Could not resolve to a Ref"}]
      rule = Map.put(core_rule("WRITE"), "stdout", Map.put(gone, "errors", errors))
      rules!(dir, [viewer_rule(), Map.put(rule, "exit", 1)])
      {:ok, nil} = PullRequests.invalidate(%{})
      PullRequests.detail(@ref)
    end

    assert {:ok, detail} = answer.(~w(repository pullRequest baseRef compare), "NOT_FOUND")
    assert detail["baseComparison"] == "unknown"
    assert "merge" in detail["viewerPermissions"]["actions"]
    assert "update-branch" in detail["viewerPermissions"]["actions"]

    # A pull request that is itself not found still is not.
    assert {:error, _} = answer.(~w(repository pullRequest), "NOT_FOUND")
    assert {:error, _} = answer.(~w(repository pullRequest baseRef compare), "FORBIDDEN")
  end

  # Upstream #30857.
  test "references are searched by number and title in one read", %{dir: dir} do
    item = &%{"__typename" => &1, "number" => &2, "title" => &3, "state" => &4}

    suggested = fn query, data, extra ->
      answer = Map.merge(%{"stdout" => Map.merge(%{"data" => data}, extra)}, %{"exit" => 0})
      answer = if extra == %{}, do: answer, else: Map.put(answer, "exit", 1)
      rules!(dir, [Map.merge(%{"args" => ["api graphql"]}, answer)])

      with {:ok, %{"candidates" => found}} <-
             PullRequests.reference_candidates(Map.put(@ref, "query", query)) do
        sent = dir |> calls("api graphql") |> List.last() |> Map.fetch!("stdin") |> JSON.decode!()
        {for(c <- found, do: {c["reference"], c["kind"], c["state"]}), sent["variables"]}
      end
    end

    recent = %{
      "nodes" => [
        item.("PullRequest", 120, "Tax fix", "MERGED"),
        item.("Issue", 5, "Fix 12 regressions", "OPEN")
      ]
    }

    titled = %{"nodes" => [item.("Issue", 5, "Fix 12 regressions", "OPEN")]}

    # A number the repository has not given yet leaves the rest of the answer standing.
    missing = [%{"type" => "NOT_FOUND", "path" => ["repository", "issueOrPullRequest"]}]

    data = %{
      "repository" => %{"issueOrPullRequest" => nil},
      "recent" => recent,
      "titled" => titled
    }

    assert {[{"#120", "change-request", "merged"}, {"#5", "issue", "open"}], sent} =
             suggested.("12", data, %{"errors" => missing})

    assert %{"number" => 12, "exact" => true, "typed" => true} = sent

    # A repository that is itself missing is an error.
    assert {:error, _} =
             suggested.("12", %{"repository" => nil}, %{
               "errors" => [%{"type" => "NOT_FOUND", "path" => ["repository"]}]
             })

    # Words match titles alone, and cannot add to the search.
    assert {[{"#5", _, _}], sent} =
             suggested.("fix\" repo:other/one \\", %{"recent" => recent, "titled" => titled}, %{})

    assert %{"exact" => false, "titled" => search} = sent
    assert length(String.split(search, ~s("))) == 3
    refute String.contains?(search, "\\")

    # Nothing typed yet: what was updated last.
    assert {[{"#120", _, _}, {"#5", _, _}], %{"exact" => false, "typed" => false}} =
             suggested.("", %{"recent" => recent}, %{})
  end

  # Upstream #33134: `gh pr view` lists hidden reviews without saying they are.
  test "a hidden review does not decide a summary's verdict", %{dir: dir} do
    view = fn decision ->
      %{
        "args" => ["pr view 5"],
        "stdout" =>
          pr(5, "2026-01-02T00:00:00Z", %{
            "reviewDecision" => decision,
            "latestReviews" => [
              %{"state" => "CHANGES_REQUESTED", "author" => %{"login" => "spam"}}
            ]
          })
      }
    end

    latest = fn nodes ->
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestLatestReviews"],
        "stdout" => %{
          "data" => %{
            "repository" => %{"pullRequest" => %{"latestReviews" => %{"nodes" => nodes}}}
          }
        }
      }
    end

    decision = fn rules ->
      rules!(dir, [viewer_rule() | rules])
      {:ok, nil} = PullRequests.invalidate(%{})
      assert {:ok, summary} = PullRequests.summary(@ref)
      summary["reviewDecision"]
    end

    hidden = %{"isMinimized" => true, "state" => "CHANGES_REQUESTED"}
    shown = %{hidden | "isMinimized" => false}

    assert decision.([view.(""), latest.([hidden])]) == nil
    assert decision.([view.(""), latest.([hidden, shown])]) == "changes-requested"
    # Unread, the reviews stand as listed.
    assert decision.([view.("")]) == "changes-requested"

    # A decision of GitHub's own costs no second read.
    before = length(calls(dir, "api graphql"))
    assert decision.([view.("CHANGES_REQUESTED"), latest.([hidden])]) == "changes-requested"
    assert length(calls(dir, "api graphql")) == before
  end

  test "a permission GitHub does not report is not write access, and is said to be missing",
       %{dir: dir} do
    rules!(dir, [permissions_rule(nil), core_rule(nil), viewer_rule()])

    assert {:ok, %{"viewerPermissions" => viewer}} = PullRequests.detail(@ref)
    assert viewer["notice"] =~ "GitHub did not report which access you have"
    refute "merge" in viewer["actions"]
    refute viewer["labels"]
    refute viewer["requestReviewers"]

    for reply <- [
          PullRequests.run_action(Map.put(@ref, "action", "merge")),
          PullRequests.set_labels(Map.merge(@ref, %{"labels" => ["bug"], "applied" => true}))
        ] do
      assert {:error, %{"detail" => detail}} = reply
      assert detail =~ "GitHub did not report which access you have"
    end

    assert calls(dir, "pr merge") == []
    assert calls(dir, "issues/5/labels") == []

    # A permission it does report needs no such word.
    rules!(dir, [permissions_rule("READ"), core_rule("READ"), viewer_rule()])
    {:ok, nil} = PullRequests.invalidate(%{})
    assert {:ok, %{"viewerPermissions" => viewer}} = PullRequests.detail(@ref)
    refute Map.has_key?(viewer, "notice")
  end

  test "an app's token, which GitHub reports no permission to, may try what takes write access",
       %{dir: dir} do
    app = %{"args" => ["auth token"], "stdout" => "ghs_123_eyJhbGciOi"}
    rules!(dir, [app, permissions_rule(nil), core_rule(nil), %{"args" => ["pr merge 5"]}])

    assert {:ok, %{"viewerPermissions" => viewer}} = PullRequests.detail(@ref)
    assert "merge" in viewer["actions"]
    assert viewer["labels"]
    refute Map.has_key?(viewer, "notice")
    assert {:ok, nil} = PullRequests.run_action(Map.put(@ref, "action", "merge"))
    assert [_] = calls(dir, "pr merge 5")

    # Someone's own token says nothing of the kind.
    rules!(dir, [%{app | "stdout" => "ghp_abc"}, permissions_rule(nil)])
    assert {:error, _} = PullRequests.run_action(Map.put(@ref, "action", "merge"))
    assert [_] = calls(dir, "pr merge 5")
  end

  test "an app rebases a stack only where each branch is its installation's owner's or open to edits",
       %{dir: dir} do
    layer = %{"number" => 5, "state" => "open", "head" => %{"ref" => "l5", "sha" => "aaa"}}

    input = %{
      "action" => "update-branch",
      "updateMethod" => "rebase",
      "stackNumber" => 3,
      "expectedStackHeads" => [%{"number" => 5, "headSha" => "aaa"}]
    }

    rebase = fn token, owner, maintainer? ->
      File.write!(Path.join(dir, "gh.log"), "")

      rules!(dir, [
        %{"args" => ["auth token"], "stdout" => token},
        permissions_rule(nil),
        core_rule(nil),
        %{
          "args" => ["stacks?pull_request=5"],
          "stdout" => [%{"number" => 3, "pull_requests" => [layer]}]
        },
        %{
          "args" => ["api graphql"],
          "stdin" => ["maintainerCanModify"],
          "stdout" => %{
            "data" => %{
              "repository" => %{
                "pr5" => %{
                  "headRepository" => %{
                    "viewerPermission" => nil,
                    "owner" => %{"login" => owner}
                  },
                  "maintainerCanModify" => maintainer?
                }
              }
            }
          }
        },
        %{
          "args" => ["api graphql"],
          "stdin" => ["processed"],
          "stdout" => %{
            "data" => %{
              "processed" => [],
              "repository" => %{
                "pullRequest" => %{
                  "id" => "PR_5",
                  "headRefOid" => "aaa",
                  "baseRef" => %{"compare" => %{"behindBy" => 1}}
                }
              }
            }
          }
        },
        %{
          "args" => ["api graphql"],
          "stdin" => ["updatePullRequestBranch"],
          "stdout" => %{
            "data" => %{
              "updatePullRequestBranch" => %{"pullRequest" => %{"headRefOid" => "bbb"}}
            }
          }
        }
      ])

      reply = PullRequests.run_action(Map.merge(@ref, input))
      sent = for c <- calls(dir, "graphql"), c["stdin"] =~ "updatePullRequestBranch", do: c
      {with({:error, %{"detail" => detail}} <- reply, do: detail), length(sent)}
    end

    assert rebase.("ghs_abc", "Acme", false) == {{:ok, nil}, 1}
    assert {refusal, 0} = rebase.("ghs_abc", "forker", false)
    assert is_binary(refusal)
    assert {refusal, 0} = rebase.("ghp_abc", "acme", false)
    assert is_binary(refusal)
    # A fork's author may let the base repository's maintainers edit the branch.
    assert rebase.("ghs_abc", "forker", true) == {{:ok, nil}, 1}
  end

  test "labels come off by id in a body, whatever they are called, and the rest stay",
       %{dir: dir} do
    worn =
      for {id, name} <- [
            {"L1", "Bug"},
            {"L2", "."},
            {"L3", "a/b%2F"},
            {"L4", "-X"},
            {"L5", "keep"}
          ],
          do: %{"id" => id, "name" => name}

    rules!(dir, [
      permissions_rule("TRIAGE"),
      %{
        "args" => ["api graphql"],
        "stdin" => ["labels(first:"],
        "stdout" => %{
          "data" => %{
            "repository" => %{"pullRequest" => %{"id" => "PR_5", "labels" => %{"nodes" => worn}}}
          }
        }
      },
      %{
        "args" => ["api graphql"],
        "stdin" => ["removeLabelsFromLabelable"],
        "stdout" => %{"data" => %{"removeLabelsFromLabelable" => %{"clientMutationId" => nil}}}
      },
      %{"args" => ["--method POST", "issues/5/labels"], "stdout" => []}
    ])

    set = &PullRequests.set_labels(Map.merge(@ref, %{"labels" => &1, "applied" => &2}))
    taken = fn -> for c <- calls(dir, "graphql"), c["stdin"] =~ "removeLabels", do: c end

    assert {:ok, nil} = set.(["bug", ".", "a/b%2F", "-X", "gone"], false)
    assert [call] = taken.()

    assert JSON.decode!(call["stdin"])["variables"] ==
             %{"labelableId" => "PR_5", "labelIds" => ["L1", "L2", "L3", "L4"]}

    # One somebody else already took off is nothing to do.
    assert {:ok, nil} = set.(["gone"], false)
    assert [_] = taken.()

    # Adding never replaces the list, and carries the names in the body.
    assert {:ok, nil} = set.(["-X", "../a"], true)
    assert [added] = calls(dir, "issues/5/labels")
    assert JSON.decode!(added["stdin"]) == %{"labels" => ["-X", "../a"]}
    refute Enum.any?(added["args"], &(&1 =~ "-X" or &1 =~ ".."))
  end

  test "a label past those that can be read is never said to be off", %{dir: dir} do
    rules!(dir, [
      permissions_rule("TRIAGE"),
      %{
        "args" => ["api graphql"],
        "stdin" => ["labels(first:"],
        "stdout" => %{
          "data" => %{
            "repository" => %{
              "pullRequest" => %{
                "id" => "PR_5",
                "labels" => %{
                  "pageInfo" => %{"hasNextPage" => true},
                  "nodes" => [%{"id" => "L1", "name" => "bug"}]
                }
              }
            }
          }
        }
      },
      %{
        "args" => ["api graphql"],
        "stdin" => ["removeLabelsFromLabelable"],
        "stdout" => %{"data" => %{"removeLabelsFromLabelable" => %{"clientMutationId" => nil}}}
      }
    ])

    off = &PullRequests.set_labels(Map.merge(@ref, %{"labels" => &1, "applied" => false}))
    taken = fn -> for c <- calls(dir, "graphql"), c["stdin"] =~ "removeLabels", do: c end

    assert {:error, %{"detail" => detail}} = off.(["bug", "far-down"])
    assert detail =~ "more labels than can be read"
    assert taken.() == []

    assert {:ok, nil} = off.(["bug"])
    assert [_] = taken.()
  end

  test "a reviewer search is GitHub's own, and people already asked are narrowed with it",
       %{dir: dir} do
    person = &%{"login" => &1, "name" => &2, "avatarUrl" => nil}

    rules!(dir, [
      permissions_rule("WRITE"),
      %{
        "args" => ["api graphql"],
        "stdin" => ["assignableUsers"],
        "stdout" => %{
          "data" => %{
            "repository" => %{
              "assignableUsers" => %{
                "pageInfo" => %{"hasNextPage" => false},
                "nodes" => [person.("zed", "Zed"), person.("someone", "Zed Too")]
              },
              "pullRequest" => %{
                "author" => %{"login" => "someone"},
                "reviewRequests" => %{
                  "nodes" => [
                    %{"requestedReviewer" => person.("hubot", "Hub")},
                    %{"requestedReviewer" => person.("mz", "ZED Major")}
                  ]
                }
              }
            }
          }
        }
      }
    ])

    asked = fn ->
      dir |> calls("graphql") |> List.last() |> then(&JSON.decode!(&1["stdin"])["variables"])
    end

    logins = fn {:ok, list} -> for c <- list["candidates"], do: {c["id"], c["isRequested"]} end

    assert logins.(PullRequests.reviewer_candidates(Map.put(@ref, "query", " zed "))) ==
             [{"mz", true}, {"zed", false}]

    assert asked.()["query"] == "zed"

    # Nothing typed is no search at all.
    assert {"hubot", true} in logins.(
             PullRequests.reviewer_candidates(Map.put(@ref, "query", " "))
           )

    refute Map.has_key?(asked.(), "query")
  end

  test "what a host does not have is refused without asking it", %{dir: dir} do
    rules!(dir, [])

    for {id, remote, repository, action} <- [
          {"bb", "https://bitbucket.org/acme/widgets.git", "acme/widgets", "reopen"},
          {"bb-2", "https://bitbucket.org/acme/widgets.git", "acme/widgets", "delete-branch"},
          {"az", "https://dev.azure.com/acme/shop/_git/widgets", "acme/shop/_git/widgets",
           "delete-branch"},
          {"gl", "https://gitlab.com/acme/widgets.git", "acme/widgets", "revert"}
        ] do
      project!(dir, id, remote)
      ref = %{@ref | "projectId" => id, "repository" => repository}

      assert {:error, %{"_tag" => "PullRequestOperationError", "detail" => said}} =
               PullRequests.run_action(Map.put(ref, "action", action))

      assert said == "This host cannot #{action} a change request."
    end

    bitbucket = %{@ref | "projectId" => "bb"}
    no_labels = "This host cannot change the labels on a change request."

    assert {:error, %{"detail" => ^no_labels}} = PullRequests.label_candidates(bitbucket)

    assert {:error, %{"detail" => ^no_labels}} =
             PullRequests.set_labels(
               Map.merge(bitbucket, %{"labels" => ["x"], "applied" => true})
             )
  end

  test "activity joins the conversation with its threads, reactions and dismissals", %{dir: dir} do
    at = &"2026-01-0#{&1}T00:00:00Z"

    rules!(dir, [
      %{
        "args" => ["pr view 5", "author,comments,reviews,commits"],
        "stdout" => %{
          "author" => %{"login" => "someone"},
          "comments" => [
            %{
              "id" => "IC_1",
              "author" => %{"login" => "x"},
              "body" => "hi",
              "createdAt" => at.(3)
            }
          ],
          "reviews" => [
            %{
              "id" => "R_1",
              "author" => %{"login" => "rev"},
              "body" => "<!-- bot -->",
              "state" => "DISMISSED",
              "submittedAt" => at.(2)
            },
            %{
              "id" => "R_2",
              "author" => %{"login" => "rev"},
              "body" => "",
              "state" => "COMMENTED",
              "submittedAt" => at.(2)
            }
          ],
          "commits" => []
        }
      },
      %{
        "args" => ["api graphql"],
        "stdin" => ["reviewThreads"],
        "stdout" => %{
          "data" => %{
            "viewer" => %{"login" => "octo"},
            "repository" => %{
              "pullRequest" => %{
                "reviewThreads" => %{
                  "pageInfo" => %{"hasNextPage" => false},
                  "nodes" => [
                    %{
                      "id" => "T1",
                      "path" => "a.ex",
                      "line" => 3,
                      "diffSide" => "RIGHT",
                      "comments" => %{
                        "totalCount" => 12,
                        "pageInfo" => %{"hasNextPage" => true, "endCursor" => "C"},
                        "nodes" => [
                          %{
                            "id" => "RC1",
                            "author" => %{"login" => "rev", "avatarUrl" => "https://av/rev"},
                            "body" => "nit",
                            "createdAt" => at.(4),
                            "reactionGroups" => [
                              %{
                                "content" => "THUMBS_UP",
                                "viewerHasReacted" => true,
                                "reactors" => %{
                                  "totalCount" => 2,
                                  "nodes" => [%{"login" => "octo"}, %{"login" => "x"}]
                                }
                              }
                            ]
                          }
                        ]
                      }
                    }
                  ]
                },
                "author" => %{"login" => "someone", "avatarUrl" => "https://av/someone"},
                "reactionGroups" => [],
                "comments" => %{
                  "nodes" => [
                    %{
                      "id" => "IC_1",
                      "reactionGroups" => [
                        %{
                          "content" => "HEART",
                          "reactors" => %{"totalCount" => 1, "nodes" => [%{"login" => "x"}]}
                        }
                      ]
                    }
                  ]
                },
                "reviews" => %{"nodes" => []},
                "reviewRequests" => %{"nodes" => []},
                "latestReviews" => %{
                  "nodes" => [
                    %{
                      "state" => "APPROVED",
                      "author" => %{"login" => "rev", "avatarUrl" => "https://av/rev"}
                    }
                  ]
                },
                "reviewDismissals" => %{
                  "nodes" => [%{"dismissalMessage" => "stale", "review" => %{"id" => "R_1"}}]
                },
                "commits" => %{
                  "nodes" => [
                    %{
                      "commit" => %{
                        "oid" => "c1",
                        "messageHeadline" => "Add widgets",
                        "committedDate" => at.(1),
                        "additions" => 3,
                        "deletions" => 1,
                        "parents" => %{"totalCount" => 1},
                        "authors" => %{
                          "nodes" => [%{"name" => "S", "user" => %{"login" => "someone"}}]
                        }
                      }
                    }
                  ]
                }
              }
            }
          }
        }
      }
    ])

    assert {:ok, activity} = PullRequests.activity(@ref)
    assert activity["author"]["avatarUrl"] == "https://av/someone"
    assert [%{"login" => "rev"}] = activity["reviewers"]

    assert [
             %{"id" => "R_1", "kind" => "review", "body" => "stale"},
             %{
               "id" => "IC_1",
               "kind" => "issue-comment",
               "reactions" => [%{"content" => "heart", "count" => 1}]
             },
             %{
               "id" => "RC1",
               "kind" => "review-comment",
               "path" => "a.ex",
               "reactions" => [
                 %{
                   "content" => "thumbs-up",
                   "count" => 2,
                   "actors" => ["x"],
                   "viewerHasReacted" => true
                 }
               ]
             }
           ] = activity["comments"]

    assert activity["commentCount"] == 14
    assert activity["commentsTruncated"]

    assert [%{"id" => "T1", "line" => 3, "side" => "right", "nextCommentsCursor" => "C"}] =
             activity["reviewThreads"]

    assert [
             %{
               "oid" => "c1",
               "additions" => 3,
               "deletions" => 1,
               "authors" => [%{"login" => "someone", "avatarUrl" => "https://av/someone"}]
             }
           ] = activity["commits"]
  end

  test "a reaction is written only to a remark on the pull request it names", %{dir: dir} do
    subject = fn owner ->
      %{
        "args" => ["api graphql"],
        "stdin" => ["IssueComment"],
        "stdout" => %{
          "data" => %{
            "repository" => %{"pullRequest" => %{"id" => "PR_5"}},
            "node" => %{"id" => "IC_1", "pullRequest" => %{"id" => owner}}
          }
        }
      }
    end

    reaction = %{
      "args" => ["api graphql"],
      "stdin" => ["addReaction", "THUMBS_UP"],
      "stdout" => %{"data" => %{}}
    }

    input = Map.merge(@ref, %{"subjectId" => "IC_1", "content" => "thumbs-up", "reacted" => true})

    rules!(dir, [subject.("PR_9"), reaction])
    assert {:error, %{"_tag" => "PullRequestOperationError"}} = PullRequests.set_reaction(input)
    assert [_] = calls(dir, "graphql")

    rules!(dir, [subject.("PR_5"), reaction])
    assert {:ok, nil} = PullRequests.set_reaction(input)
  end

  test "a repository's open pull requests are read a page at a time", %{dir: dir} do
    pulls =
      for n <- 1..120,
          do: %{
            "number" => n,
            "url" => "https://github.com/acme/widgets/pull/#{n}",
            "state" => "OPEN",
            "headRefName" => "fix/#{n}",
            "headRefOid" => "sha#{n}"
          }

    rules!(dir, [%{"repository" => "acme/widgets", "pulls" => pulls}])

    assert {:ok, %{pulls: read, complete: true}} =
             GitHub.open_pull_requests(dir, "github.com", "acme/widgets")

    assert length(read) == 120

    assert %{"number" => 7, "state" => "open", "headRef" => "fix/7", "headSha" => "sha7"} =
             Enum.at(read, 6)
  end

  test "a pull request opens in a worktree of its own, which is reused", %{dir: dir} do
    origin = Path.join(dir, "origin")
    File.mkdir_p!(origin)
    git!(origin, ~w(init -q -b main))
    File.write!(Path.join(origin, "a.txt"), "a\n")
    git!(origin, ~w(add a.txt))
    git!(origin, ~w(-c user.name=t -c user.email=t@t commit -q -m init))
    git!(origin, ~w(checkout -q -b feature))
    File.write!(Path.join(origin, "feature.txt"), "f\n")
    git!(origin, ~w(add feature.txt))
    git!(origin, ~w(-c user.name=t -c user.email=t@t commit -q -m feature))
    git!(origin, ~w(update-ref refs/pull/5/head HEAD))
    git!(origin, ~w(checkout -q main))
    work = Path.join(dir, "work")
    git!(dir, ["clone", "-q", origin, work])

    rules!(dir, [
      %{
        "args" => ["pr view 5"],
        "stdout" => %{
          "number" => 5,
          "title" => "Feature",
          "url" => "https://github.com/acme/widgets/pull/5",
          "baseRefName" => "main",
          "headRefName" => "feature",
          "state" => "OPEN",
          "isCrossRepository" => false
        }
      }
    ])

    assert {:ok,
            %{"pullRequest" => %{"number" => 5, "headBranch" => "feature", "state" => "open"}}} =
             PullRequests.Checkout.resolve(%{"cwd" => work, "reference" => "#5"})

    input = %{"cwd" => work, "reference" => "5", "mode" => "worktree"}

    assert {:ok, %{"branch" => "feature", "worktreePath" => path, "isOnPullRequestHead" => true}} =
             PullRequests.Checkout.prepare(input)

    assert File.read!(Path.join(path, "feature.txt")) == "f\n"
    assert git!(path, ~w(rev-parse --abbrev-ref @{upstream})) == "origin/feature\n"

    assert {:ok, %{"worktreePath" => ^path, "isOnPullRequestHead" => true}} =
             PullRequests.Checkout.prepare(input)
  end

  describe "remembered reads" do
    setup do
      start_supervised!(HalC2.PullRequests.Reads)
      :ok = clock(0)
      on_exit(fn -> Application.delete_env(:hal_c2, :pull_requests_clock) end)
    end

    test "opening a pull request again asks GitHub nothing until its allowance is over",
         %{dir: dir} do
      rules!(dir, [viewer_rule(), detail_rule("Widgets")])
      assert {:ok, %{"title" => "Widgets", "observedAt" => 0} = first} = PullRequests.detail(@ref)
      # The checks and the summary are cut from the same read.
      assert {:ok, %{"checks" => [_]}} = PullRequests.checks(@ref)
      assert {:ok, %{"title" => "Widgets", "observedAt" => 0}} = PullRequests.summary(@ref)

      clock(15_000)
      assert {:ok, ^first} = PullRequests.detail(@ref)
      assert detail_reads(dir) == 1

      rules!(dir, [viewer_rule(), detail_rule("Gadgets")])
      clock(15_001)

      assert {:ok, %{"title" => "Gadgets", "observedAt" => 15_001}} = PullRequests.detail(@ref)
      assert detail_reads(dir) == 2
      assert calls(dir, "pr view") == []
    end

    test "a Bitbucket pull request is kept until something is done to it", %{dir: dir} do
      alias HalC2.Test.FakeBitbucketPull
      fake = FakeBitbucketPull.start()
      names = ~w(HAL_C2_BITBUCKET_API_BASE_URL HAL_C2_BITBUCKET_ACCESS_TOKEN)
      saved = for name <- names, do: {name, System.get_env(name)}
      for {name, value} <- Enum.zip(names, [fake.base, "token"]), do: System.put_env(name, value)

      on_exit(fn ->
        for {name, value} <- saved,
            do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
      end)

      project!(dir, "shop", "https://bitbucket.org/acme/shop.git")
      ref = %{"projectId" => "shop", "repository" => "acme/shop", "number" => 7}
      asked = fn -> length(HalC2.Test.FakeHttp.requests(fake.log)) end

      assert {:ok, %{"provider" => "bitbucket", "title" => "Cart totals"}} =
               PullRequests.detail(ref)

      assert {:ok, %{"checks" => [%{"name" => "Build"}]}} = PullRequests.checks(ref)
      reads = asked.()
      assert {:ok, _} = PullRequests.detail(ref)
      assert {:ok, %{"checks" => [%{"name" => "Build"}]}} = PullRequests.checks(ref)
      assert asked.() == reads

      review = Map.merge(ref, %{"verdict" => "approve", "body" => "", "comments" => []})
      on_a_line = %{"path" => "a", "line" => 1, "side" => "RIGHT", "body" => "Why?"}

      assert {:error, %{"reason" => "provider-unsupported"}} =
               PullRequests.submit_review(%{review | "comments" => [on_a_line]})

      assert {:error, _} = PullRequests.submit_review(%{review | "verdict" => "comment"})
      assert {:error, _} = PullRequests.submit_review(Map.put(review, "commitId", "abc"))

      assert {:error, _} =
               PullRequests.run_action(%{ref | "number" => "7/x"} |> Map.put("action", "close"))

      assert FakeBitbucketPull.posts(fake) == []

      close = Map.put(ref, "action", "close")
      assert {:ok, _} = PullRequests.run_action(close)
      assert {:ok, %{"state" => "closed"}} = PullRequests.detail(ref)
    end

    test "a refresh of review marks alone leaves the other reads", %{dir: dir} do
      alias HalC2.PullRequests.Reads
      rules!(dir, [viewer_rule(), detail_rule("Widgets")])
      assert {:ok, first} = PullRequests.detail(@ref)
      marks = {"octo", "github.com", "acme/widgets", 5, :files_viewed}
      Reads.put(marks, 0, ["a.ts"], Reads.token())
      assert {:ok, ["a.ts"], 0} = Reads.last_good(marks, 0, 0)

      assert {:ok, nil} = PullRequests.invalidate(%{"filesViewedOnly" => true})
      assert Reads.last_good(marks, 0, 0) == nil
      assert {:ok, ^first} = PullRequests.detail(@ref)
      assert detail_reads(dir) == 1
    end

    test "another account is not shown what the first one read", %{dir: dir} do
      gh_token!("gho_first")
      rules!(dir, [viewer_rule(), detail_rule("For the first")])
      assert {:ok, %{"title" => "For the first"}} = PullRequests.detail(@ref)

      gh_token!("gho_second")

      refused = %{
        "args" => ["api graphql"],
        "exit" => 1,
        "stderr" => "gh: Not Found (HTTP 404)\n"
      }

      rules!(dir, [viewer_rule(), refused])
      assert {:error, _} = PullRequests.detail(@ref)
      assert detail_reads(dir) == 2
    end

    test "an answer GitHub fails to renew is shown again, one it refuses is not", %{dir: dir} do
      rules!(dir, [viewer_rule(), detail_rule("Widgets")])
      assert {:ok, first} = PullRequests.detail(@ref)

      down!(dir)
      clock(60_000)
      assert {:ok, ^first} = PullRequests.detail(@ref)
      # A plugin acts on what it reads, so it is told of the failure.
      assert {:error, _} = PullRequests.plugin_handle("detail", @ref)
      clock(600_001)
      assert {:error, _} = PullRequests.detail(@ref)

      rules!(dir, [
        viewer_rule(),
        %{"args" => ["api graphql"], "exit" => 1, "stderr" => "gh: Not Found (HTTP 404)\n"}
      ])

      clock(60_000)
      assert {:error, _} = PullRequests.detail(@ref)
      # Refused once, it is gone, whatever the host says next.
      down!(dir)
      assert {:error, _} = PullRequests.detail(@ref)
    end

    test "a plugin has GitHub asked each time, and views read what it was told", %{dir: dir} do
      rules!(dir, [viewer_rule(), detail_rule("Widgets")])
      for _ <- 1..2, do: assert({:ok, _} = PullRequests.plugin_handle("detail", @ref))
      assert detail_reads(dir) == 2
      assert {:ok, %{"title" => "Widgets"}} = PullRequests.detail(@ref)
      assert detail_reads(dir) == 2
    end

    test "a read begun before the user's action is not shown after it", %{dir: dir} do
      [started, release] = for name <- ~w(started release), do: Path.join(dir, name)
      {_, 0} = System.cmd("mkfifo", [started, release])
      run = ~s(echo > "#{started}"; cat "#{release}" > /dev/null)
      comment = %{"args" => ["pr comment 5"]}

      rules!(dir, [viewer_rule(), Map.put(detail_rule("Before"), "run", run), comment])
      slow = Task.async(fn -> PullRequests.detail(@ref) end)
      HalC2.Test.Fifo.read!(started)

      rules!(dir, [viewer_rule(), detail_rule("After"), comment])
      assert {:ok, nil} = PullRequests.comment(Map.put(@ref, "body", "Looks good"))
      assert {:ok, %{"title" => "After"}} = PullRequests.detail(@ref)

      File.write!(release, "\n")
      assert {:ok, %{"title" => "Before"}} = Task.await(slow, 30_000)
      # The slow answer came last and is still not the one kept.
      assert {:ok, %{"title" => "After"}} = PullRequests.detail(@ref)
      assert detail_reads(dir) == 2
    end

    test "a pull request seen merged is known merged without a read", %{dir: dir} do
      gone = %{"host" => "github.com", "repository" => "acme/widgets", "number" => 6}
      ref = %{gone | "number" => 5}
      rules!(dir, [viewer_rule(), detail_rule("Widgets", %{"state" => "MERGED"})])
      assert {:ok, %{"state" => "merged"}} = PullRequests.detail(@ref)
      asked = length(calls(dir, "api "))

      clock(500_000)
      assert %{^ref => %{"state" => "merged"}} = merged = PullRequests.merged([ref, gone])
      assert map_size(merged) == 1
      assert length(calls(dir, "api ")) == asked
    end

    test "a new head drops the diff read for the one before", %{dir: dir} do
      diff = %{"args" => ["pr diff 5"], "stdout" => "diff --git a/a b/a\n"}
      rules!(dir, [viewer_rule(), detail_rule("Widgets"), diff])
      assert {:ok, _} = PullRequests.detail(@ref)
      for _ <- 1..2, do: assert({:ok, _} = PullRequests.diff(@ref))
      assert length(calls(dir, "pr diff")) == 1

      rules!(dir, [viewer_rule(), detail_rule("Widgets", %{"headRefOid" => "def5678"}), diff])
      clock(20_000)
      assert {:ok, _} = PullRequests.detail(@ref)
      assert {:ok, _} = PullRequests.diff(@ref)
      assert length(calls(dir, "pr diff")) == 2
    end
  end

  test "GitLab narrows a listing by what it can, and may answer over 8 MiB", %{dir: dir} do
    glab = Path.join(dir, "glab")
    File.ln_s!(@fake_gh, glab)
    Application.put_env(:hal_c2, :glab_command, glab)
    on_exit(fn -> Application.delete_env(:hal_c2, :glab_command) end)
    project!(dir, "p2", "https://gitlab.com/acme/app.git")

    row = %{
      "iid" => 3,
      "title" => "Long",
      "state" => "opened",
      "description" => String.duplicate("a", 9 * 1024 * 1024),
      "labels" => ["bug"],
      "author" => %{"username" => "octo"},
      "source_branch" => "long",
      "target_branch" => "main",
      "web_url" => "https://gitlab.com/acme/app/-/merge_requests/3",
      "created_at" => "2026-01-01T00:00:00Z",
      "updated_at" => "2026-01-02T00:00:00Z"
    }

    rules!(dir, [
      %{"cmd" => "glab", "args" => ["api user"], "stdout" => %{"id" => 7, "username" => "octo"}},
      %{"cmd" => "glab", "args" => ["/merge_requests?"], "stdout" => [row]}
    ])

    list = fn filters ->
      File.write!(Path.join(dir, "gh.log"), "")

      assert {:ok, %{"entries" => entries, "errors" => []}} =
               PullRequests.list(%{"projectId" => "p2", "state" => "open", "filters" => filters})

      [%{"args" => args}] = calls(dir, "/merge_requests?")
      [_, query] = args |> Enum.find(&(&1 =~ "/merge_requests?")) |> String.split("?")
      {length(entries), Map.take(URI.decode_query(query), ~w(labels author_username wip))}
    end

    assert list.(%{"labels" => [["bug"]], "author" => "octo", "draft" => "hide"}) ==
             {1, %{"labels" => "bug", "author_username" => "octo", "wip" => "no"}}

    # A choice between labels, and names GitLab reads as something else, are filtered here.
    assert list.(%{"labels" => [["bug", "chore"], ["None"]]}) == {0, %{}}
  end

  describe "POST /api/pull-requests/diff" do
    setup %{dir: dir} do
      Application.put_env(:hal_c2, :port, 0)
      start_supervised!(HalC2.Auth)
      {:ok, {_ip, port}} = ThousandIsland.listener_info(start_supervised!(HalC2.Web))
      {:ok, _} = Application.ensure_all_started(:inets)

      {:ok, token, _, _} =
        HalC2.Auth.exchange(HalC2.Auth.create_pairing_token(Path.join(dir, "hal-c2.sqlite")))

      %{url: "http://127.0.0.1:#{port}/api/pull-requests/diff", token: token}
    end

    test "the whole change comes from gh pr diff", %{dir: dir, url: url, token: token} do
      patch = "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-a\n+b\n"

      rules!(dir, [
        %{
          "args" => ["pr diff 5", "--repo github.com/acme/widgets", "--color never"],
          "stdout" => patch
        }
      ])

      assert {200, %{"patch" => ^patch, "truncated" => false, "nextCursor" => nil}} =
               post(url, token, @ref)
    end

    test "a refused diff is read a page of files at a time", %{dir: dir, url: url, token: token} do
      page_one =
        for(
          i <- 1..99,
          do: %{
            "filename" => "f#{i}.txt",
            "status" => "modified",
            "patch" => "@@ -1 +1 @@\n-a\n+b",
            "additions" => 1,
            "deletions" => 1
          }
        ) ++
          [%{"filename" => "logo.png", "status" => "added", "additions" => 5, "deletions" => 0}]

      page_two = [
        %{
          "filename" => "new name.txt",
          "previous_filename" => "old.txt",
          "status" => "renamed",
          "additions" => 0,
          "deletions" => 0
        }
      ]

      rules!(dir, [
        %{
          "args" => ["pr diff 5"],
          "exit" => 1,
          "stderr" => "HTTP 406: Sorry, the diff exceeded the maximum number of files (300)."
        },
        %{"args" => ["pulls/5/files?per_page=100&page=1"], "stdout" => page_one},
        %{"args" => ["pulls/5/files?per_page=100&page=2"], "stdout" => page_two}
      ])

      assert {200, first} = post(url, token, @ref)
      assert %{"nextCursor" => "2", "truncated" => true} = first

      assert first["omittedFileStats"] == [
               %{"path" => "logo.png", "additions" => 5, "deletions" => 0}
             ]

      assert first["patch"] =~
               "diff --git a/f1.txt b/f1.txt\n--- a/f1.txt\n+++ b/f1.txt\n@@ -1 +1 @@\n-a\n+b\n"

      assert first["patch"] =~
               "diff --git a/logo.png b/logo.png\nnew file mode 100644\n--- /dev/null\n+++ b/logo.png\n"

      assert {200, second} = post(url, token, Map.put(@ref, "cursor", "2"))
      assert %{"nextCursor" => nil, "truncated" => false} = second
      refute Map.has_key?(second, "omittedFileStats")
      assert second["patch"] =~ "rename from old.txt\nrename to new name.txt\n"

      assert {502, %{"_tag" => "PullRequestOperationError", "operation" => "diff"}} =
               post(url, token, Map.put(@ref, "cursor", "nonsense"))
    end

    # A clone or a project record that travelled with a thread leaves two machines holding
    # one project id. Enough other machines that this MC's row is not listed first by luck.
    test "this MC's own project answers, not another's of the same id", %{
      dir: dir,
      url: url,
      token: token
    } do
      rules!(dir, [%{"args" => ["pr diff 5"], "stdout" => "diff --git a/a b/a\n"}])
      others = for i <- 1..50, do: :"mc#{i}@127.0.0.1"
      hold_elsewhere!(others, "p1")
      hold_elsewhere!(others, "theirs")

      assert {200, %{"patch" => "diff --git a/a b/a\n"}} = post(url, token, @ref)

      # One only others hold is still asked of them, and none of these is running.
      assert {502, %{"detail" => "The MC holding this project is unavailable."}} =
               post(url, token, %{@ref | "projectId" => "theirs"})

      # So is one this MC deleted: its row stays, and no longer counts.
      {:ok, _} = HalC2.Projects.mutate(%{"type" => "project.delete", "projectId" => "p1"})
      :ok = HalC2.Streams.flush_shell("p1")
      assert [{_, {"project", %{"deletedAt" => at}}}] = HalC2.Shell.query(mc: :local, id: "p1")
      assert is_binary(at)

      assert {502, %{"detail" => "The MC holding this project is unavailable."}} =
               post(url, token, @ref)
    end

    test "a client needs orchestration:read, and a host the MC can read", %{
      dir: dir,
      url: url,
      token: token
    } do
      {:ok, %{"credential" => credential}} =
        HalC2.Auth.create_pairing_link(%{"scopes" => ["relay:read"]})

      {:ok, relay_only, _, _} = HalC2.Auth.exchange(credential)

      assert {403,
              %{
                "_tag" => "EnvironmentScopeRequiredError",
                "requiredScope" => "orchestration:read"
              }} =
               post(url, relay_only, @ref)

      assert {401, %{"_tag" => "EnvironmentAuthInvalidError", "reason" => "missing_credential"}} =
               post(url, nil, @ref)

      project!(dir, "p2", "https://codeberg.org/acme/app.git")

      assert {503, %{"_tag" => "PullRequestUnavailableError", "reason" => "provider-unsupported"}} =
               post(url, token, %{"projectId" => "p2", "repository" => "acme/app", "number" => 1})
    end
  end

  # The shell's rows of the project `id` on `mcs`, as those machines would have sent them.
  defp hold_elsewhere!(mcs, id) do
    :sys.replace_state(HalC2.Shell, fn state ->
      :ets.insert(HalC2.Shell, for(mc <- mcs, do: {{mc, id}, {"project", %{"id" => id}}}))
      state
    end)
  end

  defp post(url, token, body) do
    headers = if token, do: [{~c"authorization", ~c"Bearer " ++ to_charlist(token)}], else: []

    {:ok, {{_, status, _}, _, resp}} =
      :httpc.request(:post, {url, headers, ~c"application/json", JSON.encode!(body)}, [], [])

    {status, JSON.decode!(to_string(resp))}
  end

  # --- helpers ------------------------------------------------------------------------

  defp git!(cwd, args) do
    {out, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)
    out
  end

  defp project!(dir, id, remote) do
    repo = Path.join(dir, id)
    File.mkdir_p!(repo)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: repo)
    {_, 0} = System.cmd("git", ["remote", "add", "origin", remote], cd: repo)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.create",
        "projectId" => id,
        "title" => id,
        "workspaceRoot" => repo
      })

    assert_receive {:hal_c2_shell, {:rows, _, [{^id, _}]}}, HalC2.Test.Wait.ms()
  end

  defp rules!(dir, rules), do: File.write!(Path.join(dir, "rules.json"), JSON.encode!(rules))

  # Pull request 5 comes from forker's fork at `head`, where `runs` wait for approval.
  defp fork_rules(runs, head \\ @seen) do
    approvals =
      for id <- runs,
          do: %{"args" => ["--method POST", "actions/runs/#{id}/approve"], "stdout" => ""}

    [
      %{
        "args" => ["run list", "--commit #{head}", "--status action_required"],
        "stdout" => for(id <- runs, do: %{"databaseId" => id, "workflowName" => "CI"})
      },
      permissions_rule("WRITE"),
      %{"args" => ["pr view 5"], "stdout" => fork_view(head)},
      %{
        "args" => ["pr list", "--head feature"],
        "stdout" => [%{fork_head(5) | "headRefOid" => head}]
      }
    ] ++ approvals
  end

  defp fork_view(head),
    do: Map.merge(fork_head(5), %{"headRefOid" => head, "headRefName" => "feature"})

  defp fork_head(number),
    do: %{
      "number" => number,
      "headRefOid" => @seen,
      "isCrossRepository" => true,
      "headRepositoryOwner" => %{"login" => "forker"}
    }

  # From the call it answers on, GitHub's answers name the pushed commit as the head.
  defp push, do: "sed -i s/#{@seen}/#{@pushed}/g \"$FAKE_GH_RULES\""

  defp approve(seen) do
    input = %{"action" => "approve-workflows", "expectedHeadSha" => seen}
    PullRequests.run_action(Map.merge(@ref, input))
  end

  defp approval_refusal(seen) do
    assert {:error, %{"_tag" => "PullRequestOperationError", "detail" => detail}} = approve(seen)
    detail
  end

  defp approved(dir) do
    for call <- calls(dir, "/approve"),
        [_, id] = Regex.run(~r{runs/(\d+)/approve}, Enum.join(call["args"], " ")),
        do: String.to_integer(id)
  end

  # The GraphQL pull request listings sent so far, oldest first.
  defp listings(dir) do
    for call <- calls(dir, "api graphql"),
        request = JSON.decode!(call["stdin"]),
        request["query"] =~ "PullRequestList",
        do: request
  end

  defp calls(dir, fragment) do
    dir
    |> Path.join("gh.log")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
    |> Enum.filter(&String.contains?(Enum.join(&1["args"], " "), fragment))
  end

  defp viewer_rule, do: %{"args" => ["api user"], "stdout" => %{"id" => 7, "login" => "octo"}}

  defp pr(number, updated, fields) do
    Map.merge(
      %{
        "number" => number,
        "title" => "PR #{number}",
        "url" => "https://github.com/acme/widgets/pull/#{number}",
        "author" => %{"login" => "someone"},
        "headRefName" => "feature-#{number}",
        "baseRefName" => "main",
        "state" => "OPEN",
        "createdAt" => "2026-01-01T00:00:00Z",
        "updatedAt" => updated
      },
      fields
    )
  end

  defp clock(ms), do: Application.put_env(:hal_c2, :pull_requests_clock, fn -> ms end)

  # Every request to GitHub fails as when it cannot be reached.
  defp down!(dir),
    do:
      rules!(dir, [%{"args" => ["api"], "exit" => 1, "stderr" => "gh: Bad Gateway (HTTP 502)\n"}])

  defp gh_token!(token) do
    previous = System.get_env("GH_TOKEN")
    System.put_env("GH_TOKEN", token)

    on_exit(fn ->
      if previous, do: System.put_env("GH_TOKEN", previous), else: System.delete_env("GH_TOKEN")
    end)
  end

  defp detail_rule(title, fields \\ %{}) do
    update_in(
      core_rule("WRITE"),
      ["stdout", "data", "repository", "pullRequest"],
      &Map.merge(&1, Map.put(fields, "title", title))
    )
  end

  defp detail_reads(dir),
    do: Enum.count(calls(dir, "api graphql"), &(&1["stdin"] =~ "viewerCanUpdateBranch"))

  defp permissions_rule(permission),
    do: %{
      "args" => ["api graphql"],
      "stdin" => ["viewerCanUpdate viewerDidAuthor }"],
      "stdout" => %{
        "data" => %{
          "repository" => %{
            "mergeCommitAllowed" => true,
            "squashMergeAllowed" => true,
            "rebaseMergeAllowed" => true,
            "viewerPermission" => permission,
            "pullRequest" => %{
              "viewerCanUpdate" => permission == "WRITE",
              "viewerDidAuthor" => false
            }
          }
        }
      }
    }

  defp core_rule(permission),
    do: %{
      "args" => ["api graphql"],
      "stdin" => ["viewerCanUpdateBranch"],
      "stdout" => %{
        "data" => %{
          "repository" => %{
            "mergeCommitAllowed" => true,
            "squashMergeAllowed" => true,
            "rebaseMergeAllowed" => false,
            "viewerPermission" => permission,
            "pullRequest" => %{
              "number" => 5,
              "title" => "Widgets",
              "url" => "https://github.com/acme/widgets/pull/5",
              "body" => "Adds widgets.",
              "state" => "OPEN",
              "isDraft" => false,
              "mergeable" => "MERGEABLE",
              "reviewDecision" => nil,
              "additions" => 10,
              "deletions" => 2,
              "changedFiles" => 3,
              "createdAt" => "2026-01-01T00:00:00Z",
              "updatedAt" => "2026-01-02T00:00:00Z",
              "mergedAt" => nil,
              "closedAt" => nil,
              "headRefName" => "feature",
              "baseRefName" => "main",
              "headRefOid" => "abc1234",
              "isCrossRepository" => false,
              "headRepositoryOwner" => %{"login" => "acme"},
              "author" => %{"login" => "someone", "avatarUrl" => "https://avatars/someone"},
              "autoMergeRequest" => nil,
              "viewerCanUpdate" => true,
              "viewerDidAuthor" => false,
              "viewerCanUpdateBranch" => true,
              "baseRef" => %{"compare" => %{"behindBy" => 2}},
              "reviewRequests" => %{
                "nodes" => [%{"requestedReviewer" => %{"login" => "reviewer"}}]
              },
              "labels" => %{"nodes" => []},
              "commits" => %{
                "nodes" => [
                  %{
                    "commit" => %{
                      "statusCheckRollup" => %{
                        "contexts" => %{
                          "nodes" => [
                            %{
                              "__typename" => "CheckRun",
                              "name" => "build",
                              "status" => "COMPLETED",
                              "conclusion" => "SUCCESS"
                            }
                          ],
                          "pageInfo" => %{"hasNextPage" => false}
                        }
                      }
                    }
                  }
                ]
              }
            }
          }
        }
      }
    }
end
