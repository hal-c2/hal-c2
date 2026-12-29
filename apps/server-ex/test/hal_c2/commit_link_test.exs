defmodule HalC2.CommitLinkTest do
  use ExUnit.Case, async: true

  alias HalC2.SourceControl.CommitLink

  @sha "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678"

  defp find(url, remote), do: CommitLink.find(url, [{"other", "git@x.test:a/b"}, {"r", remote}])

  test "every host's commit address, by a remote of its repository" do
    for {remote, url} <- [
          {"git@github.com:acme/shop.git", "https://github.com/acme/shop/commit/#{@sha}"},
          {"https://git.corp.test/acme/shop", "https://git.corp.test/Acme/Shop/commit/#{@sha}"},
          {"git@gitlab.com:acme/web/shop.git",
           "https://gitlab.com/acme/web/shop/-/commit/#{@sha}?ref_type=heads"},
          {"https://codeberg.org/acme/shop.git",
           "https://codeberg.org/acme/shop/commit/#{@sha}#diff-1"},
          {"https://git.test/forge/acme/shop.git",
           "https://git.test/forge/acme/shop/commit/#{@sha}"},
          {"https://git.cafe/acme/shop.git", "https://git.cafe/acme/shop/commit/#{@sha}/"},
          {"git@bitbucket.org:acme/shop.git", "https://bitbucket.org/acme/shop/commits/#{@sha}"},
          {"git@ssh.dev.azure.com:v3/acme/My%20Shop/shop",
           "https://dev.azure.com/acme/My%20Shop/_git/shop/commit/#{@sha}?refName=refs%2Fheads%2Fmain"},
          {"https://acme.visualstudio.com/web/_git/shop",
           "https://dev.azure.com/acme/web/_git/shop/commit/#{@sha}"},
          # A repository of that name.
          {"git@github.com:acme/commit.git", "https://github.com/acme/commit/commit/#{@sha}"}
        ] do
      assert %{sha: @sha, remote: "r", pull_request: nil} = find(url, remote) || flunk(url)
    end
  end

  test "a commit inside a pull request says so" do
    for {remote, url} <- [
          {"git@github.com:acme/shop.git",
           "https://github.com/acme/shop/pull/12/commits/#{@sha}#r1"},
          {"https://codeberg.org/acme/shop.git",
           "https://codeberg.org/acme/shop/pulls/12/commits/#{@sha}"},
          {"git@bitbucket.org:acme/shop.git",
           "https://bitbucket.org/acme/shop/pull-requests/12/commits/#{@sha}"},
          {"git@gitlab.com:acme/shop.git",
           "https://gitlab.com/acme/shop/-/merge_requests/12/diffs?view=x&commit_id=#{@sha}"}
        ] do
      assert %{sha: @sha, pull_request: 12} = find(url, remote) || flunk(url)
    end
  end

  test "a short hash is taken as it is, lowercase" do
    assert %{sha: "a1b2c3d"} =
             find("https://github.com/acme/shop/commit/A1B2C3D", "git@github.com:acme/shop.git")
  end

  test "no other address is a commit's" do
    remote = "https://github.com/acme/shop.git"

    for url <- [
          "https://github.com/acme/other/commit/#{@sha}",
          "https://github.test/acme/shop/commit/#{@sha}",
          "https://github.com.evil.test/acme/shop/commit/#{@sha}",
          "https://github.com@evil.test/acme/shop/commit/#{@sha}",
          "https://evil.test\\@github.com/acme/shop/commit/#{@sha}",
          "https://evil.test/?https://github.com/acme/shop/commit/#{@sha}",
          "ftp://github.com/acme/shop/commit/#{@sha}",
          "javascript:https://github.com/acme/shop/commit/#{@sha}",
          "https://github.com/acme/shop/commit/#{@sha}.patch",
          "https://github.com/acme/shop/commit/main",
          "https://github.com/acme/shop/commit/abcdef",
          "https://github.com/acme/shop/commit/#{@sha}%0a",
          "https://github.com/acme/shop/commit/--output=x",
          # The history up to a commit, on GitHub.
          "https://github.com/acme/shop/commits/#{@sha}",
          "https://github.com/acme/shop/pull/12",
          "https://github.com/acme/shop/compare/#{@sha}...main",
          "https://github.com/acme/shop/commit/#{@sha}?" <> String.duplicate("x", 5_000),
          "",
          "commit"
        ] do
      assert {url, find(url, remote)} == {url, nil}
    end
  end

  test "servers on one host are told apart by their ports, which SSH does not tell" do
    url = "https://git.test:8443/acme/shop/commit/#{@sha}"
    assert find(url, "https://git.test:8443/acme/shop.git")
    assert find(url, "ssh://git@git.test:2222/acme/shop.git")
    refute find(url, "https://git.test/acme/shop.git")

    plain = "https://git.test/acme/shop/commit/#{@sha}"
    assert find(plain, "https://git.test:443/acme/shop.git")
    refute find(plain, "https://git.test:8443/acme/shop.git")
  end
end
