defmodule HalC2.RepositoryKeyTest do
  use ExUnit.Case, async: true

  alias HalC2.RepositoryKey

  test "an address's user, port, query, fragment and one .git are not part of the name" do
    for address <- [
          "https://github.com/Acme/Shop",
          "https://github.com/acme/shop.git?ref=main",
          "https://github.com/acme/shop.git#readme",
          "https://user:to@ken@GitHub.com:443/acme/shop.git/",
          "ssh://git@github.com:22/acme/shop.git",
          "git://github.com/acme/shop",
          "git@github.com:acme/shop.git",
          "github.com:/acme/shop",
          "[git@github.com:22]:acme/shop.git",
          " git@github.com:acme/shop\n"
        ],
        do: assert({address, RepositoryKey.of(address)} == {address, "github.com/acme/shop"})

    assert RepositoryKey.of("https://github.com/acme/my.git.git") == "github.com/acme/my.git"
    assert RepositoryKey.of("git@github.com:acme/my.git.git") == "github.com/acme/my.git"
  end

  # Upstream #36547
  test "an IPv6 host is the same in every form and spelling" do
    for address <- [
          "git@[2001:db8::1]:acme/shop.git",
          "[2001:DB8:0:0::1]:acme/shop",
          "ssh://git@[2001:db8::1]:2222/acme/shop.git",
          "https://[2001:db8::1]/acme/shop"
        ],
        do: assert({address, RepositoryKey.of(address)} == {address, "2001:db8::1/acme/shop"})
  end

  # Upstream #36929
  test "a path is compared by what its escapes stand for, decoded once" do
    key = "example.com/acme/my%20shop"

    for path <- ["acme/my%20shop", "Acme/My%20Shop.git", "%61cme/m%79%20shop", "acme/my shop"],
        do: assert({path, RepositoryKey.of("https://example.com/" <> path)} == {path, key})

    assert RepositoryKey.path("Acme/My shop") == "acme/my%20shop"
    assert RepositoryKey.path("acme/caf%C3%89") == RepositoryKey.path("acme/café")

    # An escaped `/`, dot segment, or `%` never becomes one that means something.
    assert RepositoryKey.path("a/b%2Fc") == "a/b%2fc"
    assert RepositoryKey.path("a/%2e%2E/c") == "a/%2e%2e/c"
    assert RepositoryKey.of("https://example.com/a/...git") == "example.com/a/%2e%2e"
    assert RepositoryKey.path("a/b%2541") == "a/b%2541"
    assert RepositoryKey.path("a/100%") == "a/100%25"
    assert RepositoryKey.path("a/%00%ff") == "a/%00%ff"
  end

  # Upstream #36576
  test "an Azure DevOps repository has one name over ssh and https, and keeps its .git" do
    assert RepositoryKey.of("git@ssh.dev.azure.com:v3/Org/My%20Proj/repo") ==
             RepositoryKey.of("https://org@dev.azure.com/org/my%20proj/_git/Repo")

    assert RepositoryKey.of("org@vs-ssh.visualstudio.com:v3/Org/proj/repo") ==
             RepositoryKey.of("https://org.visualstudio.com/proj/_git/repo")

    refute RepositoryKey.of("https://dev.azure.com/org/proj/_git/repo.git") ==
             RepositoryKey.of("https://dev.azure.com/org/proj/_git/repo")
  end

  test "what names no host and two path segments is only trimmed" do
    for address <- ["c:\\code\\shop", "c:/code/shop", "ext::sh -c x/y", "https://example.com/a"],
        do: assert({address, RepositoryKey.of(address <> ".git")} == {address, address})

    assert RepositoryKey.parts("/srv/git/shop") == nil
  end

  test "parts/1 keeps the path as it is written" do
    assert RepositoryKey.parts("https://GitHub.com/Acme/Caf%C3%A9.git?x=1") ==
             {"github.com", "Acme/Caf%C3%A9"}
  end
end
