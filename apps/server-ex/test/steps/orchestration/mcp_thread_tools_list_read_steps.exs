defmodule HalC2.Steps.Orchestration.McpThreadToolsListRead do
  @moduledoc """
  Steps for the list, read and search scenarios of
  `features/mc/orchestration/mcp-thread-tools.feature`: strict arguments, page sizes,
  the read's byte budget, its pull request preview, and threads waiting on
  background work.

  Tool outcomes go in `context.mcp_result` as `HalC2.Test.Mc.World.mcp_tool/5` returns
  them, as in `HalC2.Steps.Orchestration.McpThreadTools`.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc.World

  @read_bytes 30_000

  # --- arguments a tool does not take ----------------------------------------------

  step "the agent of {string} reads {string} with a {string} argument",
       %{args: [caller, thread, argument]} = context do
    result =
      World.mcp_tool(context, caller, "hal_c2_thread_read", %{
        "threadId" => World.thread_id(context, thread),
        argument => "abc"
      })

    Map.merge(context, %{mcp_result: result, mcp_caller: caller})
  end

  step "the read is refused because {string} is not one of its arguments",
       %{args: [argument]} = context do
    assert {:error, "invalid_request", message} = context.mcp_result
    assert message =~ "arguments.#{argument} is not an argument of this tool"
    context
  end

  step "the tool's description says it takes no arguments other than its own", context do
    assert {200, %{"result" => %{"tools" => tools}}} =
             World.mcp(context, context.mcp_caller, "tools/list")

    tool = Enum.find(tools, &(&1["name"] == "hal_c2_thread_read"))
    assert tool["description"] =~ "takes no arguments other than its own"
    assert tool["inputSchema"]["additionalProperties"] == false
    context
  end

  step ~r/^the agent of "(?<caller>[^"]+)" asks to archive with "(?<argument>[^"]+)" (?<value>\[.*\]) instead of a thread id$/,
       %{args: [caller, argument, value]} = context do
    context = if context[:threads]["t3"], do: context, else: World.create_thread(context, "t3")

    ids =
      for title <- JSON.decode!(value),
          do: World.thread_id(context, title)

    result =
      World.mcp_tool(context, caller, "hal_c2_thread_organize", %{
        "action" => "archive",
        argument => ids
      })

    Map.put(context, :mcp_result, result)
  end

  step "it fails as invalid arguments naming {string}", %{args: [argument]} = context do
    assert {:error, "invalid_request", message} = context.mcp_result
    assert message =~ "arguments.#{argument} is not an argument of this tool"
    context
  end

  step "{string}, {string} and {string} are not archived", %{args: titles} = context do
    # The call failed before the tool ran, so nothing was dispatched to wait on.
    for title <- titles, do: assert(World.row(context, title)["archivedAt"] == nil)
    context
  end

  step ~r/^the agent of "(?<caller>[^"]+)" calls (?<tool>the thread launch tool|the thread list tool) with "(?<argument>[^"]+)"$/,
       %{args: [caller, tool, argument]} = context do
    {name, arguments} =
      case tool do
        "the thread launch tool" ->
          {"hal_c2_thread_launch",
           %{"title" => "Launched", "projectId" => World.project(context, "demo").id}}

        "the thread list tool" ->
          {"hal_c2_thread_list", %{}}
      end

    result = World.mcp_tool(context, caller, name, Map.put(arguments, argument, "anything"))
    Map.put(context, :mcp_result, result)
  end

  # --- unknown projects --------------------------------------------------------------

  step "an agent calls hal_c2_thread_launch with a projectId that does not exist", context do
    threads = length(HalC2.Shell.rows())

    result =
      World.mcp_tool(context, "caller", "hal_c2_thread_launch", %{
        "title" => "Nowhere",
        "projectId" => "no-such-project",
        "message" => "hello"
      })

    Map.merge(context, %{mcp_result: result, rows_before: threads})
  end

  step "an agent calls hal_c2_thread_list with an explicit projectId that does not exist",
       context do
    result =
      World.mcp_tool(context, "caller", "hal_c2_thread_list", %{"projectId" => "no-such-project"})

    Map.put(context, :mcp_result, result)
  end

  step "the call fails with invalid_request saying the project was not found", context do
    assert {:error, "invalid_request", message} = context.mcp_result
    assert message =~ ~r/project.*not found/i
    context
  end

  # --- threads waiting on background work --------------------------------------------

  step "thread {string} ended its foreground turn while waiting on a background command",
       %{args: [thread]} = context do
    waiting_on(context, thread, "command_execution", %{"input" => "mix test", "awaited" => true})
  end

  step "the root turn ended successfully with a background subagent holding completion",
       context do
    waiting_on(context, "t2", "subagent", %{"title" => "Explore the code"})
  end

  step "a thread is waiting on a thread wait or pending background task", context do
    waiting_on(context, "t2", "dynamic_tool", %{"toolName" => "Monitor", "awaited" => true})
  end

  step "an agent calls hal_c2_thread_list", context do
    Map.put(context, :listed, World.mcp_tool(context, "caller", "hal_c2_thread_list", %{}))
  end

  step "{string} is listed with status \"waiting\" and included when filtering for live threads",
       %{args: [thread]} = context do
    id = World.thread_id(context, thread)
    assert {:ok, %{"threads" => threads}} = context.listed
    assert %{"status" => "waiting"} = Enum.find(threads, &(&1["threadId"] == id))

    assert {:ok, %{"threads" => live}} =
             World.mcp_tool(context, "caller", "hal_c2_thread_list", %{
               "statuses" => ["running", "waiting"]
             })

    assert Enum.any?(live, &(&1["threadId"] == id))
    context
  end

  step "an agent reads that thread", context do
    read = World.mcp_tool(context, "caller", "hal_c2_thread_read", thread_arg(context, "t2"))
    Map.put(context, :mcp_result, read)
  end

  step "the read reports waiting just as the thread list does", context do
    assert {:ok, %{"thread" => %{"status" => "waiting"}}} = context.mcp_result
    assert listed(context, "t2")["status"] == "waiting"
    context
  end

  step "an agent calls {string} or {string}", %{args: [_list, _read]} = context do
    context
    |> Map.put(:listed, World.mcp_tool(context, "caller", "hal_c2_thread_list", %{}))
    |> Map.put(
      :mcp_result,
      World.mcp_tool(context, "caller", "hal_c2_thread_read", thread_arg(context, "t2"))
    )
  end

  step "the response reports that the thread is waiting, matching the sidebar's Waiting status",
       context do
    # The sidebar shows Waiting for work that holds a thread after its turn.
    assert World.row(context, "t2")["pendingBackgroundTasks"] != []
    assert {:ok, %{"threads" => threads}} = context.listed
    id = World.thread_id(context, "t2")
    assert %{"status" => "waiting"} = Enum.find(threads, &(&1["threadId"] == id))
    assert {:ok, %{"thread" => %{"status" => "waiting"}}} = context.mcp_result
    context
  end

  # --- thread list pages -------------------------------------------------------------

  step "an agent lists threads with a limit of 500", context do
    context = Enum.reduce(1..100, context, &World.create_thread(&2, "Thread #{&1}", "demo"))
    result = World.mcp_tool(context, "caller", "hal_c2_thread_list", %{"limit" => 500})
    Map.put(context, :mcp_result, result)
  end

  step "the request succeeds with a limit of 100 and more threads can be read on subsequent pages",
       context do
    assert {:ok, %{"limit" => 100, "threads" => threads, "nextCursor" => 100, "total" => total}} =
             context.mcp_result

    assert length(threads) == 100

    assert {:ok, %{"threads" => rest, "nextCursor" => nil}} =
             World.mcp_tool(context, "caller", "hal_c2_thread_list", %{
               "limit" => 500,
               "cursor" => 100
             })

    assert length(rest) == total - 100 and rest != []
    context
  end

  step "a project has more than ten threads and a thread has long messages", context do
    context = Enum.reduce(1..11, context, &World.create_thread(&2, "Thread #{&1}", "demo"))
    long_items(context, "t2", List.duplicate(3_000, 12))
  end

  step "an agent calls {string} or {string} without an explicit limit",
       %{args: [_list, _read]} = context do
    context
    |> Map.put(:listed, World.mcp_tool(context, "caller", "hal_c2_thread_list", %{}))
    |> Map.put(
      :mcp_result,
      World.mcp_tool(context, "caller", "hal_c2_thread_read", thread_arg(context, "t2"))
    )
  end

  step "each page contains at most ten items and read items are truncated to a compact length",
       context do
    assert {:ok, %{"limit" => 10, "threads" => threads, "nextCursor" => 10}} = context.listed
    assert length(threads) == 10

    assert {:ok, %{"limit" => 10, "items" => items, "hasEarlier" => true}} = context.mcp_result
    assert length(items) == 10

    for item <- items do
      assert item["truncated"] and String.length(item["text"]) == 2_000
    end

    context
  end

  step "explicit limits and pagination cursors still retrieve additional items", context do
    assert {:ok, %{"threads" => threads, "nextCursor" => nil, "total" => total}} =
             World.mcp_tool(context, "caller", "hal_c2_thread_list", %{"limit" => 50})

    assert length(threads) == total and total > 10

    assert {:ok, %{"threads" => rest}} =
             World.mcp_tool(context, "caller", "hal_c2_thread_list", %{"cursor" => 10})

    assert length(rest) == total - 10

    {:ok, %{"items" => newest, "earliestPosition" => earliest}} = context.mcp_result

    assert {:ok, %{"items" => earlier, "hasEarlier" => false}} =
             World.mcp_tool(
               context,
               "caller",
               "hal_c2_thread_read",
               Map.put(thread_arg(context, "t2"), "beforePosition", earliest)
             )

    assert Enum.map(earlier, & &1["position"]) == Enum.to_list(0..(earliest - 1))

    assert {:ok, %{"items" => all}} =
             World.mcp_tool(
               context,
               "caller",
               "hal_c2_thread_read",
               Map.merge(thread_arg(context, "t2"), %{"beforePosition" => 12, "limit" => 50})
             )

    assert Enum.map(all, & &1["itemId"]) == Enum.map(earlier ++ newest, & &1["itemId"])
    context
  end

  step ~r/^a project contains ordinary threads and a task thread delegated from a linked environment$/,
       context do
    subagent_of = fn context, title, parent ->
      context
      |> World.create_thread(title, "demo")
      |> World.patch_thread(title, %{
        "lineage" => %{
          "parentThreadId" => parent,
          "relationshipToParent" => "subagent",
          "rootThreadId" => parent
        }
      })
    end

    context = subagent_of.(context, "linked task", "thread-of-another-environment")
    # A subagent of a thread here is listed as ever.
    subagent_of.(context, "local task", World.thread_id(context, "caller"))
  end

  step ~r/^an agent calls "hal_c2_thread_list"$/, context do
    Map.put(context, :listed, World.mcp_tool(context, "caller", "hal_c2_thread_list", %{}))
  end

  step "the delegated task thread is omitted from the listing", context do
    assert {:ok, %{"threads" => threads}} = context.listed
    ids = Enum.map(threads, & &1["threadId"])
    refute World.thread_id(context, "linked task") in ids

    for title <- ["caller", "t2", "local task"],
        do: assert(World.thread_id(context, title) in ids)

    context
  end

  # --- search ------------------------------------------------------------------------

  step "an agent in thread {string} calls the thread search MCP tool",
       %{args: [thread]} = context do
    context = World.create_thread(context, thread, "demo")
    assert %{"status" => "completed"} = World.finish_turn(context, "t2", "say the walrus forms")

    result = World.mcp_tool(context, thread, "hal_c2_thread_search", %{"query" => "walrus"})
    Map.merge(context, %{mcp_result: result, searcher: thread})
  end

  step "the search returns matching threads", context do
    assert {:ok, %{"matches" => [_ | _] = matches}} = context.mcp_result
    assert World.thread_id(context, "t2") in Enum.map(matches, & &1["threadId"])
    context
  end

  step "the result includes {string} set to {string} beside the matches",
       %{args: ["currentThreadId", thread]} = context do
    assert {:ok, %{"currentThreadId" => id}} = context.mcp_result
    assert id == World.thread_id(context, thread)
    context
  end

  step "when called outside a thread context {string} is null",
       %{args: ["currentThreadId"]} = context do
    assert {:ok, %{"currentThreadId" => nil, "matches" => [_ | _]}} =
             HalC2.Mcp.Tools.run("hal_c2_thread_search", %{"query" => "walrus"}, %{row: nil})

    context
  end

  # --- reads -------------------------------------------------------------------------

  step "an agent reads a long thread without a position", context do
    # The newest item alone is longer than a read takes.
    context =
      context
      |> World.create_thread("long", "demo")
      |> long_items("long", List.duplicate(6_000, 12) ++ [40_000])

    args = Map.merge(thread_arg(context, "long"), %{"limit" => 20, "maxCharsPerItem" => 8_000})
    Map.merge(context, %{mcp_result: read(context, args), read_args: args})
  end

  step "the newest items arrive in chronological order within a 30,000-character target, always including at least one item",
       context do
    assert {:ok, %{"items" => items, "hasEarlier" => true, "thread" => %{"totalItems" => 13}}} =
             context.mcp_result

    positions = Enum.map(items, & &1["position"])
    assert length(items) > 1 and length(items) < 13
    assert positions == Enum.to_list(hd(positions)..12)

    # Taking all of the newest item leaves room for nothing else, and part of it still
    # comes back.
    args = Map.put(context.read_args, "maxCharsPerItem", 50_000)

    assert {:ok, %{"items" => [%{"position" => 12, "truncated" => true, "text" => text}]}} =
             read(context, args)

    assert String.length(text) > 20_000
    context
  end

  step "the agent can page backwards from the earliest returned position", context do
    {:ok, %{"earliestPosition" => earliest}} = context.mcp_result

    assert {:ok, %{"items" => earlier, "nextPosition" => last}} =
             read(context, Map.put(context.read_args, "beforePosition", earliest))

    assert last == earliest - 1 and earlier != []
    positions = Enum.map(earlier, & &1["position"])
    assert positions == Enum.sort(positions)
    context
  end

  step "a delegated child thread finished with a response larger than 30,000 UTF-8 bytes",
       context do
    assert {:ok, %{"taskId" => task}} =
             World.mcp_tool(context, "caller", "delegate_task", %{
               "task" => "wait for it",
               "mode" => "async"
             })

    child =
      World.await_state(context, "caller", &StreamState.get(&1, "subagent")[task])
      |> StreamState.get("subagent")
      |> Map.fetch!(task)
      |> Map.fetch!("childThreadId")

    World.await_row(child, & &1)
    context = put_in(context, [:threads, "child"], child)
    World.await_runs(context, "child", ["running"])

    # Two UTF-8 bytes a character: 21,000 characters are 42,000 bytes.
    answer = String.duplicate("þ", 20_999) <> "."
    World.send_turn(context, "child", "say " <> answer)
    context = Map.merge(context, %{task_id: task, answer: answer})
    await_task(context, &(&1["status"] == "completed"))
    context
  end

  step "a delegated child thread finished its task and then rolled that turn back", context do
    assert {:ok, %{"taskId" => task}} =
             World.mcp_tool(context, "caller", "delegate_task", %{
               "task" => "wait for it",
               "mode" => "async"
             })

    child =
      World.await_state(context, "caller", &StreamState.get(&1, "subagent")[task])
      |> StreamState.get("subagent")
      |> Map.fetch!(task)
      |> Map.fetch!("childThreadId")

    World.await_row(child, & &1)
    context = put_in(context, [:threads, "child"], child)
    World.await_runs(context, "child", ["running"])
    World.send_turn(context, "child", "say The fix is in.")
    context = Map.put(context, :task_id, task)
    await_task(context, &(&1["result"] == "The fix is in."))

    rolled = World.rollback(context, "child", 0, %{"restoreFiles" => false})
    assert {:ok, _} = rolled.reply
    World.await_runs(context, "child", ["rolled_back"])
    context
  end

  step "the answer is read, marked as rolled back", context do
    assert {:ok, %{"items" => items}} = context.mcp_result

    assert %{"hidden" => "rolled_back"} =
             Enum.find(items, &(&1["type"] == "assistant_message"))

    context
  end

  step "the child result is still to be delivered", context do
    delivery_pending(context)
    context
  end

  step "the parent agent calls hal_c2_thread_read", context do
    Map.put(context, :mcp_result, read(context, thread_arg(context, "child")))
  end

  step "the returned payload fits within 30,000 UTF-8 bytes", context do
    assert {:ok, %{"items" => [_ | _]}} = context.mcp_result
    delivery_pending(context)
    context
  end

  step "the child result is not acknowledged until the agent reads its untruncated final turn",
       context do
    {:ok, %{"items" => items}} = context.mcp_result
    answer = Enum.find(items, &(&1["type"] == "assistant_message" and &1["text"] =~ "þ"))
    assert answer["truncated"]

    args =
      Map.merge(thread_arg(context, "child"), %{
        "itemId" => answer["itemId"],
        "maxCharsPerItem" => 50_000
      })

    # Each page of the answer fits the budget; only the one that ends it acknowledges.
    text =
      Stream.unfold(0, fn
        nil ->
          nil

        offset ->
          delivery_pending(context)

          assert {:ok, %{"items" => [%{"text" => page, "truncated" => truncated?}]}} =
                   read(context, Map.put(args, "textOffset", offset))

          {page, if(truncated?, do: offset + utf16_length(page))}
      end)
      |> Enum.join()

    assert text == context.answer
    await_task(context, &(&1["completionDelivery"]["state"] == "acknowledged"))
    context
  end

  # --- pull requests -----------------------------------------------------------------

  step "{string} is linked to an open watched pull request and a merged pull request",
       %{args: [thread]} = context do
    links = [
      pull_request(1, "open", %{"notify" => ["merged", "checks"]}),
      pull_request(2, "merged")
    ]

    World.patch_thread(context, thread, %{"pullRequests" => links})
  end

  step "{string} is linked to 7 open pull requests and 2 merged pull requests",
       %{args: [thread]} = context do
    links =
      for(n <- 1..7, do: pull_request(n, "open")) ++
        for n <- 8..9, do: pull_request(n, "merged")

    World.patch_thread(context, thread, %{"pullRequests" => links})
  end

  step ~r/^(?:the agent of "caller"|an agent) reads the first page of "(?<thread>[^"]+)"$/,
       %{args: [thread]} = context do
    Map.merge(context, %{
      mcp_result: read(context, thread_arg(context, thread)),
      pr_thread: thread
    })
  end

  step "the response includes pullRequestCount of {int}", %{args: [count]} = context do
    assert {:ok, %{"pullRequestCount" => ^count}} = context.mcp_result
    context
  end

  step "its pullRequests list contains only the open pull request with its watching flag and watchStartedAt time",
       context do
    assert {:ok, %{"pullRequests" => [pull_request]}} = context.mcp_result

    assert %{
             "number" => 1,
             "state" => "open",
             "watching" => true,
             "watchStartedAt" => "2026-12-01T10:00:00.000Z"
           } = pull_request

    context
  end

  step "the agent reads a subsequent page or text continuation of {string}",
       %{args: [thread]} = context do
    context = long_items(context, thread, List.duplicate(3_000, 12))
    {:ok, %{"earliestPosition" => earliest}} = read(context, thread_arg(context, thread))

    reads = [
      read(context, Map.put(thread_arg(context, thread), "beforePosition", earliest)),
      read(context, Map.merge(thread_arg(context, thread), %{"textOffset" => 2_000}))
    ]

    Map.put(context, :later_reads, reads)
  end

  step "the response includes pullRequestCount of {int} and omits pullRequests",
       %{args: [count]} = context do
    for later <- context.later_reads do
      assert {:ok, %{"pullRequestCount" => ^count} = read} = later
      refute Map.has_key?(read, "pullRequests")
    end

    context
  end

  step "list_thread_pull_requests still returns both the open and merged pull requests",
       context do
    assert {:ok, %{"pullRequests" => pull_requests, "total" => 2}} =
             World.mcp_tool(context, context.pr_thread, "list_thread_pull_requests", %{})

    assert Enum.map(pull_requests, &{&1["number"], &1["state"]}) == [{1, "open"}, {2, "merged"}]
    context
  end

  step "the response reports openPullRequestCount of {int} and pullRequestCount of {int}",
       %{args: [open, count]} = context do
    assert {:ok, %{"openPullRequestCount" => ^open, "pullRequestCount" => ^count}} =
             context.mcp_result

    context
  end

  step "its pullRequests preview contains at most 5 open pull requests", context do
    assert {:ok, %{"pullRequests" => preview}} = context.mcp_result
    assert Enum.map(preview, & &1["number"]) == [1, 2, 3, 4, 5]
    assert Enum.all?(preview, &(&1["state"] == "open"))
    context
  end

  step "the agent calls list_thread_pull_requests filtered by state {string} with limit {int} and offset {int}",
       %{args: [state, limit, offset]} = context do
    result =
      World.mcp_tool(context, context.pr_thread, "list_thread_pull_requests", %{
        "state" => state,
        "limit" => limit,
        "offset" => offset
      })

    Map.put(context, :mcp_result, result)
  end

  step "the response returns the next 3 open pull request chains and total of {int}",
       %{args: [total]} = context do
    assert {:ok, %{"chains" => chains, "pullRequests" => pull_requests, "total" => ^total}} =
             context.mcp_result

    assert Enum.map(chains, & &1["numbers"]) == [[4], [5], [6]]
    assert Enum.map(pull_requests, & &1["number"]) == [4, 5, 6]
    context
  end

  # --- helpers -----------------------------------------------------------------------

  defp thread_arg(context, thread), do: %{"threadId" => World.thread_id(context, thread)}

  # Reads as the agent of "caller", checking every read fits the byte budget.
  defp read(context, args) do
    result = World.mcp_tool(context, "caller", "hal_c2_thread_read", args)

    with {:ok, read} <- result,
         do: assert(byte_size(JSON.encode!(read)) <= @read_bytes)

    result
  end

  defp listed(context, thread) do
    id = World.thread_id(context, thread)
    {:ok, %{"threads" => threads}} = World.mcp_tool(context, "caller", "hal_c2_thread_list", %{})
    Enum.find(threads, &(&1["threadId"] == id))
  end

  # A thread whose turn completed while `type` work it started is still running.
  defp waiting_on(context, thread, type, fields) do
    run = "run-#{System.unique_integer([:positive])}"
    context = World.add_run(context, thread, "completed", nil, %{"id" => run})

    context =
      World.add_item(
        context,
        thread,
        "item-#{System.unique_integer([:positive])}",
        type,
        run,
        Map.merge(%{"status" => "running", "completedAt" => nil}, fields)
      )

    World.await_row(World.thread_id(context, thread), &(&1["pendingBackgroundTasks"] != []))
    context
  end

  # Assistant messages of the given lengths, oldest first, in one completed run.
  defp long_items(context, thread, lengths) do
    run = "run-#{System.unique_integer([:positive])}"
    context = World.add_run(context, thread, "completed", nil, %{"id" => run})

    lengths
    |> Enum.with_index()
    |> Enum.reduce(context, fn {length, n}, context ->
      World.add_item(
        context,
        thread,
        "item-#{System.unique_integer([:positive])}",
        "assistant_message",
        run,
        %{"text" => "#{n} " <> String.duplicate("x", length)}
      )
    end)
  end

  defp pull_request(number, state, extra \\ %{}) do
    Map.merge(
      %{
        "host" => "github.com",
        "repository" => "acme/demo",
        "number" => number,
        "url" => "https://github.com/acme/demo/pull/#{number}",
        "source" => "manual",
        "linkedAt" => "2026-12-01T10:00:00.000Z",
        "snapshot" => %{"state" => state}
      },
      extra
    )
  end

  defp utf16_length(text),
    do: div(byte_size(:unicode.characters_to_binary(text, :utf8, {:utf16, :big})), 2)

  defp delivery_pending(context) do
    task = StreamState.get(World.state(context, "caller"), "subagent")[context.task_id]
    assert task["completionDelivery"]["state"] in ["pending", "delivered"]
  end

  defp await_task(context, fun) do
    World.await_state(context, "caller", fn state ->
      task = StreamState.get(state, "subagent")[context.task_id]
      task != nil and fun.(task)
    end)
  end

  # --- threads on the cluster's other machines ----------------------------------------

  step "the second MC has a thread {string} where the user said {string}",
       %{args: [title, text]} = context do
    root = Path.join(context.mc.home, "elsewhere")
    File.mkdir_p!(root)
    id = "th-elsewhere-#{System.unique_integer([:positive])}"
    on_second = &:erpc.call(context.peer, &1, &2, &3, 60_000)
    :ok = on_second.(HalC2.Test.Machines, :create_project, ["p-elsewhere", "Elsewhere", root])

    {:ok, _} =
      on_second.(HalC2.Orchestration, :dispatch, [
        %{
          "type" => "thread.create",
          "threadId" => id,
          "projectId" => "p-elsewhere",
          "title" => title,
          "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"}
        }
      ])

    message = %{"id" => "m1", "threadId" => id, "role" => "user", "text" => text}
    item = %{"id" => "u1", "threadId" => id, "type" => "user_message", "messageId" => "m1"}

    {:ok, _} =
      on_second.(HalC2.Streams, :commit, [
        id,
        :thread,
        [{"message", "m1", %{"s" => message}}, {"turn-item", "u1", %{"s" => item}}]
      ])

    :ok = on_second.(HalC2.Streams, :flush_shell, [id])
    put_in(context, [:threads, title], id)
  end

  step "{string} had a thread {string} when it was last seen",
       %{args: [label, title]} = context do
    id = "th-offline-#{System.unique_integer([:positive])}"

    {mc, _} =
      Enum.find(HalC2.Shell.environments(), fn {_mc, d} -> d["label"] == label end)

    row = %{"id" => id, "title" => title, "projectId" => "p-studio", "deletedAt" => nil}
    send(HalC2.Shell, {:nodeup, mc})
    GenServer.cast(HalC2.Shell, {:peer_rows, mc, {"e1", 1}, 0, [{id, {"thread", row}, 1}], true})
    send(HalC2.Shell, {:nodedown, mc})
    _ = HalC2.Shell.online_mcs()
    put_in(context, [:threads, title], id)
  end

  step ~r/^the agent of "(?<caller>[^"]+)" reads (?:the second MC|"[^"]+")'s "(?<title>[^"]+)"$/,
       %{args: [caller, title]} = context do
    args = %{"threadId" => World.thread_id(context, title)}
    Map.put(context, :mcp_result, World.mcp_tool(context, caller, "hal_c2_thread_read", args))
  end

  step "it receives {string} as a message of the user", %{args: [text]} = context do
    assert {:ok, %{"items" => items}} = context.mcp_result
    assert [%{"type" => "user_message", "text" => ^text, "position" => 0}] = items
    context
  end

  step "the answer says the thread is on the second MC, and links to it there", context do
    assert {:ok, %{"thread" => thread}} = context.mcp_result
    second = :erpc.call(context.peer, HalC2.Environment, :descriptor, [])
    assert thread["machine"] == second["label"]
    assert thread["environmentId"] == second["environmentId"]

    assert thread["threadLink"] =~
             "hal-c2://thread/#{second["environmentId"]}/#{thread["threadId"]}"

    context
  end

  step "it is told {string} can't be reached, not that the thread doesn't exist",
       %{args: [label]} = context do
    assert {:error, "thread_unreachable", message} = context.mcp_result
    assert message =~ "#{label} can't be reached"
    refute message =~ "not found"
    context
  end
end
