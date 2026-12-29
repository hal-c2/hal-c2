defmodule HalC2.Steps.SourceControl.PullRequestReads do
  @moduledoc """
  Steps for the scenarios on what the MC remembers of its pull request reads
  (`HalC2.PullRequests.Reads`), in `features/source-control/pull-request-list.feature` and
  `pull-request-review.feature`.

  `context.remembered` is what the scenario reads (`read/2`) and `context.asked` how many
  calls the fake GitHub had answered when it was last read; a read that comes from memory
  makes none. Time is the MC's pull request clock (`Shared.clock_at/2`).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.PullRequests.{Reads, SavedReads}
  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.{CallTrace, Fifo, Mc}
  alias HalC2.Test.Mc.World

  @commit "c0ffee0000000000000000000000000000000001"
  @patch """
  diff --git a/src/cart.ts b/src/cart.ts
  index 1111111..2222222 100644
  --- a/src/cart.ts
  +++ b/src/cart.ts
  @@ -1 +1 @@
  -const tax = 0;
  +const tax = 1;
  """

  # --- what is remembered, and for how long ------------------------------------------------

  step ~r/^the MC read (?<what>.+) of pull request (?<number>\d+) (?<age>\d+) (?<unit>seconds|minutes) ago$/,
       %{args: [what, number, age, unit]} = context do
    ms = String.to_integer(age) * if(unit == "minutes", do: 60_000, else: 1_000)

    context
    |> shop(String.to_integer(number))
    |> Shared.clock_at(0)
    |> remember(what)
    |> Shared.clock_at(ms)
  end

  step ~r/^a client asks for (?<what>.+) of pull request (?<number>\d+) again$/,
       %{args: [what, _number]} = context do
    assert context.remembered == what
    ask_again(context)
  end

  step "the host is asked again", context do
    assert Shared.host_calls(context) > context.asked
    assert {:ok, _} = context.reply
    context
  end

  step "the host failed to answer a read of pull request {int}", %{args: [number]} = context do
    context = context |> shop(number) |> Shared.clock_at(0)
    working = File.read!(context.cli.rules)
    context = failing(context)
    {reply, context} = read(context, "its details and checks")
    assert {:error, _, _} = reply
    File.write!(context.cli.rules, working)

    Map.merge(context, %{remembered: "its details and checks", asked: Shared.host_calls(context)})
  end

  step "a client asks for it again a moment later", context do
    context |> Shared.clock_at(1_000) |> ask_again()
  end

  step "the host is asked again instead of repeating the failure", context do
    assert Shared.host_calls(context) > context.asked
    assert {:ok, [%{"number" => 42} | _]} = context.reply
    context
  end

  step "pull request {int} was read successfully a minute ago", %{args: [number]} = context do
    context = context |> shop(number) |> Shared.clock_at(0)
    first = Shared.pr_detail!(context)
    context |> Shared.clock_at(60_000) |> Map.put(:first, first)
  end

  step "GitHub now fails when asked about it", context do
    context = failing(context)
    Map.put(context, :asked, Shared.host_calls(context))
  end

  step "the last good answer is shown", context do
    assert Shared.host_calls(context) > context.asked, "GitHub was not asked"
    assert context.detail == context.first
    context
  end

  # --- one read for everyone who asks ------------------------------------------------------

  step "three clients ask for the detail of pull request {int} at once",
       %{args: [number]} = context do
    context = shop(context, number)
    gate = Shared.gate(context, "viewerCanUpdateBranch")
    # A client's question reaches the reads as one `take`: three seen, all three wait.
    CallTrace.calls(
      {Reads, :handle_call, 3},
      [[{:take, :_, :_, :_}, :_, :_]],
      Process.whereis(Reads)
    )

    waiting =
      for name <- ~w(first second third) do
        id = System.unique_integer([:positive])
        ref = Shared.pr_ref(context)
        client = World.client(context, name)
        {id, Mc.rpc(client, context.mc.environment, id, "pullRequests.detail", ref)}
      end

    Map.merge(context, %{gate: gate, waiting: waiting})
  end

  @doc "\"the MC reads it\" once every client of `context.waiting` waits on the same read."
  def read_for_all(context) do
    Fifo.read!(context.gate.started)

    for _ <- context.waiting do
      assert_receive {:trace, _, :call, {Reads, :handle_call, [{:take, key, _, _}, _, _]}}, 10_000
      assert elem(key, 4) == :detail
    end

    Shared.release(context.gate)
    context
  end

  step "GitHub is asked once and all three clients get the answer", context do
    for {id, client} <- context.waiting do
      {frame, _client} = Mc.await(client, Mc.reply?(id))
      assert %{"t" => "rpc.result", "result" => %{"title" => "Add the tax table"}} = frame
    end

    assert [_] = detail_reads(context)
    context
  end

  # --- what makes a remembered read stale --------------------------------------------------

  @details_diff_checks ["its details and checks", "its diff"]

  step "the MC remembers the details, diff and checks of pull request {int}",
       %{args: [number]} = context do
    context = context |> shop(number) |> Shared.clock_at(0)

    for what <- @details_diff_checks, reduce: context do
      context ->
        # The second read shows the first is remembered.
        context = context |> remember(what) |> ask_again()

        assert Shared.host_calls(context) == context.asked
        context
    end
  end

  step "the user comments on pull request {int}", %{args: [number]} = context do
    ref = Map.put(Shared.pr_ref(context), "body", "Looks good")
    assert ref["number"] == number
    {reply, context} = World.call(context, "pullRequests.comment", ref)
    assert {:ok, _} = reply
    context
  end

  step "the next read of pull request {int} asks the host", context do
    for what <- @details_diff_checks, reduce: context do
      context ->
        before = Shared.host_calls(context)
        {{:ok, _}, context} = read(context, what)
        assert Shared.host_calls(context) > before, "#{what} came from memory"
        context
    end
  end

  step "projects {string} and {string} both have cached pull request listings",
       %{args: titles} = context do
    context = Shared.clock_at(context, 0)

    for title <- titles, reduce: context do
      context ->
        context = World.create_project(context, title)
        root = World.project(context, title).root
        bare = World.github_remote(context, root, "acme/#{title}")

        context =
          context
          # Both are pushed to later, so they share one folder of remotes.
          |> Map.put(:fake_remotes, bare |> Path.dirname() |> Path.dirname())
          |> World.create_thread(title, title)
          |> World.cli_rules(listing_rule("acme/#{title}", [1]))

        assert listed(context, title) == {[1], 1}
        # Listed again, it comes from memory.
        assert listed(context, title) == {[1], 0}
        context
    end
    |> Map.put(:listed_titles, titles)
  end

  step "an agent turn finishes in {string}", %{args: [title]} = context do
    World.run_turn(context, title, "hello")
  end

  step "only {string}'s pull request listings are invalidated and {string}'s cache stays warm",
       %{args: [stale, warm]} = context do
    assert listed(context, warm) == {[1], 0}
    assert listed(context, stale) == {[1], 1}
    assert listed(context, stale) == {[1], 0}
    context
  end

  # Another pull request is open on the host by the time the branch is pushed.
  step "a branch is pushed", context do
    [title | _] = context.listed_titles
    root = World.project(context, title).root
    World.git!(root, ~w(checkout -q -b feature/tax))
    World.commit!(root, %{"tax.txt" => "1\n"}, "Add the tax")
    context = World.cli_rules(context, listing_rule("acme/#{title}", [2, 1]))
    assert listed(context, title) == {[1], 0}
    {events, context} = World.git_action(context, root, "push")
    assert %{"kind" => "action_finished"} = List.last(events)
    context
  end

  step "cached pull request listings refresh so newly opened pull requests appear", context do
    [title | _] = context.listed_titles
    assert listed(context, title) == {[2, 1], 1}
    context
  end

  step "the diff of pull request {int} was read a moment ago", %{args: [number]} = context do
    context
    |> shop(number)
    |> Shared.clock_at(0)
    |> remember("its diff")
    |> Shared.clock_at(1_000)
  end

  step "the next read of the diff comes without asking the host", context do
    assert {:ok, _} = context.reply
    before = Shared.host_calls(context)
    {reply, context} = read(context, "its diff")
    assert reply == {:ok, context.first}
    assert Shared.host_calls(context) == before
    context
  end

  step "a page of the diff of pull request {int} is larger than the MC keeps",
       %{args: [number]} = context do
    context = context |> shop(number) |> Shared.clock_at(0)
    line = "+" <> String.duplicate("x", 99) <> "\n"

    long =
      "diff --git a/big.txt b/big.txt\n@@ -0,0 +1,12000 @@\n" <> String.duplicate(line, 12_000)

    World.cli_rules(context, %{"args" => ["pr diff #{number}"], "stdout" => long})
  end

  step "a client reads that page twice", context do
    {pages, context} =
      Enum.map_reduce(1..2, context, fn _, context ->
        before = Shared.host_calls(context)
        {{:ok, page}, context} = read(context, "its diff")
        {{page, Shared.host_calls(context) - before}, context}
      end)

    Map.put(context, :pages, pages)
  end

  step "both answers carry the whole page", context do
    assert [{%{"patch" => patch}, _}, {%{"patch" => patch}, _}] = context.pages
    assert patch |> String.split("\n") |> Enum.count(&String.starts_with?(&1, "+x")) == 12_000
    context
  end

  step "the host is asked both times", context do
    assert [{_, 1}, {_, 1}] = context.pages
    context
  end

  # --- across a restart ----------------------------------------------------------------

  step "the MC read pull request {int} a few seconds ago", %{args: [number]} = context do
    context |> saving() |> remembered_before(number)
  end

  step "a client asks for pull request {int}", %{args: [number]} = context do
    context = shop(context, number)
    before = Shared.host_calls(context)
    {reply, context} = read(context, "its details and checks")
    Map.merge(context, %{reply: reply, calls: Shared.host_calls(context) - before})
  end

  step "the MC's folder for remembered pull request reads cannot be used", context do
    context = context |> saving() |> Shared.clock_at(0)
    lock_folder()
    context
  end

  step "the answer is read and remembered in memory only", context do
    assert {:ok, first} = context.reply
    assert context.calls > 0
    context = Map.put(context, :first, first)
    assert {0, context} = calls_of_a_read(context)

    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    {calls, context} = calls_of_a_read(context)
    assert calls > 0, "it came back from the folder"
    context
  end

  # An earlier MC left its reads, and this one can neither remove them nor note that it has
  # read them, so what it forgets might be read by the next.
  step "the MC cannot record that pull request {int} changed", %{args: [number]} = context do
    context = context |> saving() |> remembered_before(number)

    mc =
      Mc.restart(context.mc, fn ->
        lock_folder()
        World.put_app_env(:store_hook, {__MODULE__, :refuse_note, []})
      end)

    %{context | mc: mc, clients: %{}}
  end

  @doc "A `:store_hook` under which no note (`HalC2.Store.change_metas/2`) can be changed."
  def refuse_note(:change_meta, _key), do: raise("the disk is read-only")
  def refuse_note(_stage, _id), do: :ok

  step "reads of pull requests go to the host instead of being remembered", context do
    for _ <- 1..2, reduce: context do
      context ->
        {calls, context} = calls_of_a_read(context)
        assert calls > 0, "it came from memory"
        context
    end
  end

  # The scenarios' MC keeps what it read for its next start, as only these need.
  defp saving(context) do
    World.put_app_env(:save_pull_request_reads, true)
    context
  end

  defp remembered_before(context, number) do
    context
    |> shop(number)
    |> Shared.clock_at(0)
    |> remember("its details and checks")
    |> Shared.clock_at(5_000)
  end

  defp calls_of_a_read(context) do
    before = Shared.host_calls(context)
    {reply, context} = read(context, "its details and checks")
    {Shared.host_calls(context) - before, Map.put(context, :reply, reply)}
  end

  # A folder that takes no file, nor gives up the one in it.
  defp lock_folder do
    dir = SavedReads.dir()
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "other"), "")
    File.chmod!(dir, 0o500)
    ExUnit.Callbacks.on_exit(fn -> File.chmod(dir, 0o700) end)
  end

  # --- summaries ---------------------------------------------------------------------------

  step "the details of pull request {int} were read a moment ago", %{args: [number]} = context do
    context =
      context
      |> shop(number, %{
        "isDraft" => true,
        "reviewDecision" => "CHANGES_REQUESTED",
        "commits" => Shared.pr_commits([%{"status" => "COMPLETED", "conclusion" => "FAILURE"}])
      })
      |> Shared.clock_at(0)

    detail = Shared.pr_detail!(context)

    context
    |> Shared.clock_at(1_000)
    |> Map.merge(%{first: detail, asked: Shared.host_calls(context)})
  end

  step "a client asks for the summary of pull request {int}", %{args: [number]} = context do
    assert number == context.pr_number
    {reply, context} = World.call(context, "pullRequests.summary", Shared.pr_ref(context))
    Map.put(context, :reply, reply)
  end

  step "the summary carries the title, draft flag, line counts, mergeability, review decision and checks of those details",
       context do
    assert {:ok, summary} = context.reply

    assert %{
             "title" => "Add the tax table",
             "isDraft" => true,
             "additions" => 10,
             "deletions" => 2,
             "mergeability" => "mergeable",
             "reviewDecision" => "changes-requested",
             "checksState" => "failing"
           } = summary

    for field <- ~w(title isDraft additions deletions mergeability),
        do: assert(summary[field] == context.first[field])

    context
  end

  step "the host is not asked again", context do
    assert Shared.host_calls(context) == context.asked
    context
  end

  step "the MC holds a summary of pull request {int} updated at 10:05",
       %{args: [number]} = context do
    context = context |> shop(number, updated("10:05", "Newer")) |> Shared.clock_at(0)

    context =
      World.cli_rules(context, %{
        "args" => ["pr view #{number}"],
        "stdout" => Shared.gh_pr("acme/shop", number, updated("10:05", "Newer"))
      })

    {reply, context} = World.call(context, "pullRequests.summary", Shared.pr_ref(context))
    assert {:ok, %{"title" => "Newer"}} = reply
    context
  end

  step "details of pull request {int} updated at 10:00 arrive late",
       %{args: [number]} = context do
    assert number == context.pr_number
    context = Shared.reshape_pr(context, updated("10:00", "Older"))
    assert %{"title" => "Older"} = Shared.pr_detail!(context)
    Map.put(context, :asked, Shared.host_calls(context))
  end

  step "the summary still shows the 10:05 state", context do
    {reply, context} = World.call(context, "pullRequests.summary", Shared.pr_ref(context))
    assert {:ok, %{"title" => "Newer", "updatedAt" => "2026-09-02T10:05:00Z"}} = reply
    assert Shared.host_calls(context) == context.asked, "the summary was read again"
    context
  end

  # The thread's work ended an hour before the merge, so the merge settles it.
  step "the MC saw pull request {int} merge a moment ago", %{args: [number]} = context do
    now = World.iso_from_now(0)

    context =
      shop(context, number, %{
        "state" => "MERGED",
        "mergedAt" => now,
        "closedAt" => now,
        "updatedAt" => now
      })

    assert %{"state" => "merged"} = Shared.pr_detail!(context)
    Map.put(context, :asked, Shared.host_calls(context))
  end

  step "a client asks for its state to settle a thread", context do
    Mc.ensure(HalC2.Settings)

    {settings, version} = HalC2.Settings.get()
    on = Map.put(settings, "sidebarAutoSettleOnMerge", true)
    {:ok, _} = HalC2.Settings.put(on, version)

    worked = World.iso_from_now(-60 * 60_000)

    context =
      context
      |> World.create_thread("work", "acme/shop")
      |> World.patch_thread("work", %{
        "createdAt" => worked,
        "branch" => "feature/#{context.pr_number}",
        "branchPullRequest" =>
          context
          |> Shared.pr_ref()
          |> Map.put("url", "https://github.com/acme/shop/pull/#{context.pr_number}")
      })
      |> World.add_message("work", "user", "Ship it", worked)

    World.await_row(World.thread_id(context, "work"), &(&1["branchPullRequest"] != nil))
    Mc.ensure({HalC2.Orchestration.Settlement, interval: nil})
    :ok = HalC2.Orchestration.Settlement.sweep()
    context
  end

  step "it is answered as merged without asking the host", context do
    World.await_row(World.thread_id(context, "work"), &(&1["settledOverride"] == "settled"))

    summaries =
      for call <- World.cli_calls(context, "api graphql"),
          call["stdin"] =~ "PullRequestSummaries",
          do: call

    assert summaries == []
    assert [_] = detail_reads(context)
    context
  end

  # --- helpers -----------------------------------------------------------------------------

  # Pull request `number` of "acme/shop" on the fake GitHub, with a diff, commits and files.
  # A scenario whose Background opened it already keeps its own.
  defp shop(context, number, fields \\ %{}) do
    context =
      if context[:pr_number] == number,
        do: context,
        else:
          context
          |> Map.put(:pr_repository, "acme/shop")
          |> Shared.open_pull_request(number, fields)

    World.cli_rules(context, [
      %{"args" => ["pr comment #{number}"], "stdout" => ""},
      %{"args" => ["pr diff #{number}"], "stdout" => @patch},
      %{"args" => ["pulls/#{number}/commits?"], "stdout" => [@commit]},
      %{
        "args" => ["repos/acme/shop/commits/#{@commit}?"],
        "stdout" => [
          %{
            "filename" => "src/cart.ts",
            "status" => "modified",
            "additions" => 1,
            "deletions" => 1,
            "patch" => "@@ -1 +1 @@\n-const tax = 0;\n+const tax = 1;"
          }
        ]
      },
      %{
        "args" => ["api graphql"],
        "stdin" => ["viewerViewedState"],
        "stdout" => %{
          "data" => %{
            "repository" => %{
              "pullRequest" => %{
                "files" => %{
                  "pageInfo" => %{"hasNextPage" => false},
                  "nodes" => [%{"path" => "src/cart.ts", "viewerViewedState" => "VIEWED"}]
                }
              }
            }
          }
        }
      }
    ])
  end

  defp updated(time, title), do: %{"updatedAt" => "2026-09-02T#{time}:00Z", "title" => title}

  # Reads `what` (as the scenarios name it) the first time, from the host.
  defp remember(context, what) do
    before = Shared.host_calls(context)
    {reply, context} = read(context, what)
    assert {:ok, first} = reply
    assert Shared.host_calls(context) > before, "#{what} was not read from the host"
    Map.merge(context, %{remembered: what, first: first, asked: Shared.host_calls(context)})
  end

  defp ask_again(context) do
    {reply, context} = read(context, context.remembered)
    Map.put(context, :reply, reply)
  end

  @doc "What a client reads as `what`: `{{:ok, answers}, context}`, or its first refusal."
  def read(context, "its details and checks"),
    do: calls(context, ["pullRequests.detail", "pullRequests.checks"], Shared.pr_ref(context))

  def read(context, "the list of the project's pull requests") do
    input = %{"projectId" => World.project(context, "acme/shop").id, "state" => "open"}
    calls(context, ["pullRequests.list"], input)
  end

  def read(context, "which of its files the user has viewed"),
    do: calls(context, ["pullRequests.filesViewed"], Shared.pr_ref(context))

  def read(context, "its diff"), do: post_diff(context, Shared.pr_ref(context))

  def read(context, "the diff of one of its commits"),
    do: post_diff(context, Map.put(Shared.pr_ref(context), "commit", @commit))

  defp calls(context, methods, input) do
    Enum.reduce_while(methods, {{:ok, []}, context}, fn method, {{:ok, answers}, context} ->
      case World.call(context, method, input) do
        {{:ok, answer}, context} -> {:cont, {{:ok, answers ++ [answer]}, context}}
        {refused, context} -> {:halt, {refused, context}}
      end
    end)
  end

  defp post_diff(context, input) do
    assert {200, answer} = World.http_post(context, "/api/pull-requests/diff", input)
    {{:ok, answer}, context}
  end

  # Every read of GitHub fails from now on, as when it cannot be reached.
  defp failing(context) do
    World.cli_rules(context, %{
      "args" => ["api graphql"],
      "stderr" => "gh: Bad Gateway (HTTP 502)\n",
      "exit" => 1
    })
  end

  defp detail_reads(context),
    do:
      Enum.filter(
        World.cli_calls(context, "api graphql"),
        &(&1["stdin"] =~ "viewerCanUpdateBranch")
      )

  defp listing_rule(repository, numbers) do
    %{
      "repository" => repository,
      "stdin" => ["query PullRequestList"],
      "pulls" => for(number <- numbers, do: Shared.gh_pr(repository, number))
    }
  end

  # The open pull requests of a project, and how many listings GitHub was sent for them.
  defp listed(context, title) do
    before = length(World.pull_listings(context))
    input = %{"projectId" => World.project(context, title).id, "state" => "open"}
    {{:ok, %{"entries" => entries}}, _} = World.call(context, "pullRequests.list", input)
    {Enum.map(entries, & &1["number"]), length(World.pull_listings(context)) - before}
  end
end
