defmodule HalC2.PullRequestBranchesTest do
  use ExUnit.Case, async: false

  alias HalC2.PullRequests.Branches

  test "a read under way when its checkout is forgotten answers its callers but is not kept" do
    test = self()

    fetch = fn _cwd, _branch ->
      send(test, {:fetching, self()})

      receive do
        {:answer, answer} -> answer
      end
    end

    start_supervised!({Branches, fetch: fetch})
    reader = Task.async(fn -> Branches.lookup("/a", "x") end)
    assert_receive {:fetching, first}
    :ok = Branches.forget("/a")
    send(first, {:answer, {:ok, %{"number" => 1, "state" => "merged"}}})
    assert {{:ok, %{"number" => 1}}, true} = Task.await(reader)

    reader = Task.async(fn -> Branches.lookup("/a", "x") end)
    assert_receive {:fetching, second}
    send(second, {:answer, {:ok, nil}})
    assert {{:ok, nil}, true} = Task.await(reader)
  end

  test "a change forgets the pull request held for a checkout whose remote host is not gh's" do
    url = "https://github.com/O/R/pull/7"
    fetch = fn _cwd, _branch -> {:ok, %{"number" => 7, "state" => "open", "url" => url}} end
    start_supervised!({Branches, fetch: fetch})

    assert {_, true} = Branches.lookup("/a", "x")
    assert {_, false} = Branches.lookup("/a", "x")
    # An `ssh://git@ssh.github.com:443/o/r.git` remote names another host than gh's URL.
    :ok = Branches.forget_pull_request("o/r", 7)
    assert {_, true} = Branches.lookup("/a", "x")
  end

  test "pooled look-up reads open pull requests once and falls back only when absent" do
    test = self()

    open_pulls = [
      %{
        "number" => 1,
        "state" => "open",
        "headRef" => "feat/a",
        "crossRepository" => false,
        "url" => "https://github.com/acme/app/pull/1"
      },
      %{
        "number" => 2,
        "state" => "open",
        "headRef" => "feat/b",
        "crossRepository" => false,
        "url" => "https://github.com/acme/app/pull/2"
      },
      %{
        "number" => 99,
        "state" => "open",
        "headRef" => "feat/fork",
        "crossRepository" => true,
        "url" => "https://github.com/acme/app/pull/99"
      }
    ]

    fetch_open = fn cwd, host, repo ->
      send(test, {:open, cwd, host, repo})
      {:ok, %{pulls: open_pulls, complete: true}}
    end

    fetch = fn cwd, branch ->
      send(test, {:branch, cwd, branch})

      case branch do
        "feat/merged" ->
          {:ok,
           %{
             "number" => 3,
             "state" => "merged",
             "headRef" => "feat/merged",
             "url" => "https://github.com/acme/app/pull/3"
           }}

        _ ->
          {:ok, nil}
      end
    end

    start_supervised!({Branches, fetch: fetch, fetch_open: fetch_open})

    assert {{:ok, %{"number" => 1}}, true} =
             Branches.lookup_pooled("/wt1", "github.com", "acme/app", "feat/a")

    assert {{:ok, %{"number" => 2}}, false} =
             Branches.lookup_pooled("/wt2", "github.com", "acme/app", "feat/b")

    assert_received {:open, "/wt1", "github.com", "acme/app"}
    refute_received {:open, _, _, _}
    refute_received {:branch, _, _}

    # A branch with no open pull request falls back to its own look-up without re-reading open.
    assert {{:ok, %{"number" => 3, "state" => "merged"}}, true} =
             Branches.lookup_pooled("/wt3", "github.com", "acme/app", "feat/merged")

    assert_received {:branch, "/wt3", "feat/merged"}
    refute_received {:open, _, _, _}

    # A fork's open pull request on the same branch name is skipped and falls back too.
    assert {{:ok, nil}, true} =
             Branches.lookup_pooled("/wt4", "github.com", "acme/app", "feat/fork")

    assert_received {:branch, "/wt4", "feat/fork"}
    refute_received {:open, _, _, _}

    # `fresh: true` asks the branch alone rather than re-reading the repository's whole open list.
    assert {{:ok, nil}, true} =
             Branches.lookup_pooled("/wt1", "github.com", "acme/app", "feat/a", fresh: true)

    assert_received {:branch, "/wt1", "feat/a"}
    refute_received {:open, _, _, _}
  end

  test "pooled look-up returns a pooled error without falling back per branch" do
    test = self()

    fetch_open = fn _cwd, _host, _repo ->
      send(test, :open)
      {:error, {:failed, "offline"}}
    end

    fetch = fn _cwd, branch ->
      send(test, {:branch, branch})
      {:ok, nil}
    end

    start_supervised!({Branches, fetch: fetch, fetch_open: fetch_open})

    assert {{:error, {:failed, "offline"}}, true} =
             Branches.lookup_pooled("/wt1", "github.com", "acme/app", "feat/a")

    assert_received :open
    refute_received {:branch, _}
  end

  test "the last pull request a branch's read found outlasts a failure, for its own head only" do
    test = self()

    pr = %{
      "number" => 7,
      "state" => "open",
      "url" => "https://github.com/o/r/pull/7",
      "headIdentity" => "h1"
    }

    fetch = fn _cwd, _branch ->
      send(test, {:fetching, self()})

      receive do
        {:answer, answer} -> answer
      end
    end

    start_supervised!({Branches, fetch: fetch})

    answer = fn answer ->
      reader = Task.async(fn -> Branches.lookup("/a", "x", fresh: true) end)
      assert_receive {:fetching, pid}
      send(pid, {:answer, answer})
      Task.await(reader)
    end

    answer.({:ok, pr})
    answer.({:error, {:failed, "offline"}})
    :ok = Branches.forget("/a")
    assert Branches.last_known("/a", "x", "h1") == pr
    assert Branches.last_known("/a", "x", "h2") == nil
    assert Branches.last_known("/b", "x", "h1") == nil

    answer.({:ok, nil})
    assert Branches.last_known("/a", "x", "h1") == nil
  end
end
