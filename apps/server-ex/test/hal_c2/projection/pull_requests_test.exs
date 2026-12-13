defmodule HalC2.Projection.PullRequestsTest do
  use ExUnit.Case, async: true

  alias HalC2.Projection.PullRequests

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
