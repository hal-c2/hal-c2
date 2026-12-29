defmodule HalC2.Steps.SourceControl.PullRequestRouting do
  @moduledoc """
  Steps for `features/source-control/pull-request-routing.feature`. The scenario's
  MC is the remote environment (`context.remote`); its fake `gh` is signed in as
  one account at a time, each with its own token.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.PullRequests.Sync
  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.Test.TokenClis

  @accounts %{"octocat" => 583_231, "hubot" => 480_938, "monalisa" => 7}

  step "{string} has the GitHub CLI signed in as {string}", %{args: [remote, login]} = context do
    assert remote == context.remote
    context |> World.github_project("acme/shop") |> sign_in(login)
  end

  step "{string} is now signed in as {string}", %{args: [remote, login]} = context do
    assert remote == context.remote
    sign_in(context, login)
  end

  step "{string} has no project on {string}", %{args: [remote, host]} = context do
    assert remote == context.remote
    # A project that is not on GitHub, and a gh that is signed in all the same.
    context = context |> World.create_project("notes") |> sign_in("octocat")

    refute Enum.any?(
             Map.values(context.projects),
             &String.contains?(World.git!(&1.root, ~w(remote -v)), host)
           )

    context
  end

  step "a client asks {string} who it is on {string}", %{args: [remote, host]} = context do
    assert remote == context.remote
    {reply, context} = World.call(context, "pullRequests.routingIdentity", %{"host" => host})
    Map.put(context, :reply, reply)
  end

  step "{string} answers with the account id and login of {string}",
       %{args: [_remote, login]} = context do
    assert {:ok, identity} = context.reply

    assert identity == %{
             "accountId" => "#{@accounts[login]}",
             "viewer" => login,
             "host" => "github.com",
             "provider" => "github"
           }

    context
  end

  step "the answer is that the provider is unsupported there", context do
    assert {:error, _,
            %{"_tag" => "PullRequestUnavailableError", "reason" => "provider-unsupported"}} =
             context.reply

    assert World.cli_calls(context, "api user") == []
    context
  end

  step "the client expects {string} to act as the account of {string}",
       %{args: [remote, login]} = context do
    context =
      context
      |> World.github_project("acme/shop")
      |> sign_in(login)
      |> Shared.open_pull_request(42)

    {reply, context} =
      World.call(context, "pullRequests.routingIdentity", %{"host" => "github.com"})

    assert {:ok, %{"accountId" => id, "viewer" => ^login}} = reply
    assert remote == context.remote
    Map.put(context, :expected_account, id)
  end

  step "the client merges a pull request through {string}", %{args: [remote]} = context do
    assert remote == context.remote

    input =
      context
      |> Shared.pr_ref()
      |> Map.merge(%{
        "host" => "github.com",
        "expectedAccountId" => context.expected_account,
        "action" => "merge",
        "mergeMethod" => "merge"
      })

    {reply, context} = World.call(context, "pullRequests.runAction", input)
    Map.put(context, :reply, reply)
  end

  step "the merge is refused with {string}", %{args: [message]} = context do
    assert World.failure(context) == message
    assert World.cli_calls(context, "pr merge") == []
    context
  end

  step "{string} verified its GitHub account {int} minutes ago",
       %{args: [remote, minutes]} = context do
    assert remote == context.remote
    context = context |> World.github_project("acme/shop") |> sign_in("octocat")
    fingerprint = :crypto.hash(:sha256, token("octocat")) |> Base.encode16(case: :lower)
    at = System.monotonic_time(:millisecond) - minutes * 60_000
    identity = %{"id" => "#{@accounts["octocat"]}", "login" => "octocat"}
    # The MC's clock cannot be moved, so the verification is dated back where it is held.
    HalC2.PersistentTerm.put({HalC2.PullRequests.Identities, :held}, %{
      {"github", "github.com", fingerprint} => {at, identity}
    })

    Map.put(context, :believed, identity)
  end

  step "the answer comes without asking GitHub again", context do
    assert {:ok, %{"accountId" => id, "viewer" => login}} = context.reply
    assert %{"id" => ^id, "login" => ^login} = context.believed
    assert World.cli_calls(context, "api user") == []
    # Only the local token was read, to know the account had not changed.
    assert [_] = World.cli_calls(context, "auth token")
    context
  end

  step "a client asks for pull request {int} of {string} on {string}",
       %{args: [number, repository, host]} = context do
    {reply, context} =
      World.call(context, "pullRequests.detail", %{
        "host" => host,
        "repository" => repository,
        "number" => number
      })

    Map.put(context, :reply, reply)
  end

  step "the GitHub CLI of {string} answers without a login or an account id",
       %{args: [remote]} = context do
    assert remote == context.remote

    context
    |> World.github_project("acme/shop")
    |> World.cli_rules([
      %{"args" => ["auth token"], "stdout" => token("octocat") <> "\n"},
      %{"args" => ["api user"], "stdout" => %{}}
    ])
  end

  # Commands a pinned credential must not reach: another host by `--hostname`, by
  # `--repo host/owner/name`, by an address, and by naming none.
  @off_host %{
    "asks another host by name" => ~w(api user --hostname ghe.example.test),
    "names a repository on another host" => ~w(pr view 42 --repo ghe.example.test/acme/shop),
    "fetches an address on another host" =>
      ~w(pr view https://ghe.example.test/acme/shop/pull/42),
    "names no host at all" => ~w(api user)
  }

  step "{string} verified its account on {string}", %{args: [remote, host]} = context do
    assert remote == context.remote
    context = context |> World.github_project("acme/shop") |> sign_in("octocat")

    {reply, context} = World.call(context, "pullRequests.routingIdentity", %{"host" => host})
    assert {:ok, %{"viewer" => "octocat"}} = reply
    assert HalC2.GitHub.token(context.cwd, host) == token("octocat")
    Map.put(context, :pin, {host, token("octocat")})
  end

  step ~r/^a GitHub command is run for that account that (?<command>.+)$/,
       %{args: [command]} = context do
    args = Map.fetch!(@off_host, command)
    {host, token} = context.pin
    started = length(World.cli_calls(context))
    reply = HalC2.GitHub.pinned(host, token, fn -> HalC2.GitHub.gh(context.cwd, args) end)
    Map.merge(context, %{reply: reply, started: started})
  end

  step "the command is refused before the GitHub CLI is started", context do
    assert {:error,
            {:failed, "The GitHub command does not target the verified credential's host."}} =
             context.reply

    assert length(World.cli_calls(context)) == context.started
    context
  end

  step "the credential appears nowhere in the error", context do
    {_host, token} = context.pin
    refute inspect(context.reply) =~ token
    context
  end

  step "the client merges a pull request on {string} through {string}",
       %{args: [host, remote]} = context do
    assert remote == context.remote

    input = %{
      "host" => host,
      "repository" => "acme/shop",
      "number" => 42,
      "expectedAccountId" => context.expected_account,
      "action" => "merge",
      "mergeMethod" => "merge"
    }

    started = World.cli_calls(context)
    {reply, context} = World.call(context, "pullRequests.runAction", input)
    # No host was asked anything, the one the account is on included.
    assert World.cli_calls(context) == started
    Map.put(context, :reply, reply)
  end

  @self_hosted "github.acme.dev"

  # The self-hosted one has a project of the same name, so only its host tells it apart.
  step "{string} verified one account on {string} and another on a self-hosted GitHub",
       %{args: [remote, host]} = context do
    assert remote == context.remote

    context =
      context
      |> World.github_project("acme/shop")
      |> Shared.open_pull_request(42)
      |> World.gh_sign_in_enterprise(@self_hosted)
      |> World.create_project("shop-inside")

    %{root: root} = World.project(context, "shop-inside")
    World.git!(root, ["remote", "add", "origin", "git@#{@self_hosted}:acme/shop.git"])

    accounts = %{host => "octocat", @self_hosted => "hubot"}

    context =
      for {host, login} <- accounts, reduce: context, do: (acc -> sign_in(acc, login, host))

    accounts =
      Map.new(accounts, fn {host, login} ->
        {reply, _} = World.call(context, "pullRequests.routingIdentity", %{"host" => host})
        assert {:ok, %{"accountId" => id, "viewer" => ^login}} = reply
        {host, %{id: id, token: token(login)}}
      end)

    Map.put(context, :accounts, accounts)
  end

  # Each host answers only once the other one was asked too, so the two reads overlap.
  step "both accounts' reads run at the same moment", context do
    for name <- ~w(GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN),
        do: World.put_os_env(name, "ambient")

    context = meet(context, Map.keys(context.accounts))
    started = length(World.cli_calls(context))

    {ids, client} =
      Enum.map_reduce(context.accounts, World.client(context), fn {host, account}, client ->
        id = System.unique_integer([:positive])

        ref = %{
          "host" => host,
          "repository" => "acme/shop",
          "number" => 42,
          "expectedAccountId" => account.id
        }

        {id, Mc.rpc(client, context.mc.environment, id, "pullRequests.detail", ref)}
      end)

    {frames, client} = Mc.await_all(client, Enum.map(ids, &Mc.reply?/1))

    context
    |> World.put_client("default", client)
    |> Map.merge(%{replies: frames, started: started})
  end

  step "each read runs with only its own account's credential", context do
    for frame <- context.replies,
        do: assert(%{"t" => "rpc.result", "result" => %{"number" => 42}} = frame)

    for {host, %{token: token}} <- context.accounts do
      assert [_ | _] = calls = pinned_calls(context, host)
      assert Enum.any?(calls, &(Enum.take(&1["args"], 2) == ["api", "graphql"]))
      for call <- calls, do: assert({call["args"], call["ghHost"]} == {call["args"], host})
      for call <- calls, do: assert({call["args"], held(call)} == {call["args"], [token]})
    end

    context
  end

  # `gh` prefers a variable of the environment to the account it is signed in as.
  step "neither account's credential is overridden by one set in the environment", context do
    for host <- Map.keys(context.accounts), call <- pinned_calls(context, host) do
      refute "ambient" in held(call)
    end

    context
  end

  # The calls for `host` since the reads started, but the reading of its sign-in.
  defp pinned_calls(context, host) do
    context
    |> World.cli_calls("--hostname #{host}")
    |> Enum.filter(&(&1 in Enum.drop(World.cli_calls(context), context.started)))
    |> Enum.reject(&(Enum.take(&1["args"], 2) == ["auth", "token"]))
  end

  defp held(call), do: Enum.uniq([call["ghToken"], call["ghEnterpriseToken"]])

  # The pull request is answered on each of the two `hosts` by the rule that answers it
  # now, once both were asked for it.
  defp meet(context, [one, other]) do
    dir = Mc.tmp_dir(context.mc, "meet")
    [first, second] = for name <- ~w(first second), do: Path.join(dir, name)
    for fifo <- [first, second], do: {_, 0} = System.cmd("mkfifo", [fifo])
    rules = context.cli.rules |> File.read!() |> JSON.decode!()
    rule = Enum.find(rules, &("viewerCanUpdateBranch" in (&1["stdin"] || [])))

    World.cli_rules(
      context,
      for {host, mine, theirs} <- [{one, first, second}, {other, second, first}] do
        Map.merge(rule, %{
          "args" => ["api graphql --hostname #{host}"],
          "run" => "cat #{sh(mine)} > /dev/null & echo > #{sh(theirs)}; wait"
        })
      end
    )
  end

  step "the project {string} has its remote on {string}, a host no hosting tool recognises",
       %{args: [title, host]} = context do
    context =
      context
      |> World.create_project(title)
      |> World.fake_cli(~w(gh glab tea az))
      |> World.capture_log()

    %{root: root} = World.project(context, title)
    World.git!(root, ["remote", "add", "origin", "git@#{host}:acme/#{title}.git"])
    World.git!(root, ~w(checkout -q -b feature/tax))
    # Pushed: an unpublished branch has no pull request to ask for.
    World.git!(root, ~w(update-ref refs/remotes/origin/feature/tax HEAD))
    Map.put(context, :cwd, root)
  end

  step "the status of {string} is refreshed", %{args: [title]} = context do
    root = World.project(context, title).root
    {reply, context} = World.call(context, "vcs.refreshStatus", %{"cwd" => root})
    Map.put(context, :reply, reply)
  end

  step "{string} has no pull requests", %{args: [title]} = context do
    assert {:ok, %{"refName" => "feature/tax", "pr" => nil}} = context.reply

    id = World.project(context, title).id

    {list, context} =
      World.call!(context, "pullRequests.list", %{"projectIds" => [id], "state" => "open"})

    assert {[], []} == {list["entries"], list["errors"]}
    context
  end

  step "no failed pull request lookup is logged", context do
    refute World.logged(context) =~ ~r/pull request/i
    context
  end

  # Both servers hold a login, and the environment a token, which is gitlab.com's.
  step "the project {string} has {string} on {string} and {string} on {string}",
       %{args: [title, one, host, other, elsewhere]} = context do
    context = context |> World.create_project(title) |> World.fake_cli(["glab"])
    %{root: root} = World.project(context, title)
    World.git!(root, ["remote", "add", one, "git@#{host}:acme/#{title}.git"])
    World.git!(root, ["remote", "add", other, "git@#{elsewhere}:acme/#{title}.git"])
    TokenClis.configure(Path.dirname(context.cli.log), "glab", [host, elsewhere])
    World.put_os_env("GITLAB_HOST", elsewhere)
    World.put_os_env("GITLAB_TOKEN", "ambient")
    Map.put(context, :shop, title)
  end

  @head "5f1d2c0a9e8b7c6d5e4f3a2b1c0d9e8f7a6b5c4d"

  step "merge request {int} was found on {string}", %{args: [number, host]} = context do
    path = "projects/acme%2F#{context.shop}/merge_requests/#{number}"

    context
    |> World.cli_rules([
      %{
        "cmd" => "glab",
        "args" => ["api #{path}/merge", "--method PUT"],
        "stdout" => %{"iid" => number, "state" => "merged"}
      },
      %{
        "cmd" => "glab",
        "args" => ["api #{path}"],
        "stdout" => %{
          "iid" => number,
          "title" => "Add the tax table",
          "state" => "opened",
          "sha" => @head,
          "web_url" => "https://#{host}/acme/#{context.shop}/-/merge_requests/#{number}",
          "user" => %{"can_merge" => true}
        }
      }
    ])
    |> Map.put(:merge_request, path)
  end

  step "the user merges merge request {int}", %{args: [number]} = context do
    ref = %{
      "projectId" => World.project(context, context.shop).id,
      "repository" => "acme/#{context.shop}",
      "number" => number
    }

    {detail, context} = World.call!(context, "pullRequests.detail", ref)
    assert %{"number" => ^number, "viewerPermissions" => %{"actions" => actions}} = detail
    assert "merge" in actions

    merge = Map.merge(ref, %{"action" => "merge", "mergeMethod" => "merge"})
    {_, context} = World.call!(context, "pullRequests.runAction", merge)
    context
  end

  # glab takes a token of the environment before its own login for the server.
  step "the read and the merge go to {string} with its own credential",
       %{args: [host]} = context do
    calls = World.cli_calls(context, context.merge_request)
    assert [_ | _] = Enum.reject(calls, &("PUT" in &1["args"]))
    assert [merge] = Enum.filter(calls, &("PUT" in &1["args"]))
    assert %{"sha" => @head} = JSON.decode!(merge["stdin"])

    for call <- calls do
      assert {call["args"], host, false} ==
               {call["args"], call["gitlabHost"], call["gitlabTokenSet"]}
    end

    context
  end

  step "{string} is asked nothing, even when the environment names it as the GitLab host",
       %{args: [host]} = context do
    assert System.get_env("GITLAB_HOST") == host
    # Whether glab holds a login is read from its files, which asks no host.
    asked = Enum.reject(World.cli_calls(context), &match?(["config" | _], &1["args"]))
    assert asked != []
    for call <- asked, do: refute({call["args"], call["gitlabHost"]} == {call["args"], host})
    context
  end

  # --- a state told by another environment (`HalC2.PullRequests.Sync.told/1`) ---------
  # The scenario's MC is the local environment here, whose thread links the pull request;
  # what a client read through the remote one reaches it as `pullRequests.reportState`.

  step "the settled thread {string} on the local environment links pull request {int}, last seen open",
       %{args: [thread, number]} = context do
    context = context |> github_says(number, "OPEN") |> linking(thread, number)
    {:ok, _} = thread_command(context, thread, "thread.settle", %{})
    # The sync goes by the rows, which follow the thread.
    World.await_row(World.thread_id(context, thread), &(&1["settledOverride"] == "settled"))
    context
  end

  step "pull request {int} has since been closed", %{args: [number]} = context do
    context = github_says(context, number, "CLOSED")
    # Nothing here asks GitHub about a settled thread's pull request.
    :ok = Sync.sweep()
    assert {state_reads(context), link_state(context)} == {0, "open"}
    context
  end

  step "the user opens it and it is read through {string}", %{args: [remote]} = context do
    assert remote == context.remote
    gate = Shared.gate(context, "PullRequestSummaries")
    context |> tell("closed") |> Map.put(:gate, gate)
  end

  step "the local environment is told {string} saw it closed", %{args: [remote]} = context do
    assert remote == context.remote
    assert {:ok, nil} = context.reply
    context
  end

  step "it reads pull request {int} from GitHub itself before changing {string}'s link",
       %{args: [42, thread]} = context do
    # GitHub is asked, and has not answered yet.
    {"\n", 0} = System.cmd("cat", [context.gate.started])
    assert {thread, link_state(context)} == {context.linking, "open"}
    :ok = Shared.release(context.gate)
    synced()
    assert {state_reads(context), link_state(context)} == {1, "closed"}
    context
  end

  # All three are drawn from the thread's row.
  step "{string}'s tab, sidebar badge and tooltip show it closed",
       %{args: [thread]} = context do
    World.await_row(
      World.thread_id(context, thread),
      &match?([%{"snapshot" => %{"state" => "closed"}}], &1["pullRequests"])
    )

    context
  end

  step "{string} told the local environment that pull request {int} is closed two minutes ago",
       %{args: [remote, number]} = context do
    assert remote == context.remote
    context = context |> github_says(number, "OPEN") |> linking("t1", number) |> tell("closed")
    synced()
    assert {state_reads(context), link_state(context)} == {1, "open"}

    :sys.replace_state(Sync, fn state ->
      %{state | told: Map.new(state.told, fn {said, at} -> {said, at - 2 * 60_000} end)}
    end)

    context
  end

  step "{string} tells it the same again", %{args: [remote]} = context do
    assert remote == context.remote
    context |> tell("closed") |> tap(fn _ -> synced() end)
  end

  step "the local environment does not read pull request {int} from GitHub again",
       %{args: [42]} = context do
    assert {:ok, nil} = context.reply
    assert state_reads(context) == 1
    context
  end

  step "pull request {int} is open on GitHub", %{args: [number]} = context do
    context |> github_says(number, "OPEN") |> linking("t1", number)
  end

  step "{string} tells the local environment that pull request {int} is merged",
       %{args: [remote, 42]} = context do
    assert remote == context.remote
    context |> tell("merged") |> tap(fn _ -> synced() end)
  end

  step "the local environment reads pull request {int} from GitHub once",
       %{args: [42]} = context do
    assert {:ok, nil} = context.reply
    assert state_reads(context) == 1
    context
  end

  step "the thread's link still shows it open", context do
    assert link_state(context) == "open"
    context
  end

  # The local environment's thread, linking the pull request it last saw open.
  defp linking(context, thread, number) do
    context = World.create_thread(context, thread, "acme/shop")
    url = "https://github.com/acme/shop/pull/#{number}"
    context = Map.merge(context, %{linking: thread, linked: number})

    {:ok, _} =
      thread_command(context, thread, "thread.pull-request.link", %{
        "url" => url,
        "source" => "manual"
      })

    {:ok, _} =
      thread_command(context, thread, "thread.pull-request-link.sync", %{
        "snapshot" => %{"state" => "open", "title" => "Add the tax table"},
        "stack" => nil
      })

    World.await_row(
      World.thread_id(context, thread),
      &match?([%{"snapshot" => %{"state" => "open"}}], &1["pullRequests"])
    )

    Mc.ensure({Sync, interval: nil})
    context
  end

  defp thread_command(context, thread, type, fields) do
    %{"type" => type, "threadId" => World.thread_id(context, thread)}
    |> Map.merge(%{"host" => "github.com", "repository" => "acme/shop"})
    |> Map.merge(%{"number" => context.linked})
    |> Map.merge(fields)
    |> HalC2.Orchestration.dispatch()
  end

  defp github_says(context, number, state) do
    context =
      if context[:cwd], do: context, else: World.github_project(context, "acme/shop")

    World.cli_rules(context, [
      %{"args" => ["stacks?pull_request="], "stdout" => []},
      %{
        "args" => ["api graphql"],
        "stdin" => ["PullRequestSummaries"],
        "viewer" => "monalisa",
        "summaries" => %{
          "acme/shop##{number}" => %{
            "number" => number,
            "title" => "Add the tax table",
            "url" => "https://github.com/acme/shop/pull/#{number}",
            "state" => state,
            "isDraft" => false,
            "headRefName" => "feature/tax",
            "baseRefName" => "main",
            "updatedAt" => "2026-12-01T10:00:00Z",
            "closedAt" => if(state == "CLOSED", do: World.iso_from_now(-60_000)),
            "author" => %{"login" => "octocat"}
          }
        }
      }
    ])
  end

  defp tell(context, state) do
    said = %{"host" => "github.com", "repository" => "acme/shop", "number" => context.linked}
    said = Map.put(said, "state", state)
    {reply, context} = World.call(context, "pullRequests.reportState", said)
    Map.put(context, :reply, reply)
  end

  # What was told, then the read it asked for, if any.
  defp synced, do: for(_ <- 1..2, do: :sys.get_state(Sync, :infinity))

  defp state_reads(context),
    do: Enum.count(World.cli_calls(context), &((&1["stdin"] || "") =~ "PullRequestSummaries"))

  defp link_state(context) do
    [link] = World.thread(context, context.linking)["pullRequests"]
    link["snapshot"]["state"]
  end

  defp token(login), do: "gho_#{login}_token"

  # On `host` alone when one is given.
  defp sign_in(context, login, host \\ nil) do
    on = if host, do: ["--hostname #{host}"], else: []

    World.cli_rules(context, [
      %{"args" => ["auth token" | on], "stdout" => token(login) <> "\n"},
      %{"args" => ["api user" | on], "stdout" => %{"id" => @accounts[login], "login" => login}}
    ])
  end
end
