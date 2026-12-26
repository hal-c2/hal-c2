defmodule HalC2.Projection.PullRequestsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias HalC2.Projection.PullRequests

  @link %{"host" => "github.com", "repository" => "a/b", "number" => 1}

  describe "of/1 on a malformed record" do
    test "reads a value that is not a list as no links, and warns once per thread" do
      thread = %{"id" => "malformed-#{System.unique_integer([:positive])}", "pullRequests" => "x"}

      # capture_log also catches other async tests' warnings, so look for this one only.
      warning = "#{inspect(thread["id"])} has malformed pull request links"
      assert capture_log(fn -> assert PullRequests.of(thread) == [] end) =~ warning
      refute capture_log(fn -> assert PullRequests.of(thread) == [] end) =~ warning
    end

    test "leaves out a link that is not an object" do
      thread = %{
        "id" => "malformed-#{System.unique_integer([:positive])}",
        "pullRequests" => [@link, "x", nil]
      }

      capture_log(fn -> assert PullRequests.of(thread) == [@link] end)
    end

    for field <- ~w(host repository number) do
      test "leaves out a link without a #{field}, and does not crash its readers" do
        broken = Map.delete(@link, unquote(field))
        wrong_type = Map.put(@link, unquote(field), %{})

        thread = %{
          "id" => "malformed-#{System.unique_integer([:positive])}",
          "pullRequests" => [broken, wrong_type, @link]
        }

        capture_log(fn -> assert PullRequests.of(thread) == [@link] end)
        refute PullRequests.readable?(PullRequests.stored(thread))

        assert {[@link], %{"pullRequestsOmitted" => 2}} =
                 PullRequests.for_row(PullRequests.stored(thread))

        assert %{"repository" => "a/b"} = PullRequests.normalize(hd(PullRequests.of(thread)))
      end
    end

    test "a legacy linkedPullRequest without a repository is unreadable, not a crash" do
      links = PullRequests.stored(%{"linkedPullRequest" => %{"url" => "u", "number" => 3}})
      refute PullRequests.readable?(links)
    end

    test "stored/1 keeps the malformed value for readers that need every link" do
      refute PullRequests.readable?(PullRequests.stored(%{"pullRequests" => "x"}))
      assert PullRequests.readable?(PullRequests.stored(%{"pullRequests" => []}))
      assert PullRequests.readable?(PullRequests.stored(%{}))
    end
  end

  describe "for_row/1" do
    # A merge the host has not timed yet stays on the row, however many finished after it.
    test "keeps a merge or close with no time yet past the finished links it bounds" do
      untimed = [
        Map.merge(@link, %{
          "number" => 1,
          "linkedAt" => "2026-01-01T00:00:00Z",
          "snapshot" => %{"state" => "merged", "mergedAt" => nil}
        }),
        Map.merge(@link, %{
          "number" => 2,
          "linkedAt" => "2026-01-01T00:00:00Z",
          "snapshot" => %{"state" => "closed"}
        })
      ]

      finished =
        for n <- 3..23,
            do:
              Map.merge(@link, %{
                "number" => n,
                "linkedAt" => "2026-02-01T00:00:00Z",
                "snapshot" => %{"state" => "merged", "mergedAt" => "2026-02-02T00:00:00Z"}
              })

      {row, %{"pullRequestsOmitted" => 1}} = PullRequests.for_row(untimed ++ finished)
      assert Enum.map(row, & &1["number"]) -- Enum.to_list(4..23) == [1, 2]
      assert PullRequests.untimed?(hd(untimed)["snapshot"])
      refute PullRequests.untimed?(hd(finished)["snapshot"])
      refute PullRequests.untimed?(nil)
    end
  end

  describe "a link's number" do
    test "reads as its decimal digits too, keyed as the integer" do
      digits = %{@link | "number" => "1"}
      assert PullRequests.link?(digits)
      assert PullRequests.normalize(digits) == PullRequests.normalize(@link)
      assert PullRequests.key(digits) == PullRequests.key(@link)

      for number <- [nil, "x", "-1", "1.0", 1.5, %{}] do
        refute PullRequests.link?(%{@link | "number" => number})
      end
    end
  end

  describe "store/2" do
    test "keeps every stored object the writer could not read, after the writer's links" do
      unreadable = %{@link | "number" => nil}
      written = %{@link | "number" => 2}
      thread = %{"pullRequests" => [unreadable, @link, "x"]}

      assert PullRequests.store(thread, [written]) == [written, unreadable]
      assert PullRequests.store(%{"pullRequests" => "x"}, [written]) == [written]
      assert PullRequests.store(%{}, [written]) == [written]
    end
  end

  # Upstream #36929
  test "one repository is one link however its path is escaped" do
    url = "https://git.example.org/team/my%20shop/-/merge_requests/7"
    link = %{"host" => "git.example.org", "number" => 7}
    key = "git.example.org/team/my%20shop#7"

    assert PullRequests.parse_change_request_url(url).repository == "team/my%20shop"

    for repository <- ["team/my%20shop", "Team/My shop", "te%61m/my%20shop"] do
      assert PullRequests.key(Map.put(link, "repository", repository)) == key

      assert %{"repository" => "team/my%20shop"} =
               PullRequests.legacy_key(%{"repository" => repository, "url" => nil, "number" => 7})
    end

    # The route is found past a path whose canonical spelling has another length.
    assert PullRequests.sibling_url(String.replace(url, "team", "te%61m"), 8) ==
             "https://git.example.org/team/my%20shop/-/merge_requests/8"
  end

  test "a link on an IPv6 host is one link, its port kept only for a server that has one" do
    for {url, host, authority} <- [
          {"https://[2001:DB8::1]/acme/shop/pulls/7", "2001:db8::1", "2001:db8::1"},
          {"https://[2001:db8:0:0:0:0:0:1]/acme/shop/pulls/7", "2001:db8::1", "2001:db8::1"},
          {"https://[2001:db8::1]:3000/acme/shop/pulls/7", "2001:db8::1", "[2001:db8::1]:3000"}
        ] do
      assert %{host: ^host, authority: ^authority, repository: "acme/shop"} =
               PullRequests.parse_change_request_url(url)
    end
  end

  test "a GitHub link carries the port of its server, but not a default one" do
    link = %{host: "github.acme.test", repository: "acme/web", number: 42}
    parse = &PullRequests.parse_change_request_url("https://#{&1}/acme/web/pull/42")
    assert Map.take(parse.("GitHub.acme.test:8443"), Map.keys(link)) == link
    assert parse.("GitHub.acme.test:8443").authority == "github.acme.test:8443"
    refute Map.has_key?(parse.("github.acme.test:443"), :authority)
    assert Map.take(parse.("github.acme.test:443"), Map.keys(link)) == link
  end

  describe "parse_change_request_url/1 on GitCafe" do
    test "claims both /pull/ and /pulls/ on its hosts" do
      for url <- [
            "https://git.cafe/team/shop/pull/42",
            "https://git.cafe/team/shop/pulls/42",
            "https://git.cafe/Team/Shop/pull/42/files"
          ] do
        assert %{host: "git.cafe", repository: "team/shop", number: 42} =
                 PullRequests.parse_change_request_url(url)
      end

      assert %{host: "staging.git.cafe", repository: "team/shop", number: 42} =
               PullRequests.parse_change_request_url(
                 "https://staging.git.cafe/team/shop/pull/42/files"
               )
    end

    test "refuses its addresses that are not pull requests" do
      for url <- [
            "https://git.cafe/team/shop",
            "https://git.cafe/team/shop/issues/42",
            "https://git.cafe/team/shop/pull/new"
          ],
          do: assert(PullRequests.parse_change_request_url(url) == nil)
    end

    test "leaves /pull/ on other hosts unclaimed" do
      assert PullRequests.parse_change_request_url("https://example.com/team/shop/pull/42") ==
               nil
    end
  end

  describe "parse_change_request_url/1 on Azure DevOps Server" do
    test "claims a /_git/ pull request on any host, keeping a port that tells servers apart" do
      url = "https://Devops.Acme.test:8443/tfs/Acme/Shop/_git/Web/pullrequest/7?_a=files"

      assert PullRequests.parse_change_request_url(url) == %{
               host: "devops.acme.test",
               authority: "devops.acme.test:8443",
               repository: "tfs/acme/shop/_git/web",
               number: 7
             }

      keys =
        for port <- [8443, 9443],
            do:
              PullRequests.normalize(%{
                "host" => "devops.acme.test",
                "repository" => "tfs/acme/shop/_git/web",
                "number" => 7,
                "url" => "https://devops.acme.test:#{port}/tfs/acme/shop/_git/web/pullrequest/7"
              })["host"]

      assert keys == ["devops.acme.test:8443", "devops.acme.test:9443"]
    end

    test "refuses its addresses that are not pull requests" do
      for url <- [
            "https://devops.acme.test/tfs/acme/shop/_git/web",
            "https://devops.acme.test/tfs/acme/shop/pullrequest/7",
            "https://devops.acme.test/tfs/acme/shop/_git/web/pullrequest/abc",
            "https://devops.acme.test/tfs/acme/shop/_git/web/pullrequest/0"
          ],
          do: assert(PullRequests.parse_change_request_url(url) == nil, url)
    end
  end
end
