defmodule HalC2.PullRequests.HeadTest do
  use ExUnit.Case, async: true

  alias HalC2.PullRequests.Head

  @moduletag :tmp_dir

  # A checkout with origin "acme/shop" on main, its remote-tracking refs written directly.
  defp checkout(dir) do
    git = fn args -> {_, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true) end
    git.(~w(init -q -b main))
    git.(~w(-c user.name=t -c user.email=t@t commit -q --allow-empty -m init))
    git.(~w(remote add origin git@github.com:acme/shop.git))
    git.(~w(update-ref refs/remotes/origin/main HEAD))
    git.(~w(symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main))
    git
  end

  test "a branch no remote holds and that tracks nothing is unpublished", %{tmp_dir: dir} do
    git = checkout(dir)
    git.(~w(checkout -q -b feature/new))
    assert Head.context(dir, "feature/new") == :unpublished
  end

  test "a branch tracking the default branch it was cut from has no head of its own",
       %{tmp_dir: dir} do
    git = checkout(dir)
    git.(~w(checkout -q -b feature/tax --track origin/main))
    assert Head.context(dir, "feature/tax") == :cut_from_base

    # Pushed under its own name to a fork only: looked up there, as a fork's.
    git.(~w(remote add fork git@github.com:me/shop.git))
    git.(~w(update-ref refs/remotes/fork/feature/tax HEAD))

    assert %{head: "feature/tax", remote: "fork", repository: "me/shop", cross?: true} =
             Head.context(dir, "feature/tax")

    # On origin too: origin is preferred.
    git.(~w(update-ref refs/remotes/origin/feature/tax HEAD))
    assert %{remote: "origin", cross?: false} = Head.context(dir, "feature/tax")
  end

  # Upstream #30563: git writes remote "." for a branch made with `--track develop`.
  test "a branch tracking a local branch is looked up by its own name", %{tmp_dir: dir} do
    git = checkout(dir)
    git.(~w(branch develop))
    git.(~w(update-ref refs/remotes/origin/develop develop))
    git.(~w(checkout -q -b feature/cart --track develop))
    assert Head.context(dir, "feature/cart") == :unpublished

    git.(~w(update-ref refs/remotes/origin/feature/cart HEAD))

    assert %{head: "feature/cart", remote: "origin", cross?: false} =
             Head.context(dir, "feature/cart")
  end

  # Upstream #22861. The MC records the base of a worktree it cuts, without its remote;
  # `gh` and people write either form.
  test "a branch tracking the base recorded for it has no head of its own", %{tmp_dir: dir} do
    git = checkout(dir)
    git.(~w(update-ref refs/remotes/origin/dev HEAD))
    git.(~w(checkout -q -b feature/cart --track origin/dev))
    assert %{head: "dev", remote: "origin"} = Head.context(dir, "feature/cart")

    for base <- ~w(dev origin/dev) do
      git.(["config", "branch.feature/cart.gh-merge-base", base])
      assert Head.context(dir, "feature/cart") == :cut_from_base
    end

    git.(~w(update-ref refs/remotes/origin/feature/cart HEAD))
    assert %{head: "feature/cart", remote: "origin"} = Head.context(dir, "feature/cart")
  end

  # A fork's pull request from its own "dev", checked out, with "dev" its base here.
  test "a fork's branch named as the base is still the branch's head", %{tmp_dir: dir} do
    git = checkout(dir)
    git.(~w(remote add fork git@github.com:me/shop.git))
    git.(~w(update-ref refs/remotes/fork/dev HEAD))
    git.(~w(checkout -q -b pr-5 --track fork/dev))
    git.(~w(config branch.pr-5.gh-merge-base dev))

    assert %{head: "dev", remote: "fork", repository: "me/shop", cross?: true} =
             Head.context(dir, "pr-5")
  end

  test "a branch tracking another name is looked up by that name", %{tmp_dir: dir} do
    git = checkout(dir)
    git.(~w(checkout -q -b local-tax))
    git.(~w(config branch.local-tax.remote origin))
    git.(~w(config branch.local-tax.merge refs/heads/feature/tax))

    assert %{head: "feature/tax", remote: "origin", cross?: false} =
             Head.context(dir, "local-tax")
  end

  test "a fork's pull request is the branch's only when the branch is on that fork" do
    own = %{head: "patch-1", remote: "origin", repository: "acme/shop", cross?: false}
    fork = %{head: "patch-1", remote: "fork", repository: "me/shop", cross?: true}
    theirs = %{"headRef" => "patch-1", "crossRepository" => true, "headOwner" => "someone"}
    mine = %{"headRef" => "patch-1", "crossRepository" => true, "headOwner" => "Me"}
    same_repo = %{"headRef" => "patch-1", "crossRepository" => false}

    refute Head.matches?(theirs, own)
    refute Head.matches?(theirs, fork)
    assert Head.matches?(mine, fork)
    assert Head.matches?(same_repo, own)
    refute Head.matches?(same_repo, fork)
    refute Head.matches?(%{same_repo | "headRef" => "patch-2"}, own)
  end
end
