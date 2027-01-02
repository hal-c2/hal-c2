defmodule HalC2.Steps.Threads.SideChats do
  @moduledoc """
  Steps for the MC's part of `features/threads/side-chats.feature`: side chats opened as a
  client does (`thread.fork` with `sideChat`), with real turns on the fake provider CLIs.
  What each agent was sent is read back from the fakes' logs.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.StreamState
  alias HalC2.Test.Mc.World

  @side "Aside"
  @question "why add clamp next to sum?"
  @pull_request 412

  # Each permission mode, and what Codex is told for it with a turn.
  @modes %{
    "full access" => {"full-access", "never", "dangerFullAccess"},
    "auto-accept edits" => {"auto-accept-edits", "on-request", "workspaceWrite"},
    "supervised" => {"approval-required", "untrusted", "readOnly"}
  }

  # What a side chat is asked for it to have acted in each way, and the item that says so.
  @acts [
    {"Ran a command", "list the files", "command_execution"},
    {"Changed a file", "edit notes.txt", "file_change"},
    {"Called a tool", "say hello", "dynamic_tool"}
  ]

  step "a connected environment with the thread {string}", %{args: [thread]} = context do
    context
    |> World.create_project("shop")
    |> World.create_thread(thread, "shop")
    |> then(&World.put_client(&1, World.client(&1)))
    |> World.providers()
    |> Map.put(:parent, thread)
  end

  # --- opening one, and asking it -------------------------------------------------------

  step "{string} has a side chat", %{args: [thread]} = context do
    context |> talked(thread) |> open(@side)
  end

  step "the user opens a side chat and asks a question", context do
    context |> open(@side) |> ask(@side, @question)
  end

  step "the user asks a side chat of it a question", context do
    context |> talked(context.parent) |> open(@side) |> ask(@side, @question)
  end

  step "the user asks a side chat of {string} a question", %{args: [thread]} = context do
    # A question whose agent also writes a file, which a turn of its thread would record.
    context |> talked(thread) |> open(@side) |> ask(@side, "write aside.txt")
  end

  # One of a thread at work, whose finished turns its agent then hears as a transcript: the
  # rows of `features/mc/orchestration` on what such a transcript holds.
  step "the user asks a question in a side chat of {string}", %{args: [thread]} = context do
    World.post_message(context, thread, "wait here")
    World.await_running(context, thread)
    context = context |> Map.put(:parent, thread) |> open(@side) |> ask(@side, @question)

    Map.merge(context, %{
      prompt: prompt(context),
      answering: @side,
      start_run: fn context ->
        assert %{"status" => "completed"} = World.latest_run(context, @side)
        context
      end
    })
  end

  # --- what it knows of its thread ------------------------------------------------------

  step "the agent is still working in {string} after an earlier run finished",
       %{args: [thread]} = context do
    context |> talked(thread) |> working(thread)
  end

  step "{string} is in its first run and has nothing finished", %{args: [thread]} = context do
    context = working(context, thread)
    assert [%{"status" => "running"}] = World.runs(context, thread)
    context
  end

  step "the side chat starts from the last finished run of {string}",
       %{args: [thread]} = context do
    [finished, running] = World.runs(context, thread)
    assert %{"status" => "completed"} = finished
    assert %{"status" => "running"} = running

    side = World.thread(context, @side)
    assert side["forkedFrom"]["runId"] == finished["id"]
    assert side["lineage"]["parentThreadId"] == World.thread_id(context, thread)

    # Its history is that run's, with nothing of the one in progress.
    said = texts(context, @side)
    assert ["hello", _answer, @question | _] = said
    refute Enum.any?(said, &(&1 =~ "wait for the clamp"))
    context
  end

  step "its first message carries a digest of the run in progress, at most 8,000 characters",
       context do
    digest = told(context)
    assert String.length(digest) <= 8_000
    # What the user asked of the run, and the newest of what was said since.
    assert digest =~ "User: wait for the clamp"
    assert digest =~ "Part 40."
    refute digest =~ "Part 1."
    assert String.ends_with?(prompt(context), digest <> "\n\n" <> @question)
    context
  end

  step "it is told how to read the thread for its live state", context do
    id = World.thread_id(context, context.parent)
    assert told(context) =~ "hal_c2_thread_read with threadId #{id}"

    # Its agent may read the thread, and finds the run in progress there.
    assert {:ok, %{"items" => items}} =
             World.mcp_tool(context, @side, "hal_c2_thread_read", %{"threadId" => id})

    assert Enum.any?(items, &(&1["text"] == "wait for the clamp"))
    context
  end

  step "the side chat's first message carries a digest of that run as its context", context do
    assert World.thread(context, @side)["forkedFrom"]["runId"] == nil
    assert [@question | _] = texts(context, @side)
    assert told(context) =~ "User: wait for the clamp"
    assert prompt(context) == told(context) <> "\n\n" <> @question
    context
  end

  # --- its permission mode ---------------------------------------------------------------

  step ~r/^"(?<thread>[^"]+)" runs in (?<mode>full access|auto-accept edits|supervised)$/,
       %{args: [thread, mode]} = context do
    set_mode(context, thread, mode)
  end

  step ~r/^the side chat's first turn runs in (?<mode>full access|auto-accept edits|supervised)$/,
       %{args: [mode]} = context do
    assert turn_mode(context) == mode
    Map.put(context, :mode, mode)
  end

  step "changing the permission mode of {string} later leaves the side chat's own",
       %{args: [thread]} = context do
    other = if context.mode == "supervised", do: "full access", else: "supervised"
    context = set_mode(context, thread, other)

    {mode, _, _} = @modes[context.mode]
    assert World.thread(context, @side)["runtimeMode"] == mode
    context = ask(context, @side, "say it again")
    assert turn_mode(context) == context.mode
    context
  end

  step "a side chat of {string} was started in full access", %{args: [thread]} = context do
    context = context |> talked(thread) |> set_mode(thread, "full access") |> open(@side)
    context = ask(context, @side, @question)
    assert turn_mode(context) == "full access"
    context
  end

  step "the side chat is switched to supervised", context do
    set_mode(context, @side, "supervised")
  end

  step "the next turn of the side chat waits for the user before it acts", context do
    World.post_message(context, @side, "approve the clamp")
    assert %{"kind" => "command"} = World.await_request(context, @side)
    assert turn_mode(context) == "supervised"
    # Nothing of the command it asks about was done.
    refute File.exists?(Path.join(World.project(context).root, "x"))
    context
  end

  step "the next turn of {string} runs in full access", %{args: [thread]} = context do
    assert World.thread(context, thread)["runtimeMode"] == "full-access"
    context = ask(context, thread, "say it again")
    assert turn_mode(context, thread) == "full access"
    context
  end

  # --- brought back into its thread ---------------------------------------------------------

  step "a side chat of {string} has an answer", %{args: [thread]} = context do
    context |> talked(thread) |> open(@side) |> ask(@side, @question)
  end

  # The turn begins once the MC has found the answer, before the thread is given it.
  step "{string} starts a turn as the side chat is brought back", %{args: [thread]} = context do
    test = self()
    World.put_app_env(:fork_hook, {__MODULE__, :start_turn, [test, context, thread]})
    result = bring_back(context, thread)
    World.put_app_env(:fork_hook, nil)
    assert_received :turn_started
    Map.put(context, :brought_back, result)
  end

  step "the MC refuses it because {string} is not idle", %{args: [thread]} = context do
    assert {:error, message} = context.brought_back
    assert message =~ World.thread_id(context, thread)
    assert message =~ "must be idle with an empty queue"
    context
  end

  step "its next message has nothing of the side chat", context do
    context = stop_turn(context, context.parent)
    context = ask(context, context.parent, "go on")
    refute prompt(context) =~ @question
    context
  end

  step "the side chat can be brought back once {string} is done", %{args: [thread]} = context do
    assert {:ok, _} = bring_back(context, thread)
    context = ask(context, thread, "and now?")
    assert prompt(context) =~ "<merged_work>"
    assert prompt(context) =~ @question
    context
  end

  # --- what its first message shows -------------------------------------------------------

  step "a parent thread has prior turns and is currently running a turn", context do
    context = talked(context, context.parent)
    assert %{"status" => "completed"} = World.finish_turn(context, context.parent, "add sum")
    working(context, context.parent)
  end

  step "the user starts a side chat on the same model", context do
    context = context |> open(@side) |> ask(@side, @question)
    model = World.thread(context, context.parent)["modelSelection"]
    assert %{"modelSelection" => ^model} = World.latest_run(context, @side)
    context
  end

  step "the side chat inherits the parent's history without showing a same-model context handoff row",
       context do
    [_, _, running] = World.runs(context, context.parent)
    before = texts(context, context.parent, &(&1["runId"] != running["id"]))
    assert "hello" in before and "add sum" in before
    assert {^before, [@question | _]} = context |> texts(@side) |> Enum.split(length(before))
    # Its agent has that history too, as a transcript: a conversation whose turn is running
    # is not forked.
    assert World.codex_requests(context, "thread/fork") == []

    assert [_, history] =
             Regex.run(~r"<conversation_history>(.*)</conversation_history>"s, prompt(context))

    assert history =~ "User: hello" and history =~ "User: add sum"
    refute history =~ "wait for the clamp"

    {items, context} = World.timeline(context, @side)
    refute Enum.any?(items, &(&1["type"] == "handoff"))
    refute Enum.any?(items, &Map.has_key?(&1, "selectionChange"))
    context
  end

  step "the latest turn of {string} ran on \"GPT-5.5\"", %{args: [thread]} = context do
    context = send_on(context, thread, "hello", "codex", "gpt-5.5")
    assert %{"modelSelection" => %{"model" => "gpt-5.5"}} = World.latest_run(context, thread)
    context
  end

  step "the user asks a side chat of it a question on \"Haiku\"", context do
    context |> open(@side) |> send_on(@side, @question, "claudeAgent", "haiku")
  end

  step "the side chat's first message shows no change of model", context do
    assert %{"modelSelection" => %{"model" => "haiku"}} = World.latest_run(context, @side)
    {items, context} = World.timeline(context, @side)
    assert %{"text" => @question} = message = List.last(messages(items))
    refute Map.has_key?(message, "selectionChange")
    refute Enum.any?(items, &(&1["type"] == "handoff"))
    context
  end

  step "a later side chat message on another model shows the change from the side chat's own turn",
       context do
    context = send_on(context, @side, "and sum?", "claudeAgent", "sonnet")
    {items, context} = World.timeline(context, @side)
    assert %{"text" => "and sum?", "selectionChange" => change} = List.last(messages(items))
    assert change =~ ~r/^\S*haiku.* → \S*sonnet/i
    context
  end

  # --- the files it shares with its thread -------------------------------------------------

  step "the side chat records no checkpoints of the files it shares with {string}",
       %{args: [thread]} = context do
    # Its turn did write a file there, and its thread's own turn is recorded.
    root = World.project(context).root
    assert File.exists?(Path.join(root, "aside.txt"))
    assert [_ | _] = checkpoint_refs(context, thread)
    HalC2.Orchestration.Effects.drain(World.thread_id(context, @side))

    assert checkpoint_refs(context, @side) == []
    own = World.latest_run(context, @side)["id"]

    for checkpoint <- World.entities(context, @side, "checkpoint"),
        checkpoint["runId"] == own do
      assert %{"status" => "missing"} = checkpoint
      assert checkpoint["files"] in [nil, []]
    end

    context
  end

  step "a side chat of {string} is running, or has run a command, changed a file or called a tool",
       %{args: [thread]} = context do
    context = context |> isolated(thread) |> rewindable(thread)

    # One for each way it may have touched them, asked about alone.
    for {title, text, type} <- @acts, reduce: context do
      context ->
        context = context |> open(title) |> ask(title, text)
        if type == "dynamic_tool", do: tool_call(context, title), else: context
    end
    |> then(fn context ->
      for {title, _text, type} <- @acts,
          do: assert(type in types(context, title), "#{title}: #{inspect(types(context, title))}")

      context = open(context, "Running")
      World.post_message(context, "Running", "wait here")
      World.await_running(context, "Running")
      context
    end)
  end

  step "rewinding {string} with its files is unavailable", %{args: [thread]} = context do
    # The one running is what is said first.
    assert refused_rewind(context, thread) =~ ~s("Running" is running a turn)
    context
  end

  step "the user deletes the side chat", context do
    # Each of them alone stands in the way, whichever is left.
    for {title, at} <- Enum.with_index(["Running" | Enum.map(@acts, &elem(&1, 0))]) do
      if at > 0, do: assert(refused_rewind(context, context.parent) =~ "side chat")
      delete(context, title)
    end

    context
  end

  step "rewinding {string} with its files is available again", %{args: [thread]} = context do
    cwd = World.thread(context, thread)["worktreePath"]
    assert File.exists?(Path.join(cwd, "run-2.txt"))
    assert %{reply: {:ok, _}} = World.rollback(context, thread, 1, %{"restoreFiles" => true})
    assert File.exists?(Path.join(cwd, "run-1.txt"))
    refute File.exists?(Path.join(cwd, "run-2.txt"))
    context
  end

  # --- where it is listed --------------------------------------------------------------------

  step "the side chat is not in the thread list, search, the command palette, pull request links, the activity feed or an agent's thread list",
       context do
    context = ask(context, @side, "say zebra")
    origin(context)
    link(context, context.parent)
    link(context, @side)
    side = World.thread_id(context, @side)
    parent = World.thread_id(context, context.parent)

    listed = World.fresh_shell(context)
    assert Map.has_key?(listed, parent)
    refute Map.has_key?(listed, side)

    # The command palette offers the threads of the list, and those this search finds.
    assert found(context, "zebra") == []
    assert found(context, "hello") == [parent]

    {result, context} =
      World.call!(context, "pullRequests.linkedThreads", %{
        "projectId" => World.project(context).id,
        "repository" => "acme/shop",
        "number" => @pull_request
      })

    assert Enum.map(result["threads"], & &1["id"]) == [parent]

    alert = &HalC2.Push.Alerts.thread("env", World.row(context, &1), "shop")
    assert %{thread_id: ^parent} = alert.(context.parent)
    assert alert.(@side) == nil

    for {tool, input, key} <- [
          {"hal_c2_thread_list", %{}, "threads"},
          {"hal_c2_thread_search", %{"query" => "zebra"}, "matches"}
        ] do
      assert {:ok, %{^key => threads}} = World.mcp_tool(context, context.parent, tool, input)
      refute inspect(threads) =~ side
    end

    context
  end

  step "its approvals and questions show on the row of {string}", %{args: [thread]} = context do
    World.post_message(context, @side, "approve it")
    waits_on(context, thread, "command")

    request = pending(context, @side)

    assert {:ok, _} =
             HalC2.Orchestration.dispatch(%{
               "type" => "runtime-request.respond",
               "commandId" => "cmd-#{System.unique_integer([:positive])}",
               "threadId" => World.thread_id(context, @side),
               "requestId" => request["id"],
               "decision" => "accept"
             })

    World.await_idle(context, @side)
    World.post_message(context, @side, "ask: Which one?")
    waits_on(context, thread, "user_input")
    context
  end

  # --- deleting it -----------------------------------------------------------------------------

  # The client deletes the side chat nothing was sent in, as any thread is deleted.
  step "the user closes it before sending anything", context do
    assert [] = own_messages(context)
    delete(context, @side)
  end

  step "the user deletes it from its header", context do
    context = ask(context, @side, @question)
    assert [_ | _] = own_messages(context)
    delete(context, @side)
  end

  step "the side chat is deleted", context do
    World.await_state(context, @side, &(hd(StreamState.list(&1, "thread"))["deletedAt"] != nil))
    id = World.thread_id(context, @side)
    :ok = HalC2.Streams.flush_shell(id)
    assert HalC2.Orchestration.SideChat.of(World.thread_id(context, context.parent)) == []
    refute Map.has_key?(World.fresh_shell(context), id)
    context
  end

  # --- helpers -----------------------------------------------------------------------------------

  defp open(context, title) do
    context = World.fork_thread(context, context.parent, title, %{"sideChat" => true})
    :ok = HalC2.Streams.subscribe(World.thread_id(context, title), self(), nil)
    context
  end

  defp ask(context, title, text) do
    assert %{"status" => "completed"} = World.finish_turn(context, title, text)
    context
  end

  defp send_on(context, title, text, instance, model) do
    World.post_message(context, title, text, %{
      "modelSelection" => %{"instanceId" => instance, "model" => model}
    })

    World.await_idle(context, title)
    assert %{"status" => "completed"} = World.latest_run(context, title)
    context
  end

  # The thread with a finished turn, which it has one of already in some scenarios.
  defp talked(context, thread) do
    if World.runs(context, thread) == [], do: ask(context, thread, "hello"), else: context
  end

  # A turn that goes on, and has said more than a digest holds.
  defp working(context, thread) do
    World.post_message(context, thread, "wait for the clamp")
    run = World.await_running(context, thread)

    for n <- 1..40, reduce: context do
      context ->
        text = "Part #{n}. " <> String.duplicate("clamp ", 60)
        at = World.iso_from_now(n)
        World.add_message(context, thread, "assistant", text, at, %{"runId" => run["id"]})
    end
  end

  # What the side chat's agent was told of the thread with its first message.
  defp told(context) do
    assert [%{"summaryText" => text}] =
             Enum.filter(
               World.entities(context, @side, "context-handoff"),
               &(&1["strategy"] == "manual_context")
             )

    text
  end

  defp prompt(context), do: context |> World.provider_prompts("codex") |> List.last()

  defp texts(context, title, which \\ fn _message -> true end) do
    context
    |> World.entities(title, "message")
    |> Enum.filter(which)
    |> Enum.sort_by(& &1["createdAt"])
    |> Enum.map(& &1["text"])
  end

  defp messages(items), do: Enum.filter(items, &(&1["type"] == "user_message"))

  # What the user sent the side chat itself, not what it was made with.
  defp own_messages(context) do
    of_parent = context |> texts(context.parent) |> MapSet.new()
    Enum.reject(texts(context, @side), &(&1 in of_parent))
  end

  defp set_mode(context, thread, mode) do
    {runtime_mode, _, _} = @modes[mode]

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.runtime-mode.set",
        "threadId" => World.thread_id(context, thread),
        "runtimeMode" => runtime_mode
      })

    assert World.thread(context, thread)["runtimeMode"] == runtime_mode
    context
  end

  @doc false
  # The `:fork_hook` of a merge-back (`HalC2.Orchestration.Fork`).
  def start_turn(test, context, thread, :merging, _id) do
    World.post_message(context, thread, "wait here")
    World.await_running(context, thread)
    send(test, :turn_started)
  end

  def start_turn(_test, _context, _thread, _stage, _id), do: :ok

  defp bring_back(context, thread) do
    HalC2.Orchestration.dispatch(%{
      "type" => "thread.merge_back",
      "commandId" => "cmd-#{System.unique_integer([:positive])}",
      "sourceThreadId" => World.thread_id(context, @side),
      "targetThreadId" => World.thread_id(context, thread),
      "sourcePoint" => %{"type" => "latest_stable"}
    })
  end

  defp stop_turn(context, thread) do
    assert {:ok, _} =
             HalC2.Orchestration.dispatch(%{
               "type" => "run.interrupt",
               "commandId" => "cmd-#{System.unique_integer([:positive])}",
               "threadId" => World.thread_id(context, thread),
               "runId" => World.latest_run(context, thread)["id"]
             })

    World.await_idle(context, thread)
    context
  end

  # The mode the latest turn was started in, as Codex was told it.
  defp turn_mode(context, title \\ @side) do
    own = provider_thread(context, title)

    %{"approvalPolicy" => approval, "sandboxPolicy" => %{"type" => sandbox}} =
      context
      |> World.codex_requests("turn/start")
      |> Enum.filter(&(&1["threadId"] == own))
      |> List.last()

    Enum.find_value(@modes, fn {mode, told} ->
      if match?({_, ^approval, ^sandbox}, told), do: mode
    end)
  end

  # Codex's own id of the conversation the thread's latest run is in.
  defp provider_thread(context, title) do
    id = World.latest_run(context, title)["providerThreadId"]

    get_in(World.entities(context, title, "provider-thread") |> Enum.find(&(&1["id"] == id)), [
      "nativeThreadRef",
      "nativeId"
    ])
  end

  defp types(context, title) do
    own = World.latest_run(context, title)["id"]
    for i <- World.entities(context, title, "turn-item"), i["runId"] == own, do: i["type"]
  end

  # A call of a tool, which the fake Codex makes none of.
  defp tool_call(context, title) do
    run = World.latest_run(context, title)["id"]
    World.add_item(context, title, "item-tool", "dynamic_tool", run, %{"toolName" => "search"})
  end

  # A worktree of the thread's own, without which files are never rewound.
  defp isolated(context, thread) do
    path = Path.join(context.mc.home, "worktrees/billing")
    World.git!(World.project(context).root, ["worktree", "add", "-q", "-b", "billing", path])
    World.patch_thread(context, thread, %{"worktreePath" => path, "branch" => "billing"})
  end

  defp rewindable(context, thread) do
    for n <- 1..2, reduce: context do
      context -> ask(context, thread, "write run-#{n}.txt")
    end
  end

  defp refused_rewind(context, thread) do
    cwd = World.thread(context, thread)["worktreePath"]

    assert %{reply: {:error, message}} =
             World.rollback(context, thread, 1, %{"restoreFiles" => true})

    assert File.exists?(Path.join(cwd, "run-2.txt"))
    message
  end

  defp delete(context, title) do
    assert {:ok, _} =
             HalC2.Orchestration.dispatch(%{
               "type" => "thread.delete",
               "commandId" => "cmd-#{System.unique_integer([:positive])}",
               "threadId" => World.thread_id(context, title)
             })

    :ok = HalC2.Streams.flush_shell(World.thread_id(context, title))
    context
  end

  # The refs the thread's checkpoints are kept in.
  defp checkpoint_refs(context, title) do
    scope = HalC2.Checkpoint.scope_id(World.thread_id(context, title))
    under = scope |> HalC2.Checkpoint.ref(0) |> Path.dirname()
    refs = World.git!(World.project(context).root, ["for-each-ref", "--format=%(refname)", under])
    String.split(refs, "\n", trim: true)
  end

  # Where the project's pull requests are, which is read off its remote's address alone.
  defp origin(context) do
    root = World.project(context).root
    World.git!(root, ["remote", "add", "origin", "https://github.com/acme/shop.git"])
  end

  defp link(context, title) do
    id = World.thread_id(context, title)

    assert {:ok, _} =
             HalC2.Orchestration.dispatch(%{
               "type" => "thread.pull-request.link",
               "commandId" => "cmd-#{System.unique_integer([:positive])}",
               "threadId" => id,
               "host" => "github.com",
               "repository" => "acme/shop",
               "number" => @pull_request,
               "url" => "https://github.com/acme/shop/pull/#{@pull_request}",
               "source" => "manual"
             })

    World.await_row(id, &(&1["pullRequests"] not in [nil, []]))
  end

  defp found(context, query) do
    {result, _context} =
      World.call!(context, "orchestration.searchThreads", %{"query" => query, "limit" => 20})

    result["matches"] |> Enum.map(& &1["threadId"]) |> Enum.uniq()
  end

  defp pending(context, title) do
    find = fn state ->
      Enum.find(StreamState.list(state, "runtime-request"), &(&1["status"] == "pending"))
    end

    context |> World.await_state(title, find) |> find.()
  end

  # The row clients are sent of `thread` says the side chat waits for the user, and what for.
  defp waits_on(context, thread, kind) do
    side = World.thread_id(context, @side)
    request = pending(context, @side)["id"]
    parent = World.thread_id(context, thread)

    World.await_row(parent, fn row ->
      for(
        %{"pendingRuntimeRequests" => requests} <- row["sideChats"] || [],
        r <- requests,
        do: r["id"]
      ) ==
        [request]
    end)

    assert %{
             "sideChats" => [
               %{
                 "threadId" => ^side,
                 "title" => @side,
                 "pendingRuntimeRequests" => [%{"id" => ^request, "kind" => ^kind}]
               }
             ]
           } = World.fresh_shell(context)[parent]
  end
end
