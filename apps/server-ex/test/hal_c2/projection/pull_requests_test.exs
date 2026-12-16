defmodule HalC2.Projection.PullRequestsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias HalC2.Projection.PullRequests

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
        "pullRequests" => [%{"url" => "u"}, "x", nil]
      }

      capture_log(fn -> assert PullRequests.of(thread) == [%{"url" => "u"}] end)
    end

    test "stored/1 keeps the malformed value for readers that need every link" do
      refute PullRequests.readable?(PullRequests.stored(%{"pullRequests" => "x"}))
      assert PullRequests.readable?(PullRequests.stored(%{"pullRequests" => []}))
      assert PullRequests.readable?(PullRequests.stored(%{}))
    end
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
end
