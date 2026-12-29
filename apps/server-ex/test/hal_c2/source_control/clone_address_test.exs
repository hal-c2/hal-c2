defmodule HalC2.SourceControl.CloneAddressTest do
  use ExUnit.Case, async: true

  alias HalC2.SourceControl.CloneAddress

  # The client suggests a folder by the same rules, tested on the same table.
  @pages Path.expand(
           "../../../../../packages/client-runtime/src/operations/repositoryPages.fixture.json",
           __DIR__
         )
  @external_resource @pages

  test "a branch or file page names its repository, and what git may clone stays as it is" do
    %{"pages" => pages, "addresses" => addresses} = @pages |> File.read!() |> JSON.decode!()

    for [page, repository] <- pages,
        do: assert(CloneAddress.repository(page) == repository)

    for address <- addresses, do: assert(CloneAddress.repository(address) == address)
  end

  test "an address is switched to the one its host serves the same repository at" do
    for {ssh, https} <- [
          {"git@github.com:acme/shop.git", "https://github.com/acme/shop.git"},
          {"git@gitlab.com:acme/tools/shop.git", "https://gitlab.com/acme/tools/shop.git"},
          {"git@[2001:db8::1]:org/repo.git", "https://[2001:db8::1]/org/repo.git"},
          {"git@ssh.dev.azure.com:v3/Fabrikam/Project1/fab_repo",
           "https://dev.azure.com/Fabrikam/Project1/_git/fab_repo"},
          {"git@ssh.dev.azure.com:v3/Fabrikam/My%20Project/fab_repo",
           "https://dev.azure.com/Fabrikam/My%20Project/_git/fab_repo"},
          {"fabrikam@vs-ssh.visualstudio.com:v3/fabrikam/Project1/fab_repo",
           "https://fabrikam.visualstudio.com/Project1/_git/fab_repo"},
          # Git reads escapes in a URL, never in ssh's own form.
          {"ssh://git@git.example.org/acme/my%20shop.git",
           "https://git.example.org/acme/my%20shop.git"}
        ] do
      assert CloneAddress.over(ssh, "https") == {:ok, https}
      assert CloneAddress.over(https, "ssh") == {:ok, ssh}
    end
  end

  test "what belongs to the other protocol is left behind" do
    for {from, protocol, to} <- [
          {"https://me:t0k@github.com/acme/shop.git", "ssh", "git@github.com:acme/shop.git"},
          {"https://GitHub.com:443/acme/shop/", "ssh", "git@github.com:acme/shop"},
          {"http://git.example.org/acme/shop", "ssh", "git@git.example.org:acme/shop"},
          {"ssh://org-1@github.com:22/acme/shop.git", "https",
           "https://github.com/acme/shop.git"},
          {"ssh://git@ssh.github.com:443/acme/shop.git", "https",
           "https://github.com/acme/shop.git"},
          {"git@git.example.org:acme/100% #1.git", "https",
           "https://git.example.org/acme/100%25%20%231.git"},
          {"https://fabrikam@dev.azure.com/fabrikam/_git/shop", "ssh",
           "git@ssh.dev.azure.com:v3/fabrikam/shop/shop"},
          {"https://fabrikam.visualstudio.com/DefaultCollection/P/_git/shop", "ssh",
           "fabrikam@vs-ssh.visualstudio.com:v3/fabrikam/P/shop"}
        ],
        do: assert(CloneAddress.over(from, protocol) == {:ok, to})
  end

  test "an address already on the protocol, or with none chosen, stays as it was given" do
    for {address, protocol} <- [
          {"https://me@github.com/acme/shop.git", "https"},
          {"http://localhost:3000/acme/shop.git", "https"},
          {"ssh://me@git.example.org:2222/acme/shop.git", "ssh"},
          {"work:acme/shop.git", "ssh"},
          {"git@github.com:acme/shop.git", "auto"},
          {"/srv/git/shop.git", nil}
        ],
        do: assert(CloneAddress.over(address, protocol) == {:ok, address})
  end

  test "an address that could name another repository is refused, without repeating it" do
    for {address, protocol} <- [
          {"ssh://git@git.example.org:2222/acme/shop.git", "https"},
          {"https://me:t0k@git.example.org:8443/acme/shop.git", "ssh"},
          {"[git@git.example.org:2222]:acme/shop.git", "https"},
          {"git@git.example.org:/srv/git/shop.git", "https"},
          {"git@git.example.org:~me/shop.git", "https"},
          {"ssh://git@git.example.org/~me/shop.git", "https"},
          {"https://git.example.org/acme/shop.git?token=t0k", "ssh"},
          {"https://git.example.org/", "ssh"},
          {"git@ssh.dev.azure.com:v3/Fabrikam/Project1", "https"},
          {"https://dev.azure.com/Fabrikam/Project1", "ssh"},
          {"https://dev.azure.com/", "ssh"},
          {"/srv/git/shop.git", "https"},
          {"C:/git/shop.git", "https"},
          {"ext::sh -c x", "ssh"},
          {"git://git.example.org/acme/shop.git", "https"}
        ] do
      assert {:error, reason} = CloneAddress.over(address, protocol)
      assert reason =~ "cannot be switched to #{String.upcase(protocol)}"
      refute reason =~ "t0k"
    end
  end
end
