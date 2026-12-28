defmodule HalC2.SourceControl.ForgejoPullListTest do
  @moduledoc """
  A Forgejo branch's change request matched from the repository's shared pull request
  list (`HalC2.SourceControl.ChangeRequests.for_branch/4`, upstream #36387): which
  checkouts share one read, how long a status waits on it, and that a miss on a list
  that is not whole says nothing of the branch.
  """
  use ExUnit.Case, async: false

  alias HalC2.PullRequests.Branches
  alias HalC2.SourceControl.ChangeRequests
  alias HalC2.Test.FakeHttp

  @moduletag :tmp_dir
  @list "/api/v1/repos/acme/shop/pulls"

  setup %{tmp_dir: tmp} do
    fj = Path.join(tmp, "fj")
    File.write!(fj, "#!/bin/sh\nexit 0\n")
    File.chmod!(fj, 0o755)
    put_app_env(:fj_command, fj)
    put_app_env(:tea_command, Path.join(tmp, "no-tea"))
    start_supervised!(Branches)
    :ok
  end

  # CodeRabbit on #3196: the list was keyed by hostname, so two servers on one host told
  # apart only by their port shared one read and one answer.
  test "servers on one host and different ports each read their own list", %{tmp_dir: tmp} do
    {one, one_log} = FakeHttp.start(%{@list => {200, [pull(1, "feat/x")]}})
    {two, two_log} = FakeHttp.start(%{@list => {200, [pull(2, "feat/x")]}})
    signed_in(tmp, [one, two])

    assert %{"number" => 1} = ChangeRequests.for_branch(nil, remote(one), "feat/x")
    assert %{"number" => 2} = ChangeRequests.for_branch(nil, remote(two), "feat/x")
    assert length(FakeHttp.requests(two_log)) == 1

    # Checkouts of the same server and login still share its one read.
    assert ChangeRequests.for_branch(tmp, remote(one), "feat/y") == nil
    assert length(FakeHttp.requests(one_log)) == 1
  end

  # The list holds every fork's pull requests, and a branch's own may be a fork's.
  test "a branch's pull request is the one from the repository it is in", %{tmp_dir: tmp} do
    from = fn number, repository ->
      number
      |> pull("feat/x")
      |> put_in(["head", "repo"], %{"full_name" => repository})
      |> put_in(["base", "repo"], %{"full_name" => "acme/shop"})
    end

    pulls = [from.(9, "eve/shop"), from.(8, "Kim/shop"), from.(5, "acme/shop")]
    {base, _log} = FakeHttp.start(%{@list => {200, pulls}})
    signed_in(tmp, [base])

    asked = fn head ->
      with %{"number" => number} <-
             ChangeRequests.for_branch(nil, remote(base), "feat/x", head: head),
           do: number
    end

    assert asked.(%{cross?: false, repository: "acme/shop"}) == 5
    assert asked.(nil) == 5
    assert asked.(%{cross?: true, repository: "kim/shop"}) == 8
    assert asked.(%{cross?: true, repository: "lee/shop"}) == nil
  end

  # Review on #3196: the list's key named the login the checkout resolves to, so every
  # read of a held list ran `tea login list` again before looking at what was held.
  test "a held list costs no login lookup, and a hand refresh looks again", %{tmp_dir: tmp} do
    lookups = Path.join(tmp, "lookups")
    keys = Path.join(tmp, "keys.json")
    File.write!(keys, JSON.encode!(%{"hosts" => %{}, "aliases" => %{}}))
    put_app_env(:fj_keys_paths, [keys])
    put_app_env(:fj_command, Path.join(tmp, "no-fj"))

    login =
      JSON.encode!([
        %{
          "name" => "forge",
          "url" => "https://forge.example",
          "user" => "me",
          "default" => "true"
        }
      ])

    tea = Path.join(tmp, "tea")

    File.write!(tea, """
    #!/bin/sh
    if [ "$1 $2" = "login list" ]; then echo x >> '#{lookups}'; echo '#{login}'; exit 0; fi
    printf 'HTTP/1.1 200 OK\\nx-total-count: 1\\n' >&2
    echo '#{JSON.encode!([pull(1, "feat/x")])}'
    """)

    File.chmod!(tea, 0o755)
    put_app_env(:tea_command, tea)
    remote = %{remote("https://forge.example") | host: "forge.example"}
    count = fn -> lookups |> File.read!() |> String.split("\n", trim: true) |> length() end

    assert %{"number" => 1} = ChangeRequests.for_branch(tmp, remote, "feat/x")
    first = count.()

    assert ChangeRequests.for_branch(tmp, remote, "feat/y") == nil
    assert count.() == first

    # A hand refresh looks the login up again before reading the list again.
    assert %{"number" => 1} = ChangeRequests.for_branch(tmp, remote, "feat/x", fresh: :hand)
    assert count.() == 2 * first
  end

  # CodeRabbit on #3196: up to four pages read one after another could outlast the
  # status read's own wait, where one page had before.
  test "a page past the deadline is not waited on: the list is kept, cut short", %{
    tmp_dir: tmp
  } do
    test = self()

    {base, _log} =
      FakeHttp.start(%{
        @list => fn conn ->
          if conn.query_string =~ "page=1" do
            page(conn, [pull(1, "feat/x")], 120)
          else
            send(test, :stalled)

            receive do
              :never -> :ok
            after
              5_000 -> :ok
            end

            {200, []}
          end
        end
      })

    signed_in(tmp, [base])
    # The login is looked up (a `fj whoami`) and held before the clock starts: the wait
    # is the pages'.
    assert {{:ok, _}, true} = Branches.repository_reader(nil, remote(base))
    deadline = System.monotonic_time(:millisecond) + 500
    started = System.monotonic_time(:millisecond)

    assert %{"number" => 1} =
             ChangeRequests.for_branch(nil, remote(base), "feat/x", deadline: deadline)

    assert System.monotonic_time(:millisecond) - started < 2_000
    assert_received :stalled

    # The list held is the cut-short one: a branch it does not name is not known to have none.
    assert ChangeRequests.for_branch(nil, remote(base), "feat/y") == :unknown
  end

  # CodeRabbit on #3196: a page past the deadline was still begun, only not waited on.
  test "no page is begun past the deadline", %{tmp_dir: tmp} do
    {base, log} = FakeHttp.start(%{@list => {200, [pull(1, "feat/x")]}})
    signed_in(tmp, [base])
    deadline = System.monotonic_time(:millisecond) - 1
    tracer = spawn_link(fn -> collect_traces([]) end)

    :erlang.trace(self(), true, [:procs, {:tracer, tracer}])
    assert {:error, {:timeout, _}} = ChangeRequests.forgejo_pulls(nil, remote(base), deadline)
    :erlang.trace(self(), false, [:procs])

    ref = :erlang.trace_delivered(self())
    assert_receive {:trace_delivered, _, ^ref}
    send(tracer, {:report, self()})
    assert_receive {:traces, traces}
    refute Enum.any?(traces, &match?({:trace, _, :spawn, _, _}, &1))
    assert FakeHttp.requests(log) == []
  end

  # CodeRabbit on #3196: a list cut short by a failing later page or by the page cap
  # answered a branch it did not reach as having no pull request.
  test "a miss on a list cut short is unknown, a hit stands", %{tmp_dir: tmp} do
    {failing, _} =
      FakeHttp.start(%{
        @list => fn conn ->
          if conn.query_string =~ "page=1",
            do: page(conn, [pull(1, "feat/x")], 120),
            else: {500, %{"message" => "boom"}}
        end
      })

    {long, long_log} =
      FakeHttp.start(%{
        @list => fn conn ->
          [_, n] = Regex.run(~r/page=(\d+)/, conn.query_string)
          n = String.to_integer(n)
          page(conn, for(i <- 1..50, do: pull(n * 100 + i, "old-#{n}-#{i}")), 250)
        end
      })

    signed_in(tmp, [failing, long])

    assert %{"number" => 1} = ChangeRequests.for_branch(nil, remote(failing), "feat/x")
    assert ChangeRequests.for_branch(nil, remote(failing), "feat/y") == :unknown

    assert %{"number" => 101} = ChangeRequests.for_branch(nil, remote(long), "old-1-1")
    assert ChangeRequests.for_branch(nil, remote(long), "feat/y") == :unknown
    assert length(FakeHttp.requests(long_log)) == 4
  end

  # CodeRabbit on #3196: a first page that failed was held for every reader as "no pull
  # request", and a refresh by hand answered that again without asking Forgejo.
  test "a held failure is unknown, and a hand refresh asks Forgejo past it", %{tmp_dir: tmp} do
    up = :atomics.new(1, [])

    {base, log} =
      FakeHttp.start(%{
        @list => fn _conn ->
          if :atomics.get(up, 1) == 1,
            do: {200, [pull(1, "feat/x")]},
            else: {500, %{"message" => "down"}}
        end
      })

    signed_in(tmp, [base])

    assert ChangeRequests.for_branch(nil, remote(base), "feat/x") == :unknown
    assert ChangeRequests.for_branch(nil, remote(base), "feat/x", fresh: true) == :unknown
    assert length(FakeHttp.requests(log)) == 1

    :atomics.put(up, 1, 1)
    assert %{"number" => 1} = ChangeRequests.for_branch(nil, remote(base), "feat/x", fresh: :hand)
    assert length(FakeHttp.requests(log)) == 2
  end

  # hal-c2#3201: unlike GitHub's, a Forgejo server's rate limit has no gate below the held
  # answer, so a refresh by hand asked a server that had just said to wait.
  test "a hand refresh waits out a rate limit, and asks nothing of the server", %{tmp_dir: tmp} do
    clock = :atomics.new(1, signed: true)
    put_app_env(:github_clock, fn -> :atomics.get(clock, 1) end)
    up = :atomics.new(1, [])

    {base, log} =
      FakeHttp.start(%{
        @list => fn _conn ->
          if :atomics.get(up, 1) == 1,
            do: {200, [pull(1, "feat/x")]},
            else: {429, %{"message" => "slow down"}}
        end
      })

    signed_in(tmp, [base])
    # fj asks the server who it is signed in as when a login is looked up.
    lookups = Path.join(tmp, "lookups")
    File.write!(Path.join(tmp, "fj"), "#!/bin/sh\necho x >> '#{lookups}'\nexit 0\n")
    ask = fn -> ChangeRequests.for_branch(nil, remote(base), "feat/x", fresh: :hand) end

    # Twice, so the wait (40 seconds) outlasts the 30 the look-up's answer is held for.
    assert ask.() == :unknown
    :atomics.add(clock, 1, 20_000)
    assert ask.() == :unknown
    assert length(FakeHttp.requests(log)) == 2
    File.rm!(lookups)

    # The token `fj whoami` last vouched for is believed no more, so a look-up asks again.
    :persistent_term.erase({HalC2.SourceControl.Forgejo, :authenticated})
    :atomics.put(up, 1, 1)
    assert ask.() == :unknown
    # "Refresh pull requests" forgets what is held, but not that the server said to wait.
    Branches.forget()
    :atomics.add(clock, 1, 39_999)
    assert ask.() == :unknown
    assert length(FakeHttp.requests(log)) == 2
    refute File.exists?(lookups)

    :atomics.add(clock, 1, 1)
    assert %{"number" => 1} = ask.()
    assert length(FakeHttp.requests(log)) == 3
  end

  test "branch status keeps the change request it had while the list cannot say", %{
    tmp_dir: tmp
  } do
    up = :atomics.new(1, [])
    :atomics.put(up, 1, 1)

    {base, _log} =
      FakeHttp.start(%{
        @list => fn _conn ->
          if :atomics.get(up, 1) == 1,
            do: {200, [pull(1, "feat/x")]},
            else: {500, %{"message" => "down"}}
        end
      })

    keys = Path.join(tmp, "keys.json")

    File.write!(
      keys,
      JSON.encode!(%{
        "hosts" => %{"codeberg.org" => %{"type" => "Application", "token" => "t"}},
        "aliases" => %{}
      })
    )

    put_app_env(:fj_keys_paths, [keys])
    put_os_env("HAL_C2_FORGEJO_API_BASE_URL", base)

    repo = Path.join(tmp, "repo")
    File.mkdir_p!(repo)
    git!(repo, ~w(init -q -b main))
    File.write!(Path.join(repo, "a.txt"), "one\n")
    git!(repo, ~w(add a.txt))
    git!(repo, ~w(-c user.name=t -c user.email=t@t commit -q -m init))
    git!(repo, ~w(remote add origin https://codeberg.org/acme/shop.git))
    git!(repo, ~w(checkout -q -b feat/x))
    git!(repo, ~w(update-ref refs/remotes/origin/feat/x HEAD))

    assert %{"pr" => %{"number" => 1}} = HalC2.Vcs.remote_status(repo, pr: true)

    :atomics.put(up, 1, 0)
    Branches.forget()
    assert %{"pr" => %{"number" => 1} = pr} = HalC2.Vcs.remote_status(repo, pr: true)
    refute Map.has_key?(pr, "headIdentity")
  end

  defp collect_traces(seen) do
    receive do
      {:report, to} -> send(to, {:traces, Enum.reverse(seen)})
      trace -> collect_traces([trace | seen])
    end
  end

  defp pull(number, branch) do
    %{
      "number" => number,
      "title" => "Change #{number}",
      "html_url" => "https://forge.example/acme/shop/pulls/#{number}",
      "state" => "open",
      "merged" => false,
      "draft" => false,
      "base" => %{"ref" => "main"},
      "head" => %{"ref" => branch},
      "updated_at" => "2026-12-01T10:00:00Z"
    }
  end

  defp page(conn, pulls, total) do
    conn
    |> Plug.Conn.put_resp_header("x-total-count", Integer.to_string(total))
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, JSON.encode!(pulls))
  end

  # fj signed in to each loopback server, each its own login.
  defp signed_in(tmp, bases) do
    hosts =
      Map.new(bases, fn base ->
        {String.replace_prefix(base, "http://", ""), %{"type" => "Application", "token" => "t"}}
      end)

    keys = Path.join(tmp, "keys.json")
    File.write!(keys, JSON.encode!(%{"hosts" => hosts, "aliases" => %{}}))
    put_app_env(:fj_keys_paths, [keys])
  end

  defp remote(base),
    do: %{
      kind: "forgejo",
      host: "127.0.0.1",
      repository: "acme/shop",
      url: base <> "/acme/shop.git"
    }

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end

  defp put_app_env(key, value) do
    previous = Application.get_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)
    on_exit(fn -> Application.put_env(:hal_c2, key, previous) end)
  end

  defp put_os_env(name, value) do
    previous = System.get_env(name)
    System.put_env(name, value)

    on_exit(fn ->
      if previous, do: System.put_env(name, previous), else: System.delete_env(name)
    end)
  end
end
