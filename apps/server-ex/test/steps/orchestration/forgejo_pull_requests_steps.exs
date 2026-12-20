defmodule HalC2.Steps.Orchestration.ForgejoPullRequests do
  @moduledoc """
  Steps for `features/mc/orchestration/forgejo-pull-requests.feature`.

  The project's origin is on codeberg.org, a Forgejo host, and the server is a fake
  (`HalC2.Steps.SourceControl.Shared.forgejo_api/3`) answering from the one pull
  request the scenario keeps in an Agent (`context.forgejo_pr`), signed in as
  "octocat". "The MC reads it" is a sync sweep followed by a wake check of every
  thread, as in `pull_request_wakes_steps.exs`, whose outcome steps ("is not woken",
  "the message says") these scenarios share through `context.heard` and
  `context.wake`.

  The fake also lists the repository's pull requests (the one, or `listed`), and once
  the repository is renamed (`renamed`) answers its old path with a relative 301 to the
  new one.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @host "codeberg.org"
  @busy ~w(preparing starting running waiting queued)

  step "an MC with a project {string} on Forgejo {string}",
       %{args: [title, repository]} = context do
    context = World.create_project(context, title)
    root = World.project(context, title).root

    {_, 0} =
      System.cmd("git", ["remote", "add", "origin", "https://#{@host}/#{repository}.git"],
        cd: root
      )

    # A wake reads the user's switch from the settings and wakes nothing
    # while they cannot say.
    Mc.ensure(HalC2.Settings)
    Mc.ensure({HalC2.PullRequests.Sync, interval: nil})
    Mc.ensure(HalC2.PullRequests.Wakes)

    pr =
      ExUnit.Callbacks.start_supervised!(
        {Agent,
         fn ->
           %{
             repository: repository,
             number: 7,
             state: "open",
             merged: false,
             status: "pending",
             reviews: [],
             comments: [],
             clock: 0,
             branch_deleted: false,
             listed: nil,
             renamed: nil
           }
         end},
        id: :forgejo_pr
      )

    context
    |> Map.merge(%{forgejo_pr: pr, heard: MapSet.new()})
    |> Shared.forgejo_api(routes(pr, repository), @host)
  end

  step ~r/^thread "(?<thread>[^"]+)" in "(?<project>[^"]+)" links Forgejo pull request "(?<pr>[^"]+)", which the MC has read once$/,
       %{args: [thread, project, pr]} = context do
    {repository, number} = parse(pr)

    context = World.named_thread(context, thread, project)

    context =
      World.command(context, %{
        "type" => "thread.pull-request.link",
        "threadId" => World.thread_id(context, thread),
        "host" => @host,
        "repository" => repository,
        "number" => number,
        "url" => "https://#{@host}/#{repository}/pulls/#{number}",
        "source" => "agent"
      })

    assert {:ok, _} = context.reply
    context |> Map.put(:forgejo_ref, {repository, number}) |> read()
  end

  step ~r/^(?<change>.+) and the MC reads it again$/, %{args: [change]} = context do
    Agent.update(context.forgejo_pr, fn pr ->
      pr = %{pr | clock: pr.clock + 1}
      at = at(pr.clock)

      case change do
        "its checks start failing" ->
          %{pr | status: "failure"}

        "a stranger comments" ->
          %{
            pr
            | comments: pr.comments ++ [%{"user" => %{"login" => "stranger"}, "created_at" => at}]
          }

        "collaborator \"maint\" requests changes" ->
          review = %{
            "id" => length(pr.reviews) + 1,
            "user" => %{"login" => "maint"},
            "state" => "REQUEST_CHANGES",
            "submitted_at" => at
          }

          %{pr | reviews: pr.reviews ++ [review]}

        "it is merged" ->
          %{pr | state: "closed", merged: true}
      end
    end)

    read(context)
  end

  step "the MC reads it again", context do
    read(context)
  end

  step "the agent of {string} is woken about {string}", %{args: [thread, summary]} = context do
    wakes =
      context
      |> World.entities(thread, "message")
      |> Enum.filter(&(get_in(&1, ["notification", "source", "kind"]) == "pull_request"))
      |> Enum.reject(&MapSet.member?(context.heard, &1["id"]))

    assert [wake] = wakes
    assert wake["notification"]["summary"] == summary
    context |> Map.update!(:heard, &MapSet.put(&1, wake["id"])) |> Map.put(:wake, wake)
  end

  step "thread {string} shows {string} as open with no stack",
       %{args: [thread, pr]} = context do
    link =
      context
      |> World.thread(thread)
      |> HalC2.Projection.PullRequests.of()
      |> Enum.find(&("#{&1["repository"]}##{&1["number"]}" == pr))

    assert link["snapshot"]["state"] == "open"
    assert link["stack"] == nil
    context
  end

  # --- a deleted branch (upstream #33675) -------------------------------------------

  step "the thread {string} is on the branch of {string}", %{args: [_thread, _pr]} = context do
    git!(root(context), ~w(checkout -q -b fix-cart))
    context
  end

  step "{string} was merged and its branch deleted", %{args: [_pr]} = context do
    Agent.update(context.forgejo_pr, fn pr ->
      %{pr | clock: pr.clock + 1, state: "closed", merged: true, branch_deleted: true}
    end)

    read(context)
  end

  # Its link, and the branch status of the checkout the thread is on.
  step "thread {string} shows {string} as merged", %{args: [thread, pr]} = context do
    assert link(context, thread, pr)["snapshot"]["state"] == "merged"

    ensure_vcs()
    {status, context} = World.call!(context, "vcs.refreshStatus", %{"cwd" => root(context)})
    assert %{"number" => 7, "state" => "merged", "headRef" => "fix-cart"} = status["pr"]
    context
  end

  # --- one list for every branch (upstream #36387) ----------------------------------

  step "a Gitea repository has 120 pull requests and two pushed branches with none",
       context do
    root = root(context)

    for branch <- ~w(left right) do
      git!(root, ["branch", branch])
      git!(root, ["update-ref", "refs/remotes/origin/#{branch}", "HEAD"])
    end

    Agent.update(context.forgejo_pr, fn pr ->
      %{pr | listed: for(n <- 120..1//-1, do: listed(pr.repository, n))}
    end)

    context
  end

  step "the MC looks up both branches together", context do
    Mc.ensure(HalC2.PullRequests.Branches)
    root = root(context)
    before = length(HalC2.Test.FakeHttp.requests(context.forgejo))

    lookups =
      ~w(left right)
      |> Enum.map(fn branch ->
        Task.async(fn -> HalC2.Vcs.branch_pull_request(root, branch) end)
      end)
      |> Task.await_many(30_000)

    Map.merge(context, %{lookups: lookups, requests_before: before})
  end

  # Enough to answer for both: the whole list was read, every page of it, so neither
  # branch's answer rests on the first page alone.
  step "at most four list requests suffice across both lookups", context do
    assert context.lookups == [nil, nil]

    lists =
      context.forgejo
      |> HalC2.Test.FakeHttp.requests()
      |> Enum.drop(context.requests_before)
      |> Enum.filter(&(&1["path"] == "/api/v1/repos/acme/shop/pulls"))

    pages = MapSet.new(lists, &URI.decode_query(&1["query"])["page"])
    assert MapSet.subset?(MapSet.new(~w(1 2 3)), pages), inspect(lists)
    assert length(lists) <= 4, inspect(lists)
    context
  end

  # --- tea's failures (upstream #32244) ---------------------------------------------

  # fj knows no server, so tea answers; the review post is refused with a reason.
  step ~s(a Forgejo host rejects a "tea api" request with an HTTP error message), context do
    keys = Path.join(Mc.tmp_dir(context.mc, "no-fj"), "keys.json")
    File.write!(keys, JSON.encode!(%{"hosts" => %{}, "aliases" => %{}}))
    World.put_app_env(:fj_keys_paths, [keys])

    context
    |> World.fake_cli(["tea"])
    |> World.cli_rules([
      %{
        "cmd" => "tea",
        "args" => ["login list"],
        "stdout" => [
          %{
            "name" => "codeberg",
            "url" => "https://#{@host}",
            "user" => "octocat",
            "default" => "true"
          }
        ]
      },
      %{
        "cmd" => "tea",
        "args" => ["api", "--method POST", "/pulls/7/reviews"],
        "stderr" => "HTTP/1.1 422 Unprocessable Entity\n",
        "stdout" => %{"message" => "the pull request is locked"}
      },
      %{
        "cmd" => "tea",
        "args" => ["api", "/api/v1/user"],
        "stderr" => "HTTP/1.1 200 OK\n",
        "stdout" => %{"login" => "octocat"}
      },
      %{
        "cmd" => "tea",
        "args" => ["api", "/pulls/7/reviews"],
        "stderr" => "HTTP/1.1 200 OK\n",
        "stdout" => []
      }
    ])
  end

  step "the MC performs that pull request operation against the Forgejo host", context do
    reply =
      HalC2.PullRequests.plugin_handle("submitReview", %{
        "projectId" => World.project(context, "shop").id,
        "repository" => "acme/shop",
        "number" => 7,
        "verdict" => "comment",
        "body" => "Looks right."
      })

    Map.put(context, :reply, reply)
  end

  step "the failure keeps the server error reason instead of a bare exit code", context do
    assert {:error, %{"detail" => detail}} = context.reply
    assert detail =~ "HTTP 422"
    assert detail =~ "the pull request is locked"
    context
  end

  # --- a renamed repository (upstream #32629) ---------------------------------------

  step "a thread is linked to a pull request on a Forgejo repository that was later renamed",
       context do
    assert link(context, "fix", "acme/shop#7")["snapshot"]["state"] == "open"

    Agent.update(context.forgejo_pr, fn pr ->
      %{pr | clock: pr.clock + 1, state: "closed", merged: true, renamed: "acme/shop-renamed"}
    end)

    context
  end

  # The fake does once the repository is renamed (`answer/3`).
  step "Forgejo answers requests for the old repository path with a 301 redirect to a relative {string} path",
       %{args: ["/api/v1/"]} = context do
    context
  end

  step "the MC syncs the pull request", context do
    read(context)
  end

  step "the MC follows the redirect on the same Forgejo host and updates the pull request status",
       context do
    assert link(context, "fix", "acme/shop#7")["snapshot"]["state"] == "merged"
    requests = HalC2.Test.FakeHttp.requests(context.forgejo)

    for path <- ~w(/api/v1/repos/acme/shop/pulls/7 /api/v1/repos/acme/shop-renamed/pulls/7) do
      assert Enum.any?(
               requests,
               &(&1["path"] == path and &1["authorization"] == "token fj-token")
             ),
             "no signed request for #{path}"
    end

    context
  end

  # --- the host ---------------------------------------------------------------------

  # The repository's routes under its name and under the one it is renamed to.
  defp routes(pr, repository) do
    read = fn key -> fn _conn, pr -> {200, Map.fetch!(pr, key)} end end

    repository_routes = %{
      "collaborators" => fn _conn, _pr -> {200, [%{"login" => "maint"}]} end,
      "pulls" => &list/2,
      "pulls/7" => fn _conn, pr -> {200, pull(pr)} end,
      "pulls/7/reviews" => read.(:reviews),
      "issues/7/comments" => read.(:comments),
      "commits/abc123/status" => fn _conn, pr ->
        {200,
         %{"state" => pr.status, "total_count" => 1, "statuses" => [%{"status" => pr.status}]}}
      end
    }

    for name <- [repository, repository <> "-renamed"],
        {path, answer} <- repository_routes,
        into: %{"/api/v1/user" => {200, %{"login" => "octocat"}}},
        do: {"/api/v1/repos/#{name}/#{path}", &answer(&1, pr, {name, path, answer})}
  end

  # A renamed repository answers its old path with a relative redirect to its new one,
  # as Forgejo does; the new path is not there before the rename.
  defp answer(conn, pr, {name, path, answer}) do
    pr = Agent.get(pr, & &1)

    cond do
      pr.renamed && name == pr.repository ->
        query = if conn.query_string == "", do: "", else: "?" <> conn.query_string

        conn
        |> Plug.Conn.put_resp_header("location", "/api/v1/repos/#{pr.renamed}/#{path}#{query}")
        |> Plug.Conn.send_resp(301, "")

      name != (pr.renamed || pr.repository) ->
        {404, %{"message" => "not found"}}

      true ->
        answer.(conn, pr)
    end
  end

  # The repository's pull requests, a page at a time as Forgejo lists them.
  defp list(conn, pr) do
    query = URI.decode_query(conn.query_string)
    limit = String.to_integer(query["limit"] || "50")
    page = String.to_integer(query["page"] || "1")
    {200, (pr.listed || [pull(pr)]) |> Enum.drop((page - 1) * limit) |> Enum.take(limit)}
  end

  defp listed(repository, n) do
    %{
      "number" => 100 + n,
      "title" => "Change #{n}",
      "html_url" => "https://#{@host}/#{repository}/pulls/#{100 + n}",
      "state" => "open",
      "merged" => false,
      "head" => %{"ref" => "feature-#{n}", "sha" => "f#{n}"},
      "base" => %{"ref" => "main"},
      "updated_at" => "2029-01-01T00:00:00Z"
    }
  end

  defp pull(pr) do
    %{
      "number" => pr.number,
      "title" => "Fix the cart",
      "html_url" => "https://#{@host}/#{pr.repository}/pulls/#{pr.number}",
      "state" => pr.state,
      "merged" => pr.merged,
      "merged_at" => if(pr.merged, do: at(pr.clock)),
      "mergeable" => true,
      "head" => head(pr),
      "base" => %{"ref" => "main", "repo" => %{"owner" => %{"login" => "acme"}}},
      "updated_at" => at(pr.clock),
      "user" => %{"login" => "octocat"}
    }
  end

  # A deleted branch leaves its name in the label and the pull request's own ref.
  defp head(%{branch_deleted: true}),
    do: %{
      "ref" => "refs/pull/7/head",
      "label" => "fix-cart",
      "sha" => "abc123",
      "repo" => %{"full_name" => "acme/shop"}
    }

  defp head(_pr), do: %{"ref" => "fix-cart", "label" => "fix-cart", "sha" => "abc123"}

  defp at(clock), do: "2030-01-01T10:00:#{String.pad_leading("#{clock}", 2, "0")}Z"

  # --- the MC -----------------------------------------------------------------------

  # The second sweep takes the read the first one asked for; then every thread is
  # checked for news on rows that hold what the sync wrote, and every turn a wake
  # started has ended.
  defp read(context) do
    flush(context)
    {repository, number} = context.forgejo_ref
    HalC2.PullRequests.Sync.request(%{"repository" => repository, "number" => number})
    :ok = HalC2.PullRequests.Sync.sweep()
    :ok = HalC2.PullRequests.Sync.sweep()
    flush(context)
    :ok = HalC2.PullRequests.Wakes.sweep()

    for {title, _id} <- context.threads do
      World.await_thread(context, title, fn state ->
        not Enum.any?(StreamState.list(state, "run"), &(&1["status"] in @busy))
      end)
    end

    context
  end

  defp flush(context) do
    for {_title, id} <- context.threads, do: :ok = HalC2.Streams.flush_shell(id)
    :ok = GenServer.call(HalC2.Shell, :sync)
  end

  defp link(context, thread, pr) do
    context
    |> World.thread(thread)
    |> HalC2.Projection.PullRequests.of()
    |> Enum.find(&("#{&1["repository"]}##{&1["number"]}" == pr))
  end

  defp root(context), do: World.project(context, "shop").root

  defp ensure_vcs do
    Mc.ensure({Registry, keys: :unique, name: HalC2.Vcs.Registry})
    Mc.ensure({DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one})
  end

  defp git!(cwd, args) do
    {out, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)
    out
  end

  defp parse(pr) do
    [repository, number] = String.split(pr, "#")
    {repository, String.to_integer(number)}
  end
end
