defmodule HalC2.Steps.SourceControl.StackedPullRequests do
  @moduledoc """
  Steps for `features/source-control/stacked-pull-requests.feature`. The fake GitHub
  answers a native stack (`context.stack`: its base and layers, bottom first); the
  client reads it with `pullRequests.stack` and hands back the heads it saw, as the
  stack menu does.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Steps.SourceControl.Shared
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @stack_number 7
  @unsupported "This stack action is not supported or has no expected head revision."

  step "the stack onto {string} of pull requests {int}, {int} and {int}, bottom to top",
       %{args: [base, a, b, c]} = context do
    layers = for n <- [a, b, c], do: layer(n)

    context
    |> Shared.open_pull_request(c)
    |> Map.merge(%{stack: %{base: base, layers: layers, number: @stack_number}, rebased: %{}})
    |> answer_stack()
    |> World.cli_rules(%{
      "args" => ["--method PUT", "merge-async"],
      "stdout" => %{"status" => "merged", "details" => %{}}
    })
  end

  # --- reading -------------------------------------------------------------------------

  step "the user asks for the stack of pull request {int}", %{args: [number]} = context do
    ref = %{Shared.pr_ref(context) | "number" => number}
    {reply, context} = World.call(context, "pullRequests.stack", ref)
    assert {:ok, stack} = reply
    Map.merge(context, %{read: stack, reply: reply})
  end

  step "pull request {int} has no stack", %{args: [number]} = context do
    assert number == 42
    assert context.read == nil
    context
  end

  step "GitHub does not offer stacks for {string}", %{args: [_repository]} = context do
    World.cli_rules(context, %{"args" => ["stacks?pull_request="], "stdout" => []})
  end

  step "the layers {int}, {int} and {int} are listed in order with their heads",
       %{args: numbers} = context do
    assert %{"number" => @stack_number, "base" => base, "layers" => layers} = context.read
    assert base == context.stack.base
    assert Enum.map(layers, & &1["number"]) == numbers
    assert Enum.map(layers, & &1["headSha"]) == Enum.map(numbers, &sha("a", &1))
    assert Enum.map(layers, & &1["headBranch"]) == Enum.map(numbers, &"feature/#{&1}")
    context
  end

  # --- merging -------------------------------------------------------------------------

  step "the user merges the stack at pull request {int} by {word}",
       %{args: [number, method]} = context do
    merge(context, number, method)
  end

  step "the user merges the stack at pull request {int}", %{args: [number]} = context do
    merge(context, number, nil)
  end

  step "pull requests {int} and {int} are merged or queued", %{args: [below, target]} = context do
    assert {:ok, _} = context.reply
    # GitHub merges a layer together with the open layers below it in one request.
    assert [call] = World.cli_calls(context, "merge-async")
    assert Enum.join(call["args"], " ") =~ "repos/acme/shop/pulls/#{target}/merge-async"
    body = JSON.decode!(call["stdin"])
    assert body["sha"] == sha("a", target)
    assert body["merge_method"] == context.merge_method

    assert Enum.map(context.sent_heads, & &1["number"]) == [below, target]
    context
  end

  step "pull request {int} stays open", %{args: [number]} = context do
    assert World.cli_calls(context, "pulls/#{number}/") == []
    assert World.cli_calls(context, "pr merge #{number}") == []
    assert World.cli_calls(context, "pr close #{number}") == []
    context
  end

  step "someone pushed to pull request {int} after the user read the stack",
       %{args: [number]} = context do
    {stack, context} = read_stack(context, context.pr_number)
    heads = for l <- stack["layers"], do: Map.take(l, ["number", "headSha"])

    context
    |> Map.put(:seen_heads, heads)
    |> update_layer(number, &%{&1 | sha: sha("c", number)})
  end

  step "the merge is refused and nothing is merged", context do
    assert World.failure(context) == "The stack changed. Refresh it before trying again."
    assert World.cli_calls(context, "merge-async") == []
    assert World.cli_calls(context, "pr merge") == []
    context
  end

  step "a stack merge is asked for without the layers' heads", context do
    run(context, %{"action" => "merge", "mergeMethod" => "merge"}, nil)
  end

  step "it is refused with {string}", %{args: [message]} = context do
    if is_function(context[:refused_with], 2) do
      context.refused_with.(context, message)
    else
      assert World.failure(context) == message
      assert World.cli_calls(context, "merge-async") == []
      context
    end
  end

  # --- rebasing ------------------------------------------------------------------------

  step "the user rebases the stack", context do
    checkout = checkout(context)

    {heads, context} =
      case context[:seen_heads] do
        nil ->
          {stack, context} = read_stack(context, context.pr_number)
          open = Enum.filter(stack["layers"], &(&1["state"] == "open"))
          {for(l <- open, do: Map.take(l, ["number", "headSha"])), context}

        seen ->
          {seen, context}
      end

    context
    |> run(%{"action" => "update-branch", "updateMethod" => "rebase"}, heads)
    |> Map.put(:checkout, checkout)
  end

  step "the user rebases the stack from pull request {int}", %{args: [number]} = context do
    {stack, context} = read_stack(context, number)
    heads = for l <- stack["layers"], do: Map.take(l, ["number", "headSha"])

    context
    |> Map.put(:pr_number, number)
    |> run(%{"action" => "update-branch", "updateMethod" => "rebase"}, heads)
  end

  step "it is refused because the stack no longer matches", context do
    assert World.failure(context) == "The stack changed. Refresh it before trying again."
    context
  end

  step "nothing is rebased", context do
    assert rebases(context) == []
    context
  end

  step "the user updates the stack's branches by merge", context do
    {stack, context} = read_stack(context, context.pr_number)
    heads = for l <- stack["layers"], do: Map.take(l, ["number", "headSha"])
    run(context, %{"action" => "update-branch", "updateMethod" => "merge"}, heads)
  end

  step "the action is refused", context do
    assert World.failure(context) == @unsupported
    assert rebases(context) == []
    context
  end

  step "{int}, {int} and {int} are rebased in that order onto {string} on GitHub",
       %{args: [a, b, c, base]} = context do
    assert {:ok, _} = context.reply
    assert context.stack.base == base

    assert rebases(context) ==
             for(n <- [a, b, c], do: %{"id" => "PR_#{n}", "sha" => sha("a", n)})

    context
  end

  step "the local checkout is not touched", context do
    assert checkout(context) == context.checkout
    context
  end

  step "rebasing pull request {int} will conflict", %{args: [number]} = context do
    context |> Map.put(:conflict, number) |> answer_stack()
  end

  step "{int} and {int} stay rebased", %{args: [a, b]} = context do
    assert {:error, _, _} = context.reply
    # Every layer was asked for; the ones before the conflict are not undone.
    assert [%{"id" => first}, %{"id" => second}, %{"id" => failed}] = rebases(context)
    assert [first, second] == ["PR_#{a}", "PR_#{b}"]
    assert failed == "PR_#{context.conflict}"
    context
  end

  step "the user is told how many layers finished before the failure", context do
    assert World.failure(context) ==
             "Stack rebase stopped at PR ##{context.conflict} after 2 layers. " <>
               "Earlier updates remain on GitHub; resolve the failing layer before retrying."

    context
  end

  # --- merge answers and layer states ---------------------------------------------------

  defp merge_async(context, put_answer, poll_answer \\ nil) do
    context = merge_clock(context)

    rules = [
      %{"args" => ["--method PUT", "merge-async"], "stdout" => put_answer}
      | if(poll_answer,
          do: [%{"args" => ["merge-async/job-1"], "stdout" => poll_answer}],
          else: []
        )
    ]

    World.cli_rules(context, rules)
  end

  # The merge's clock, which moves only as the merge waits. Each wait is kept with how
  # often GitHub had been asked how the merge stands by then.
  defp merge_clock(context) do
    now = :counters.new(1, [])
    {:ok, waits} = Agent.start_link(fn -> [] end)

    World.put_app_env(:stack_merge_clock, fn
      :now ->
        :counters.get(now, 1)

      {:wait, ms} ->
        asked = length(World.cli_calls(context, "merge-async/job-1"))
        Agent.update(waits, &[{ms, asked} | &1])
        :counters.add(now, 1, ms)
    end)

    Map.put(context, :merge_waits, fn -> Agent.get(waits, &Enum.reverse/1) end)
  end

  step "GitHub reports the stack merge as pending", context do
    pending = %{"status" => "pending", "details" => %{"uuid" => "job-1"}}
    merge_async(context, pending, pending)
  end

  step "the MC asks GitHub again after one second, then two, four and eight", context do
    # One wait before each time GitHub is asked.
    assert [{1_000, 0}, {2_000, 1}, {4_000, 2}, {8_000, 3} | _] = context.merge_waits.()
    context
  end

  step "it never waits more than ten seconds between asks", context do
    waits = for {ms, _asked} <- context.merge_waits.(), do: ms
    assert Enum.max(waits) == 10_000
    # Asked a last time when the five minutes are over, and not after.
    assert Enum.sum(waits) == 5 * 60_000
    assert length(World.cli_calls(context, "merge-async/job-1")) == length(waits)
    assert World.failure(context) =~ "The merge is still running on GitHub."
    context
  end

  step "GitHub is asked once to merge pull request {int} by squash at the head the user reviewed",
       %{args: [number]} = context do
    assert {:ok, _} = context.reply
    assert [call] = World.cli_calls(context, "merge-async")
    assert Enum.join(call["args"], " ") =~ "repos/acme/shop/pulls/#{number}/merge-async"
    body = JSON.decode!(call["stdin"])
    assert body["sha"] == sha("a", number)
    assert body["merge_method"] == "squash"
    context
  end

  step "the layers below it are merged by that one request", context do
    assert World.cli_calls(context, "pr merge") == []
    assert Enum.map(context.sent_heads, & &1["number"]) == [41, 42, 43]
    context
  end

  step "GitHub's merge queue accepts the stack merge", context do
    merge_async(context, %{"status" => "enqueued", "details" => %{}})
  end

  step "the stack merge is accepted as submitted", context do
    assert {:ok, _} = context.reply
    assert [_] = World.cli_calls(context, "merge-async")
    context
  end

  step "the MC does not claim the layers are merged yet", context do
    {stack, context} = read_stack(context, context.pr_number)
    assert Enum.all?(stack["layers"], &(&1["state"] == "open"))
    context
  end

  step "GitHub accepts the stack merge and later reports that it failed", context do
    merge_async(
      context,
      %{"status" => "pending", "details" => %{"uuid" => "job-1"}},
      %{"status" => "failed", "details" => %{}}
    )
  end

  step "no layer is reported as merged", context do
    assert {:error, _, _} = context.reply
    context
  end

  step "GitHub is still working on the stack merge after five minutes", context do
    pending = %{"status" => "pending", "details" => %{"uuid" => "job-1"}}
    merge_async(context, pending, pending)
  end

  step "the MC stops polling instead of waiting without limit", context do
    assert {:error, _, _} = context.reply
    # The merge was asked for and its status polled, then the MC gave up polling.
    assert [_ | _] = World.cli_calls(context, "merge-async/job-1")
    assert context.merge_waits.() |> Enum.map(&elem(&1, 0)) |> Enum.sum() == 5 * 60_000
    context
  end

  step "GitHub answers a stack action with something the MC cannot read", context do
    merge_async(context, %{"status" => "surprise", "details" => %{}})
  end

  step "nothing is changed", context do
    assert {:error, _, _} = context.reply
    assert World.cli_calls(context, "pr merge") == []
    assert rebases(context) == []
    context
  end

  step "nothing is merged", context do
    assert World.cli_calls(context, "merge-async") == []
    assert World.cli_calls(context, "pr merge") == []
    context
  end

  step "the stack also has draft pull requests {int} and {int} above pull request {int}",
       %{args: [a, b, _below]} = context do
    layers = context.stack.layers ++ [%{layer(a) | draft: true}, %{layer(b) | draft: true}]
    context |> put_in([:stack, :layers], layers) |> answer_stack()
  end

  step "pull requests {int}, {int} and {int} are merged", %{args: numbers} = context do
    assert {:ok, _} = context.reply
    assert [_] = World.cli_calls(context, "merge-async")
    assert Enum.map(context.sent_heads, & &1["number"]) == numbers
    context
  end

  step "pull requests {int} and {int} stay open", %{args: numbers} = context do
    for n <- numbers do
      assert World.cli_calls(context, "pulls/#{n}/") == []
      assert World.cli_calls(context, "pr merge #{n}") == []
    end

    context
  end

  step "pull request {int} is already merged", %{args: [number]} = context do
    update_layer(context, number, &%{&1 | state: "closed", merged_at: "2026-09-20T00:00:00Z"})
  end

  step "pull request {int} was squash-merged into {string} and {int} and {int} are still open",
       %{args: [merged, _base, a, b]} = context do
    context =
      update_layer(context, merged, &%{&1 | state: "closed", merged_at: "2026-09-20T00:00:00Z"})

    assert Enum.all?([a, b], fn n ->
             Enum.find(context.stack.layers, &(&1.number == n)).state == "open"
           end)

    context
  end

  step "{int} and {int} are rebased onto {string} without {int}'s own commits",
       %{args: [a, b, base, merged]} = context do
    assert {:ok, _} = context.reply
    # The stack the MC read for the rebase is based where the scenario says.
    {stack, _context} = read_stack(context, a)
    assert stack["base"] == base

    # GitHub replays the commits; what the MC controls is which layers it asks
    # to rebase, in which order, pinning each layer's own head (`rebases/1` also
    # asserts REBASE). The merged layer is never sent an update, so its commits
    # are not replayed under either open layer.
    sent = rebases(context)
    assert sent == for(n <- [a, b], do: %{"id" => "PR_#{n}", "sha" => sha("a", n)})
    refute Enum.any?(sent, &(&1["id"] == "PR_#{merged}"))
    context
  end

  step "no conflict is reported", context do
    assert {:ok, _} = context.reply
    context
  end

  step "GitHub refuses to rebase pull request {int}", %{args: [number]} = context do
    context |> Map.put(:conflict, number) |> answer_stack()
  end

  step ~r/^pull request (?<number>\d+) comes from a fork whose owner (?<allows>allows|does not allow) maintainer updates$/,
       %{args: [number, allows]} = context do
    number = String.to_integer(number)

    context
    |> Map.put(:fork_layer, number)
    |> update_layer(number, &%{&1 | maintainer: allows == "allows", permission: "READ"})
  end

  step "the user has no write access to that fork", context do
    update_layer(context, context.fork_layer, &%{&1 | permission: "READ"})
  end

  step "no layer is rebased, including the ones below pull request {int}",
       %{args: [_number]} = context do
    assert rebases(context) == []
    context
  end

  step "pull request {int} is rebased with the other layers", %{args: [number]} = context do
    assert {:ok, _} = context.reply
    assert List.last(rebases(context))["id"] == "PR_#{number}"
    assert length(rebases(context)) == 3
    context
  end

  step "pull request {int} is already up to date with {string}",
       %{args: [number, _base]} = context do
    update_layer(context, number, &%{&1 | behind: 0})
  end

  step "pull request {int} is not rebased again", %{args: [number]} = context do
    refute Enum.any?(rebases(context), &(&1["id"] == "PR_#{number}"))
    context
  end

  step "pull requests {int} and {int} are rebased", %{args: numbers} = context do
    assert {:ok, _} = context.reply
    assert Enum.map(rebases(context), & &1["id"]) == Enum.map(numbers, &"PR_#{&1}")
    context
  end

  step "someone pushes to pull request {int} while the stack is being rebased",
       %{args: [number]} = context do
    context |> Map.put(:moved, %{number => sha("c", number)}) |> answer_stack()
  end

  step "the rebase stops at pull request {int} without rebasing the pushed revision",
       %{args: [number]} = context do
    assert {:error, _, _} = context.reply
    assert Enum.map(rebases(context), & &1["id"]) == ["PR_41", "PR_42"]
    assert number == 43
    context
  end

  step "someone pushes to pull request {int} after it was rebased but before pull request {int} was",
       %{args: [moved, _next]} = context do
    context |> Map.put(:moved_processed, moved) |> answer_stack()
  end

  step "pull request {int} is not rebased onto the new revision", %{args: [number]} = context do
    assert {:error, _, _} = context.reply
    refute Enum.any?(rebases(context), &(&1["id"] == "PR_#{number}"))
    context
  end

  step "the user is told which layer changed and how many finished before it", context do
    assert World.failure(context) ==
             "The stack changed at PR #41 after 1 layers. Earlier updates remain on GitHub. " <>
               "Refresh it before trying again."

    context
  end

  # --- a stack that changed after it was read --------------------------------------------

  defp seen(context) do
    {stack, context} = read_stack(context, context.pr_number)
    heads = for l <- stack["layers"], do: Map.take(l, ["number", "headSha"])
    Map.put(context, :seen_heads, heads)
  end

  step "pull request {int} left the stack after it was read", %{args: [number]} = context do
    context = seen(context)
    layers = Enum.reject(context.stack.layers, &(&1.number == number))
    context |> put_in([:stack, :layers], layers) |> answer_stack()
  end

  step "the stack was replaced by another stack", context do
    context |> put_in([:stack, :number], @stack_number + 5) |> answer_stack()
  end

  step "a layer was merged after the user looked", context do
    context = seen(context)
    update_layer(context, 41, &%{&1 | state: "closed", merged_at: "2026-09-20T00:00:00Z"})
  end

  step ~r/^the user merges the stack at (?<number>\d+)$/, %{args: [number]} = context do
    merge(context, String.to_integer(number), nil)
  end

  step "nothing is changed on GitHub", context do
    assert World.cli_calls(context, "merge-async") == []
    assert World.cli_calls(context, "pr merge") == []
    assert rebases(context) == []
    context
  end

  # --- linking -------------------------------------------------------------------------

  step "the user links pull request {int} to the thread {string}",
       %{args: [number, title]} = context do
    link(context, number, title)
  end

  step "{string} also lists {int} and {int} as layers of its stack",
       %{args: [title, a, b]} = context do
    links = World.await_row(World.thread_id(context, title), &layers_linked?(&1, [a, b]))
    [manual] = Enum.filter(links["pullRequests"], &(&1["source"] == "manual"))
    assert %{"kind" => "native", "layers" => layers} = manual["stack"]
    assert Enum.map(layers, & &1["number"]) == Enum.map(context.stack.layers, & &1.number)
    context
  end

  step "pull request {int} was linked to {string} through its stack",
       %{args: [number, title]} = context do
    [bottom | _] = context.stack.layers
    context = link(context, bottom.number + 1, title)
    World.await_row(World.thread_id(context, title), &layers_linked?(&1, [number]))
    Map.merge(context, %{pr_thread: title, repository: "acme/shop"})
  end

  step "the next sync does not bring {int} back", %{args: [number]} = context do
    reads = length(World.cli_calls(context, "stacks?pull_request="))
    # A newer snapshot makes the sweep read the stack again.
    context = answer_summaries(context, "2026-09-03T00:00:00Z")
    HalC2.PullRequests.Sync.request(%{"repository" => "acme/shop", "number" => number - 1})
    :ok = HalC2.PullRequests.Sync.sweep()
    assert length(World.cli_calls(context, "stacks?pull_request=")) > reads

    row = World.await_row(World.thread_id(context, context.pr_thread), & &1)

    assert [%{"source" => "stack-dismissed"}] =
             Enum.filter(row["pullRequests"], &(&1["number"] == number))

    context
  end

  # --- what the links of a stack keep ----------------------------------------------------

  step "pull requests {int}, {int} and {int} are each linked to a thread",
       %{args: numbers} = context do
    context = answer_layers(context)
    context = Enum.reduce(numbers, context, &link(&2, &1, "Layer #{&1}"))
    # A layer linked by a sweep is read by the next.
    for n <- numbers, do: HalC2.Streams.flush_shell(World.thread_id(context, "Layer #{n}"))
    :ok = HalC2.PullRequests.Sync.sweep()
    for n <- numbers, do: await_layers(context, n, numbers)
    context
  end

  # The agent that works on the layer below makes the new one, so it is linked there.
  step "pull request {int} is stacked on {int} and linked to a thread",
       %{args: [number, below]} = context do
    context = put_in(context, [:stack, :layers], context.stack.layers ++ [layer(number)])
    context = context |> answer_stack() |> answer_layers()
    asked = length(World.cli_calls(context, "stacks?pull_request="))
    context = link(context, number, "Layer #{below}")

    # GitHub is asked for the new layer's stack only: nothing changed of those below.
    assert World.cli_calls(context, "stacks?pull_request=")
           |> Enum.drop(asked)
           |> Enum.reject(&(Enum.join(&1["args"], " ") =~ "stacks?pull_request=#{number}")) == []

    context
  end

  step "the threads of {int}, {int} and {int} each show the layers {int}, {int}, {int} and {int}",
       %{args: [a, b, c | layers]} = context do
    for n <- [a, b, c], do: await_layers(context, n, layers)
    context
  end

  step "the stack of pull request {int} was synced earlier", %{args: [number]} = context do
    context = context |> answer_layers() |> link(number, "Checkout")
    layers = Enum.map(context.stack.layers, & &1.number)
    World.await_row(World.thread_id(context, "Checkout"), &(stack_of(&1, number) == layers))
    Map.put(context, :synced, layers)
  end

  step "GitHub fails with something other than {string} when asked for the stack again",
       %{args: ["not found"]} = context do
    context = put_in(context, [:stack, :layers], context.stack.layers ++ [layer(44)])

    context
    |> answer_stack()
    |> answer_layers("2026-09-04T00:00:00Z")
    |> Map.put(:failures, [
      %{"stderr" => "gh: Bad Gateway (HTTP 502)\n", "exit" => 1},
      # An answer that is no list of stacks.
      %{"stdout" => %{"message" => "Try again later."}}
    ])
  end

  step "the stack of pull request {int} is refreshed", %{args: [number]} = context do
    working = File.read!(context.cli.rules)

    context =
      for failure <- context.failures, reduce: context do
        context ->
          File.write!(context.cli.rules, working)
          rule = Map.put(failure, "args", ["stacks?pull_request="])
          context |> World.cli_rules(rule) |> refresh_stack(number)
      end

    File.write!(context.cli.rules, working)
    Map.put(context, :refreshed, number)
  end

  step "the last synced stack stays", context do
    assert [_, _] = context.refreshes

    for {reply, shown} <- context.refreshes do
      # The client is told of a failure, not that there is no stack.
      assert {:error, _, %{"detail" => detail}} = reply
      assert detail =~ "HTTP 502" or detail =~ "unexpected shape"
      assert shown == context.synced
    end

    context
  end

  step "the refresh can be tried again", context do
    %{refreshes: [{{:ok, stack}, shown} | _]} = refresh_stack(context, context.refreshed)
    assert Enum.map(stack["layers"], & &1["number"]) == context.synced ++ [44]
    assert shown == context.synced ++ [44]
    context
  end

  step ~r/^pull request 18 saved the layers 18 and 20, and pull request 84 saved 18, 20, 83 and 84$/,
       context do
    context = World.create_thread(context, "Checkout", "acme/shop")
    saved = %{18 => [18, 20], 20 => [18, 20], 83 => [18, 20, 83, 84], 84 => [18, 20, 83, 84]}

    for {number, layers} <- Enum.sort(saved) do
      ref = %{
        "threadId" => World.thread_id(context, "Checkout"),
        "host" => "github.com",
        "repository" => "acme/shop",
        "number" => number
      }

      {:ok, _} =
        HalC2.Orchestration.dispatch(
          Map.merge(ref, %{
            "type" => "thread.pull-request.link",
            "url" => "https://github.com/acme/shop/pull/#{number}",
            "source" => "agent"
          })
        )

      {:ok, _} =
        HalC2.Orchestration.dispatch(
          Map.merge(ref, %{
            "type" => "thread.pull-request-link.sync",
            "snapshot" => %{"state" => "open", "title" => "Layer #{number}"},
            "stack" => %{
              "id" => "9001",
              "number" => 7,
              "kind" => "native",
              "layers" => for(n <- layers, do: %{"number" => n, "headBranch" => "feature/#{n}"})
            }
          })
        )
    end

    context
  end

  step "the user opens the stack from pull request {int}", %{args: [number]} = context do
    {:ok, %{"pullRequests" => listed}} =
      World.mcp_tool(context, "Checkout", "list_thread_pull_requests")

    Map.merge(context, %{listed: listed, opened: number})
  end

  step "the layers are {int}, {int}, {int} and {int}, and {int} is the current one",
       %{args: [a, b, c, d, current]} = context do
    assert context.opened == current

    places =
      for {n, place} <- Enum.with_index([a, b, c, d], 1),
          into: %{},
          do: {n, %{"kind" => "native", "position" => place, "size" => 4}}

    assert Map.new(context.listed, &{&1["number"], &1["stack"]}) == places
    context
  end

  # --- helpers -------------------------------------------------------------------------

  defp sha(prefix, number), do: String.duplicate(prefix, 38) <> "#{number}"

  defp read_stack(context, number) do
    ref = %{Shared.pr_ref(context) | "number" => number}
    {reply, context} = World.call(context, "pullRequests.stack", ref)
    assert {:ok, %{} = stack} = reply
    {stack, context}
  end

  defp merge(context, number, method) do
    {heads, context} =
      case context[:seen_heads] do
        nil ->
          {stack, context} = read_stack(context, number)
          layers = Enum.take_while(stack["layers"], &(&1["number"] <= number))
          {for(l <- layers, do: Map.take(l, ["number", "headSha"])), context}

        seen ->
          {Enum.filter(seen, &(&1["number"] <= number)), context}
      end

    context
    |> Map.merge(%{pr_number: number, merge_method: method || "merge"})
    |> run(%{"action" => "merge", "mergeMethod" => method || "merge"}, heads)
  end

  defp run(context, input, heads) do
    input =
      Shared.pr_ref(context)
      |> Map.merge(input)
      |> Map.put("stackNumber", @stack_number)
      |> then(&if(heads, do: Map.put(&1, "expectedStackHeads", heads), else: &1))

    {reply, context} = World.call(context, "pullRequests.runAction", input)
    Map.merge(context, %{reply: reply, sent_heads: heads, acted: true})
  end

  defp update_layer(context, number, fun) do
    layers = Enum.map(context.stack.layers, &if(&1.number == number, do: fun.(&1), else: &1))
    context |> put_in([:stack, :layers], layers) |> answer_stack()
  end

  defp layer(number) do
    %{
      number: number,
      sha: sha("a", number),
      state: "open",
      draft: false,
      merged_at: nil,
      behind: 3,
      permission: "WRITE",
      owner: "acme",
      maintainer: false
    }
  end

  @doc "Marks a stack layer draft, as GitHub's stack read reports it (for the shared draft step)."
  def mark_draft(context, number), do: update_layer(context, number, &%{&1 | draft: true})

  @doc """
  Rebases a stack of three layers whose branches are in a repository of `owner`, on which
  GitHub reports no permission; answers the context and the layers rebased.
  """
  def rebase_unreported(context, owner) do
    layers = for n <- 40..42, do: %{layer(n) | permission: nil, owner: owner}

    context =
      context
      |> Map.merge(%{stack: %{base: "main", layers: layers, number: @stack_number}, rebased: %{}})
      |> answer_stack()

    {stack, context} = read_stack(context, context.pr_number)
    heads = for l <- stack["layers"], do: Map.take(l, ["number", "headSha"])
    context = run(context, %{"action" => "update-branch", "updateMethod" => "rebase"}, heads)
    {context, rebases(context)}
  end

  # The client reads the stack of `number` and has its links read again: what it is told and
  # the layers its thread then shows, the last refresh first.
  defp refresh_stack(context, number) do
    ref = %{Shared.pr_ref(context) | "number" => number}
    {reply, context} = World.call(context, "pullRequests.stack", ref)
    HalC2.PullRequests.Sync.request(%{"repository" => "acme/shop", "number" => number})
    :ok = HalC2.PullRequests.Sync.sweep()
    id = World.thread_id(context, "Checkout")
    HalC2.Streams.flush_shell(id)
    shown = id |> World.await_row(& &1) |> stack_of(number)
    Map.update(context, :refreshes, [{reply, shown}], &[{reply, shown} | &1])
  end

  # The layers `row`'s link to `number` keeps.
  defp stack_of(row, number) do
    link = Enum.find(row["pullRequests"] || [], &(&1["number"] == number))
    for layer <- (link["stack"] || %{})["layers"] || [], do: layer["number"]
  end

  # The thread of layer `number` links every layer, and each link says they are its stack.
  defp await_layers(context, number, layers) do
    World.await_row(World.thread_id(context, "Layer #{number}"), fn row ->
      linked = Enum.map(row["pullRequests"], & &1["number"])
      Enum.sort(linked) == layers and Enum.all?(linked, &(stack_of(row, &1) == layers))
    end)
  end

  # Every layer on its own, as last changed at `updated_at`.
  defp answer_layers(context, updated_at \\ "2026-09-02T00:00:00Z") do
    World.cli_rules(context, %{
      "args" => ["api graphql"],
      "stdin" => ["PullRequestSummaries"],
      "summaries" =>
        Map.new(context.stack.layers, fn %{number: n} ->
          {"acme/shop##{n}", Map.put(summary(updated_at), "headRefName", "feature/#{n}")}
        end)
    })
  end

  # The stack as GitHub's REST API (https://docs.github.com/en/rest/pulls/stacks) and the
  # rebase's GraphQL reads give it.
  defp answer_stack(context) do
    %{base: base, layers: layers} = context.stack
    number = context.stack[:number] || @stack_number

    stack = %{
      "id" => 9001,
      "number" => number,
      "html_url" => "https://github.com/acme/shop/stacks/#{number}",
      "base" => %{"ref" => base},
      "pull_requests" =>
        for l <- layers do
          %{
            "number" => l.number,
            "title" => "Layer #{l.number}",
            "state" => l.state,
            "draft" => l.draft,
            "merged_at" => l.merged_at,
            "head" => %{"ref" => "feature/#{l.number}", "sha" => l.sha}
          }
        end
    }

    access =
      Map.new(layers, fn l ->
        {"pr#{l.number}",
         %{
           "headRepository" => %{
             "viewerPermission" => l.permission,
             "owner" => %{"login" => l.owner}
           },
           "maintainerCanModify" => l.maintainer
         }}
      end)

    {rebase_rules, _} =
      Enum.map_reduce(Enum.filter(layers, &(&1.state == "open")), [], fn l, done ->
        processed =
          Enum.map(done, fn
            {:moved, sha} -> %{"headRefOid" => sha}
            sha -> %{"headRefOid" => sha}
          end)

        read = %{
          "args" => ["api graphql"],
          "stdin" => ["processed: nodes(ids: $processed)", "\"number\":#{l.number}"],
          "stdout" => %{
            "data" => %{
              "processed" => processed,
              "repository" => %{
                "pullRequest" => %{
                  "id" => "PR_#{l.number}",
                  "headRefOid" => (context[:moved] || %{})[l.number] || l.sha,
                  "baseRef" => %{"compare" => %{"behindBy" => l.behind}}
                }
              }
            }
          }
        }

        update =
          if context[:conflict] == l.number,
            do: %{"stderr" => "GraphQL: Merge conflict in src/tax.ts\n", "exit" => 1},
            else: %{
              "stdout" => %{
                "data" => %{
                  "updatePullRequestBranch" => %{
                    "pullRequest" => %{"headRefOid" => sha("b", l.number)}
                  }
                }
              }
            }

        update =
          Map.merge(update, %{
            "args" => ["api graphql"],
            "stdin" => ["updatePullRequestBranch(", "\"id\":\"PR_#{l.number}\""]
          })

        done_next =
          done ++
            [
              cond do
                context[:moved_processed] == l.number -> {:moved, sha("c", l.number)}
                l.behind == 0 -> l.sha
                true -> sha("b", l.number)
              end
            ]

        {[read, update], done_next}
      end)

    context
    |> World.cli_rules(
      [
        %{"args" => ["stacks?pull_request="], "stdout" => [stack]},
        %{"args" => ["stacks/#{number}"], "stdout" => stack},
        %{
          "args" => ["api graphql"],
          "stdin" => ["headRepository { viewerPermission owner { login } } maintainerCanModify"],
          "stdout" => %{"data" => %{"repository" => access}}
        }
      ] ++ List.flatten(rebase_rules)
    )
    |> answer_summaries("2026-09-02T00:00:00Z")
  end

  defp summary(updated_at) do
    %{
      "title" => "Layer",
      "url" => "https://github.com/acme/shop/pull/42",
      "state" => "OPEN",
      "isDraft" => false,
      "headRefName" => "feature/42",
      "baseRefName" => "feature/41",
      "updatedAt" => updated_at,
      "mergedAt" => nil,
      "author" => %{"login" => "octocat"}
    }
  end

  defp answer_summaries(context, updated_at) do
    pr = summary(updated_at)

    World.cli_rules(context, %{
      "args" => ["api graphql"],
      "stdin" => ["PullRequestSummaries"],
      "stdout" => %{"data" => Map.new(0..2, &{"s#{&1}", %{"pullRequest" => pr}})}
    })
  end

  # The updates the rebase sent, in order: the layer and the head it expected.
  defp rebases(context) do
    for call <- World.cli_calls(context, "api graphql"),
        String.contains?(call["stdin"] || "", "updatePullRequestBranch("),
        %{"query" => query, "variables" => vars} = JSON.decode!(call["stdin"]) do
      assert query =~ "updateMethod: REBASE"
      %{"id" => vars["id"], "sha" => vars["sha"]}
    end
  end

  defp checkout(context) do
    for args <- [~w(rev-parse HEAD), ~w(status --porcelain), ~w(for-each-ref)],
        do: World.git!(context.cwd, args)
  end

  defp link(context, number, title) do
    Mc.ensure({HalC2.PullRequests.Sync, interval: nil})

    context =
      if (context[:threads] || %{})[title],
        do: context,
        else: World.create_thread(context, title, "acme/shop")

    id = World.thread_id(context, title)

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.pull-request.link",
        "threadId" => id,
        "host" => "github.com",
        "repository" => "acme/shop",
        "number" => number,
        "url" => "https://github.com/acme/shop/pull/#{number}",
        "source" => "manual"
      })

    World.await_row(id, &Enum.any?(&1["pullRequests"] || [], fn l -> l["number"] == number end))
    :ok = HalC2.PullRequests.Sync.sweep()
    context
  end

  defp layers_linked?(row, numbers) do
    linked = for l <- row["pullRequests"] || [], l["source"] == "stack", do: l["number"]
    Enum.all?(numbers, &(&1 in linked))
  end
end
