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

  test "a reader asking past a time does not share a read that began before it" do
    test = self()
    clock = :atomics.new(1, signed: true)
    Application.put_env(:hal_c2, :github_clock, fn -> :atomics.get(clock, 1) end)
    on_exit(fn -> Application.delete_env(:hal_c2, :github_clock) end)

    fetch = fn _cwd, _branch ->
      send(test, {:fetching, self()})

      receive do
        {:answer, answer} -> answer
      end
    end

    start_supervised!({Branches, fetch: fetch})
    :atomics.put(clock, 1, 1_000)
    slow = Task.async(fn -> Branches.lookup("/a", "x") end)
    assert_receive {:fetching, first}

    # The pull request is opened, and a reader asks past it.
    :atomics.put(clock, 1, 2_000)
    since = Branches.now()
    newer = Task.async(fn -> Branches.lookup("/a", "x", fresh: since) end)
    assert_receive {:fetching, second}
    send(second, {:answer, {:ok, %{"number" => 2, "state" => "open"}}})
    assert {{:ok, %{"number" => 2}}, true} = Task.await(newer)

    # The slow read lands last: its caller gets it, and what is held stays the newer one.
    send(first, {:answer, {:ok, nil}})
    assert {{:ok, nil}, true} = Task.await(slow)
    assert {{:ok, %{"number" => 2}}, false} = Branches.lookup("/a", "x", fresh: since)
  end

  # A sweep's read waits its turn behind everyone's (`HalC2.CommandTurns`).
  test "a person does not wait for a sweep's read, and a sweep shares a person's" do
    test = self()

    fetch = fn _cwd, _branch ->
      send(test, {:fetching, self(), HalC2.CommandTurns.background?()})

      receive do
        {:answer, answer} -> answer
      end
    end

    start_supervised!({Branches, fetch: fetch})
    look = fn -> Branches.lookup("/a", "x") end
    sweep = Task.async(fn -> HalC2.CommandTurns.background(look) end)
    assert_receive {:fetching, swept, true}, 5_000

    person = Task.async(look)
    assert_receive {:fetching, asked, false}, 5_000
    again = [Task.async(look), Task.async(fn -> HalC2.CommandTurns.background(look) end)]

    HalC2.Test.StateWait.until(
      Branches,
      &(&1.readers |> Map.values() |> Enum.map(fn readers -> length(readers) end) |> Enum.sum() ==
          4),
      5_000
    )

    send(asked, {:answer, {:ok, %{"number" => 2, "state" => "open"}}})
    for task <- [person | again], do: assert({{:ok, %{"number" => 2}}, true} = Task.await(task))

    # The sweep's own answer came from before: what is held stays the person's.
    send(swept, {:answer, {:ok, nil}})
    assert {{:ok, nil}, true} = Task.await(sweep)
    assert {{:ok, %{"number" => 2}}, false} = look.()
    refute_received {:fetching, _, _}
    assert :sys.get_state(Branches).background == []
  end

  test "a state from before sweeps were told apart, and a call still queued, go on" do
    start_supervised!({Branches, fetch: fn _cwd, branch -> {:ok, %{"number" => branch}} end})
    :sys.replace_state(Branches, &Map.delete(&1, :background))

    assert {{:ok, %{"number" => "x"}}, true} =
             GenServer.call(Branches, {:lookup, {"/a", "x"}, false, "/a"})

    assert {{:ok, %{"number" => "y"}}, true} =
             HalC2.CommandTurns.background(fn -> Branches.lookup("/a", "y") end)
  end

  # The wait the refresh was asked in is over by the time it fails: the automatic reads
  # were due before it ended, and are not put off again.
  test "a hand refresh that fails after the wait it began in holds nothing" do
    test = self()
    clock = :atomics.new(1, signed: true)
    Application.put_env(:hal_c2, :github_clock, fn -> :atomics.get(clock, 1) end)
    on_exit(fn -> Application.delete_env(:hal_c2, :github_clock) end)

    fetch = fn _cwd, _branch ->
      send(test, {:fetching, self()})
      receive do: (:fail -> {:error, {:failed, "offline"}})
    end

    start_supervised!({Branches, fetch: fetch})

    ask = fn fresh, took ->
      reader = Task.async(fn -> Branches.lookup("/a", "x", fresh: fresh) end)
      assert_receive {:fetching, read}
      :atomics.add(clock, 1, took)
      send(read, :fail)
      assert {{:error, _}, true} = Task.await(reader)
    end

    ask.(true, 0)
    :atomics.put(clock, 1, 19_000)
    ask.(:hand, 5_000)
    ask.(true, 0)

    # That automatic read is the second failure in a row, so its wait is the longer one.
    :atomics.add(clock, 1, 39_999)
    assert {{:error, _}, false} = Branches.lookup("/a", "x", fresh: true)
    :atomics.add(clock, 1, 1)
    ask.(true, 0)
  end

  # Nothing below the held answer keeps requests from a Forgejo server, so its rate limit
  # is waited out from when it was given, not from the failure before it.
  test "a rate limit a hand refresh meets on Forgejo is waited out in full" do
    clock = :atomics.new(1, signed: true)
    Application.put_env(:hal_c2, :github_clock, fn -> :atomics.get(clock, 1) end)
    on_exit(fn -> Application.delete_env(:hal_c2, :github_clock) end)
    {:ok, answer} = Agent.start_link(fn -> {:error, {:failed, "offline"}} end)
    limit = {:error, {:rate_limited, "slow down"}}

    start_supervised!(
      {Branches,
       fetch_list: fn _cwd, _remote, _deadline -> Agent.get(answer, & &1) end,
       resolve: fn _cwd, _remote -> Agent.get(answer, & &1) end}
    )

    remote = %{
      kind: "forgejo",
      host: "codeberg.org",
      repository: "o/r",
      url: "https://codeberg.org/o/r.git",
      api: "https://codeberg.org:443",
      login: {:fj, "me"}
    }

    for ask <- [&Branches.repository_pull_requests/3, &Branches.repository_reader/3] do
      Agent.update(answer, fn _ -> {:error, {:failed, "offline"}} end)
      assert {{:error, {:failed, _}}, true} = ask.("/a", remote, [])
      :atomics.add(clock, 1, 19_000)
      Agent.update(answer, fn _ -> limit end)
      assert {^limit, true} = ask.("/a", remote, fresh: :hand)

      :atomics.add(clock, 1, 19_999)
      assert {^limit, false} = ask.("/a", remote, [])
      assert {^limit, false} = ask.("/a", remote, fresh: :hand)
      :atomics.add(clock, 1, 1)
      assert {^limit, true} = ask.("/a", remote, [])
    end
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
    :ok = Branches.forget("/b")
    assert Branches.last_known("/a", "x", "h1") == pr
    assert Branches.last_known("/a", "x", "h2") == nil
    assert Branches.last_known("/b", "x", "h1") == nil

    # A read that finds none forgets what an earlier read found.
    :ok = Branches.forget("/a")
    answer.({:ok, pr})
    answer.({:ok, nil})
    assert Branches.last_known("/a", "x", "h1") == nil
  end

  # A forget means "ask again" (a git action, a hand refresh): the pull request already
  # shown must stay for a host that cannot be reached. Only removing the checkout drops it.
  test "forgetting keeps the last one found, and dropping the checkout does not" do
    pr = %{"number" => 7, "state" => "open", "url" => "https://github.com/o/r/pull/7"}
    found = Map.put(pr, "headIdentity", "h1")

    start_supervised!({Branches, fetch: fn _cwd, _branch -> {:ok, found} end})

    {_, _} = Branches.lookup("/a", "x")
    :ok = Branches.forget("/a")
    :ok = Branches.forget()
    :ok = Branches.forget_pull_request("O/R", 7)
    assert Branches.last_known("/a", "x", "h1") == found

    {_, _} = Branches.lookup("/b", "x")
    :ok = Branches.drop_checkout("/a")
    assert Branches.last_known("/a", "x", "h1") == nil
    assert Branches.last_known("/b", "x", "h1") == found
    # Dropped with what is held: it is asked again.
    assert {_, true} = Branches.lookup("/a", "x")
  end

  # The worktree is gone by the time it is dropped, and the path it was polled under
  # may be spelled another way: through a symlink, with a trailing slash or `..`.
  @tag :tmp_dir
  test "dropping a checkout matches it however its path is spelled", %{tmp_dir: tmp} do
    found = %{"number" => 7, "url" => "https://github.com/o/r/pull/7", "headIdentity" => "h1"}
    real = Path.join(tmp, "real")
    File.mkdir_p!(Path.join(real, "wt"))
    File.ln_s!(real, Path.join(tmp, "link"))
    start_supervised!({Branches, fetch: fn _cwd, _branch -> {:ok, found} end})

    polled = Path.join(tmp, "link/wt")
    {_, _} = Branches.lookup(polled, "x")
    {_, _} = Branches.lookup(polled <> "/", "x")
    {_, _} = Branches.lookup(Path.join(real, "other/../wt"), "y")
    File.rm_rf!(Path.join(real, "wt"))

    :ok = Branches.drop_checkout(Path.join(real, "wt") <> "/")
    assert Branches.last_known(polled, "x", "h1") == nil
    assert Branches.last_known(polled <> "/", "x", "h1") == nil
    assert Branches.last_known(Path.join(real, "other/../wt"), "y", "h1") == nil
  end

  @tag :tmp_dir
  test "a look-up through a symlinked spelling reads the same held entry", %{tmp_dir: tmp} do
    found = %{"number" => 7, "url" => "https://github.com/o/r/pull/7"}
    File.mkdir_p!(Path.join(tmp, "real/wt"))
    File.ln_s!(Path.join(tmp, "real"), Path.join(tmp, "link"))
    start_supervised!({Branches, fetch: fn _cwd, _branch -> {:ok, found} end})

    assert {_, true} = Branches.lookup(Path.join(tmp, "link/wt"), "x")
    assert {_, false} = Branches.lookup(Path.join(tmp, "real/wt") <> "/", "x")
    :ok = Branches.forget(Path.join(tmp, "link/wt"))
    assert {_, true} = Branches.lookup(Path.join(tmp, "real/wt"), "x")
  end

  test "past the cap the oldest last one found goes" do
    found = %{"number" => 7, "url" => "https://github.com/o/r/pull/7", "headIdentity" => "h1"}
    start_supervised!({Branches, known_max: 2, fetch: fn _cwd, _branch -> {:ok, found} end})

    for cwd <- ["/a", "/b", "/a", "/c"], do: Branches.lookup(cwd, "x", fresh: true)

    assert Branches.last_known("/a", "x", "h1") == found
    assert Branches.last_known("/b", "x", "h1") == nil
    assert Branches.last_known("/c", "x", "h1") == found
  end

  # The background status poll matches a branch's open pull request from the
  # repository's list and never reads the branch alone: the match is what is shown
  # while the host cannot be reached.
  test "a pooled match naming the branch's head is kept as the last one found" do
    pull = %{
      "number" => 7,
      "state" => "open",
      "url" => "https://github.com/o/r/pull/7",
      "headRef" => "x",
      "crossRepository" => false
    }

    start_supervised!(
      {Branches,
       fetch: fn _cwd, _branch -> flunk("the branch alone is not asked") end,
       fetch_open: fn _cwd, _host, _repository -> {:ok, %{pulls: [pull], complete: true}} end}
    )

    assert {{:ok, ^pull}, true} = Branches.lookup_pooled("/a", "github.com", "o/r", "x")
    assert Branches.last_known("/a", "x", nil) == nil

    assert {{:ok, ^pull}, false} =
             Branches.lookup_pooled("/a", "github.com", "o/r", "x", identity: "h1")

    assert Branches.last_known("/a", "x", "h1") == Map.put(pull, "headIdentity", "h1")
    assert Branches.last_known("/a", "x", "h2") == nil
  end
end
