defmodule HalC2.Steps.Orchestration.Threads do
  @moduledoc "Steps for `features/mc/orchestration/threads.feature`."
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.Test.WsClient

  @model %{"instanceId" => "codex", "model" => "gpt-5.4"}

  # Threads the feature names but never created ("missing") keep their name as id.
  defp id(context, thread), do: (context[:threads] || %{})[thread] || thread

  defp create(context, thread, project, fields) do
    context
    |> put_in([:threads, thread], thread)
    |> Map.put(:thread, thread)
    |> World.command(
      Map.merge(
        %{
          "type" => "thread.create",
          "threadId" => thread,
          "projectId" => World.project(context, project).id,
          "title" => thread,
          "modelSelection" => @model
        },
        fields
      )
    )
  end

  defp thread_command(context, type, thread, fields \\ %{}),
    do:
      World.command(
        context,
        Map.merge(%{"type" => type, "threadId" => id(context, thread)}, fields)
      )

  defp ok!(context) do
    assert {:ok, _} = context.reply, "command failed: #{inspect(context.reply)}"
    Map.delete(context, :reply)
  end

  # The last change the thread's log recorded for the thread entity itself.
  defp last_thread_patch(context, thread) do
    id = id(context, thread)

    context
    |> World.events(thread)
    |> Enum.filter(&(&1.kind == "thread" and &1.entity == id))
    |> List.last()
    |> Map.fetch!(:patch)
  end

  defp mark(context), do: World.thread(context, context.thread)["titleRegeneration"]

  defp await_mark_cleared(context) do
    World.await_state(context, context.thread, fn state ->
      HalC2.StreamState.get(state, "thread")[context.thread]["titleRegeneration"] == nil
    end)

    context
  end

  # A thread with a conversation and a title regeneration in flight (as test setup,
  # with no writer running yet).
  defp regenerating(context, thread, request_id) do
    context =
      context
      |> World.named_thread(thread, nil, %{"title" => "Old title"})
      |> World.add_message(thread, "user", "Fix the login redirect loop")
      |> World.add_message(thread, "assistant", "The redirect loop is fixed.")

    World.patch_thread(context, thread, %{
      "titleRegeneration" => %{"requestId" => request_id, "startedAt" => World.iso_from_now(0)}
    })

    Map.put(context, :title_before, "Old title")
  end

  defp regenerate(context, thread),
    do: thread_command(context, "thread.metadata.update", thread, %{"regenerateTitle" => true})

  # A scenario keeps the day its setup saw, so one that runs across midnight compares alike.
  defp on_day(context, time), do: "#{context.utc_day}T#{time}:00.000Z"

  # --- creating -------------------------------------------------------------------

  step "a client creates thread {string} in {string} titled {string}",
       %{args: [thread, project, title]} = context do
    create(context, thread, project, %{"title" => title})
  end

  step "a client creates thread {string} in {string} on branch {string} in worktree {string}",
       %{args: [thread, project, branch, worktree]} = context do
    create(context, thread, project, %{"branch" => branch, "worktreePath" => worktree})
  end

  step "a client creates thread {string} in {string} again",
       %{args: [thread, project]} = context do
    context
    |> Map.put(:thread_before, World.thread(context, thread))
    |> create(thread, project, %{"title" => "Another title"})
  end

  step "thread {string} exists with title {string}", %{args: [thread, title]} = context do
    assert {:ok, _} = context.reply
    assert World.thread(context, thread)["title"] == title
    context
  end

  step "a thread-created event is recorded for {string}", %{args: [thread]} = context do
    [first | _] = World.events(context, thread)
    assert first.kind == "thread" and first.entity == thread
    assert %{"s" => %{"id" => ^thread, "createdAt" => created}} = first.patch
    assert is_binary(created)
    context
  end

  step "the thread's runtime mode is {string} and its interaction mode is {string}",
       %{args: [runtime, interaction]} = context do
    thread = World.thread(context, context.thread)
    assert thread["runtimeMode"] == runtime
    assert thread["interactionMode"] == interaction
    context
  end

  step "thread {string} records branch {string} and worktree {string}",
       %{args: [thread, branch, worktree]} = context do
    assert {:ok, _} = context.reply
    assert %{"branch" => ^branch, "worktreePath" => ^worktree} = World.thread(context, thread)
    context
  end

  step "thread {string} is unchanged", %{args: [thread]} = context do
    assert World.thread(context, thread) == context.thread_before
    context
  end

  step "a client archives thread {string}", %{args: [thread]} = context do
    thread_command(context, "thread.archive", thread)
  end

  step "a client dispatches a command of a type the MC does not serve", context do
    context
    |> Map.put(:unserved_type, "thread.teleport")
    |> World.command(%{"type" => "thread.teleport", "threadId" => "t1"})
  end

  step "the command fails saying that type {string}", %{args: [message]} = context do
    assert {:error, error, _} = context.reply
    assert error == "#{context.unserved_type} #{message}"
    context
  end

  # --- metadata -------------------------------------------------------------------

  step "thread {string} exists in {string} titled {string}",
       %{args: [thread, project, title]} = context do
    World.named_thread(context, thread, project, %{"title" => title})
  end

  step "a client updates the metadata of {string} with title {string}",
       %{args: [thread, title]} = context do
    thread_command(context, "thread.metadata.update", thread, %{"title" => title})
  end

  step "a thread-metadata-updated event is recorded", context do
    assert {:ok, _} = context.reply
    title = World.thread(context, context.thread)["title"]

    assert %{"s" => %{"title" => ^title, "updatedAt" => _}} =
             last_thread_patch(context, context.thread)

    context
  end

  @fields %{
    "branch" => "branch",
    "worktree path" => "worktreePath",
    "runtime mode" => "runtimeMode",
    "interaction mode" => "interactionMode"
  }

  step ~r/^a client updates the metadata of "(?<thread>[^"]+)" with (?<field>branch|worktree path) set to "(?<value>[^"]*)"$/,
       %{args: [thread, field, value]} = context do
    context
    |> Map.put(:thread_before, World.thread(context, thread))
    |> thread_command("thread.metadata.update", thread, %{
      @fields[field] => value
    })
  end

  step ~r/^thread "(?<thread>[^"]+)" has (?<field>branch|worktree path|runtime mode|interaction mode) "(?<value>[^"]*)"$/,
       %{args: [thread, field, value]} = context do
    assert {:ok, _} = context.reply
    key = @fields[field]
    after_update = World.thread(context, thread)
    assert after_update[key] == value

    # Only the named field (and the update time) moved, and a mode that changed moves
    # the thread's selection revision by one (`HalC2.Orchestration.Selection`).
    before = context.thread_before
    revision = HalC2.Orchestration.Selection.revision(before)

    moved? = key in ~w(runtimeMode interactionMode) and before[key] != value

    assert HalC2.Orchestration.Selection.revision(after_update) ==
             if(moved?, do: revision + 1, else: revision)

    assert Map.drop(after_update, [key, "updatedAt", "selectionRevision"]) ==
             Map.drop(before, [key, "updatedAt", "selectionRevision"])

    context
  end

  step "thread {string} is in worktree {string}", %{args: [thread, worktree]} = context do
    World.named_thread(context, thread, nil, %{"branch" => "main", "worktreePath" => worktree})
  end

  step "a client updates the branch of {string} expecting worktree {string}",
       %{args: [thread, worktree]} = context do
    thread_command(context, "thread.metadata.update", thread, %{
      "branch" => "other",
      "expectedWorktreePath" => worktree
    })
  end

  step "the branch of {string} is unchanged", %{args: [thread]} = context do
    assert World.thread(context, thread)["branch"] == "main"
    context
  end

  # --- title regeneration ---------------------------------------------------------

  step "thread {string} has user and assistant messages", %{args: [thread]} = context do
    context
    |> World.named_thread(thread, nil, %{"title" => "Old title"})
    |> World.add_message(thread, "user", "Fix the login redirect loop")
    |> World.add_message(thread, "assistant", "The redirect loop is fixed.")
  end

  step "a client updates the metadata of {string} asking to regenerate the title",
       %{args: [thread]} = context do
    context
    |> World.text_writers([:codex], %{"title" => "Login redirect fix"})
    |> Map.put(:command_id, "cmd-regenerate")
    |> thread_command("thread.metadata.update", thread, %{
      "regenerateTitle" => true,
      "commandId" => "cmd-regenerate"
    })
  end

  step "thread {string} shows title regeneration started by that command",
       %{args: [thread]} = context do
    assert {:ok, _} = context.reply
    id = context.command_id

    # The mark may already be cleared by a fast writer; the log keeps the change.
    assert Enum.any?(World.events(context, thread), fn event ->
             event.kind == "thread" and
               match?(%{"s" => %{"titleRegeneration" => %{"requestId" => ^id}}}, event.patch)
           end)

    context
  end

  step "a new title is generated from the thread's messages and its previous title", context do
    World.await_state(context, context.thread, fn state ->
      HalC2.StreamState.get(state, "thread")[context.thread]["title"] == "Login redirect fix"
    end)

    assert mark(context) == nil
    assert [%{"prompt" => prompt}] = World.text_calls(context)
    assert prompt =~ "Fix the login redirect loop"
    assert prompt =~ "The redirect loop is fixed."
    assert prompt =~ "Old title"
    context
  end

  step "thread {string} is regenerating its title", %{args: [thread]} = context do
    regenerating(context, thread, "cmd-earlier")
  end

  step "thread {string} is regenerating its title for request {string}",
       %{args: [thread, request]} = context do
    regenerating(context, thread, request)
  end

  step "the generated title equals the current title", context do
    context
    |> World.text_writers([:codex], %{"title" => context.title_before})
    |> regenerate(context.thread)
    |> ok!()
    |> await_mark_cleared()
    |> tap(&assert([_] = World.text_calls(&1)))
  end

  step "title generation fails", context do
    System.put_env("FAKE_TEXT_FAIL", "model unavailable")

    context
    |> World.text_writers([:codex])
    |> regenerate(context.thread)
    |> ok!()
    |> await_mark_cleared()
    |> tap(&assert([_] = World.text_calls(&1)))
  end

  step "thread {string} keeps its title", %{args: [thread]} = context do
    assert World.thread(context, thread)["title"] == context.title_before
    context
  end

  step "the title regeneration mark is cleared", context do
    await_mark_cleared(context)
  end

  step "the row of {string} says the title of that request could not be made",
       %{args: [thread]} = context do
    request =
      context
      |> World.events(thread)
      |> Enum.reverse()
      |> Enum.find_value(&get_in(&1.patch, ["s", "titleRegeneration", "requestId"]))

    assert is_binary(request) and request != "cmd-earlier"
    :ok = HalC2.Streams.flush_shell(World.thread_id(context, thread))
    assert World.row(context, thread)["titleFailed"] == %{"requestId" => request}
    context
  end

  step "the user asks for a title again and gets the one {string} has",
       %{args: [thread]} = context do
    System.delete_env("FAKE_TEXT_FAIL")

    context =
      context
      |> World.text_writers([:codex], %{"title" => context.title_before})
      |> regenerate(thread)
      |> ok!()
      |> await_mark_cleared()

    assert World.thread(context, thread)["title"] == context.title_before
    context
  end

  step "the row of {string} says nothing of a title that could not be made",
       %{args: [thread]} = context do
    :ok = HalC2.Streams.flush_shell(World.thread_id(context, thread))
    assert %{"title" => title} = row = World.row(context, thread)
    assert title == context.title_before
    refute Map.has_key?(row, "titleFailed")
    context
  end

  step "thread {string} has no messages", %{args: [thread]} = context do
    context |> World.named_thread(thread) |> World.text_writers([:codex])
  end

  step "a client asks to regenerate the title of {string}", %{args: [thread]} = context do
    regenerate(context, thread)
  end

  step "the title regeneration mark is cleared without asking a model", context do
    assert {:ok, _} = context.reply
    await_mark_cleared(context)
    assert World.text_calls(context) == []
    context
  end

  step "a client completes title regeneration {string} with title {string}",
       %{args: [request, title]} = context do
    thread_command(context, "thread.title.regeneration.complete", context.thread, %{
      "requestId" => request,
      "title" => title
    })
  end

  step "a completion for a different request id changes nothing", context do
    assert mark(context) == nil
    # A newer regeneration is in flight; a stale completion must not land.
    World.patch_thread(context, context.thread, %{
      "titleRegeneration" => %{"requestId" => "r-new", "startedAt" => World.iso_from_now(0)}
    })

    before = World.thread(context, context.thread)

    context =
      context
      |> thread_command("thread.title.regeneration.complete", context.thread, %{
        "requestId" => "r-stale",
        "title" => "Stale"
      })
      |> ok!()

    assert World.thread(context, context.thread) == before
    context
  end

  # --- archive, delete ------------------------------------------------------------

  step "thread {string} is not archived", %{args: [thread]} = context do
    assert World.thread(context, thread)["archivedAt"] == nil
    context
  end

  step "a client unarchives {string}", %{args: [thread]} = context do
    thread_command(context, "thread.unarchive", thread)
  end

  step "a thread-archived event is recorded", context do
    archived = World.thread(context, context.thread)["archivedAt"]
    assert %{"s" => %{"archivedAt" => ^archived}} = last_thread_patch(context, context.thread)
    context
  end

  step "a thread-unarchived event is recorded", context do
    assert {:ok, _} = context.reply
    assert %{"s" => %{"archivedAt" => nil}} = last_thread_patch(context, context.thread)
    context
  end

  step "thread {string} holds two messages the user queued, paused by a Stop",
       %{args: [thread]} = context do
    World.held_queue(context, thread, ["first", "second"])
  end

  step "both queued runs are cancelled", context do
    assert {:ok, _} = context.reply
    runs = World.entities(context, context.thread, "run")
    queued = Enum.filter(runs, &(&1["id"] in context.queued))
    assert length(queued) == 2
    assert Enum.all?(queued, &(&1["status"] == "cancelled" and &1["queuePosition"] == nil))
    context
  end

  # A thread is archived with nothing running (thread-organization.feature), so the
  # queue is one a Stop held.
  step "thread {string} was archived with a queued message", %{args: [thread]} = context do
    context
    |> World.held_queue(thread, ["later"])
    |> thread_command("thread.archive", thread)
    |> ok!()
  end

  step "the queued message stays cancelled", context do
    assert {:ok, _} = context.reply
    [queued] = context.queued
    run = Enum.find(World.entities(context, context.thread, "run"), &(&1["id"] == queued))
    assert run["status"] == "cancelled"
    context
  end

  # Archived while idle (a running thread is not archived, thread-organization.feature),
  # then sent a turn and a message to queue behind it.
  step "thread {string} was archived, then given a running turn and a message queued after it",
       %{args: [thread]} = context do
    context
    |> World.named_thread(thread)
    |> thread_command("thread.archive", thread)
    |> ok!()
    |> World.running_turn(thread)
    |> World.queue_message(thread, "after archiving")
  end

  step "the queued message is still queued", context do
    running = context.running

    World.await_thread(
      context,
      context.thread,
      &match?(%{^running => %{"status" => "interrupted"}}, HalC2.StreamState.get(&1, "run"))
    )

    [queued] = context.queued
    run = Enum.find(World.entities(context, context.thread, "run"), &(&1["id"] == queued))
    assert run["status"] == "queued"
    context
  end

  step "the agent of {string} answers and its turn ends", %{args: [thread]} = context do
    answer = %{"type" => "agentMessage", "id" => "msg-archived", "text" => "Done all the same."}

    context
    |> World.codex_notify(thread, "item/started", %{"item" => %{answer | "text" => ""}})
    |> World.codex_notify(thread, "item/completed", %{"item" => answer})
    |> World.complete_codex_turn(thread)
  end

  step "the answer of {string} is kept and its run is completed",
       %{args: [thread]} = context do
    running = context.running

    World.await_thread(
      context,
      thread,
      &match?(%{^running => %{"status" => "completed"}}, HalC2.StreamState.get(&1, "run"))
    )

    assert ["Done all the same."] =
             for(
               %{"type" => "assistant_message", "runId" => ^running} = item <-
                 World.entities(context, thread, "turn-item"),
               do: item["text"]
             )

    context
  end

  step "the provider session of the archived {string} stops with the reason {string}",
       %{args: [thread, reason]} = context do
    World.await_thread(
      context,
      thread,
      &match?(
        [%{"status" => "stopped", "stopReason" => ^reason}],
        HalC2.StreamState.list(&1, "provider-session")
      )
    )

    context
  end

  step "the message queued in {string} has not started", %{args: [thread]} = context do
    [queued] = context.queued
    run = Enum.find(World.entities(context, thread, "run"), &(&1["id"] == queued))
    assert run["status"] == "queued"
    context
  end

  step "the queued message starts", context do
    assert {:ok, _} = context.reply
    World.await_latest_run(context, context.thread, "running")
    context
  end

  @changes %{
    "record a visit to" => {"thread.visit", :now},
    "rename" => {"thread.metadata.update", %{"title" => "Renamed"}},
    "archive" => {"thread.archive", %{}},
    "pin" => {"thread.pin", %{"orderKey" => "a0"}},
    "snooze" => {"thread.snooze", :tomorrow},
    "settle" => {"thread.settle", %{}},
    "mark unread" => {"thread.mark-unread", %{}},
    "change the model of" => {"thread.model-selection.set", :model},
    "link a pull request to" =>
      {"thread.pull-request.link",
       %{
         "host" => "github.com",
         "repository" => "acme/demo",
         "number" => 5,
         "url" => "https://github.com/acme/demo/pull/5",
         "source" => "manual"
       }}
  }

  step ~r/^a client tries to (?<change>record a visit to|rename|archive|pin|snooze|settle|mark unread|change the model of|link a pull request to) "(?<thread>[^"]+)"$/,
       %{args: [change, thread]} = context do
    {type, fields} = Map.fetch!(@changes, change)

    fields =
      case fields do
        :now -> %{"visitedAt" => World.iso_from_now(0)}
        :tomorrow -> %{"snoozedUntil" => World.iso_from_now(86_400_000)}
        :model -> %{"modelSelection" => @model}
        fields -> fields
      end

    thread_command(context, type, thread, fields)
  end

  step ~r/^thread "(?<thread>[^"]+)" was deleted at (?<time>\d\d:\d\d)$/,
       %{args: [thread, time]} = context do
    context = Map.put(context, :utc_day, Date.utc_today())

    context
    |> World.named_thread(thread)
    |> World.patch_thread(thread, %{"deletedAt" => on_day(context, time)})
  end

  step ~r/^a client deletes "(?<thread>[^"]+)" again at (?<time>\d\d:\d\d)$/,
       %{args: [thread, _time]} = context do
    thread_command(context, "thread.delete", thread)
  end

  step ~r/^thread "(?<thread>[^"]+)" still records (?<time>\d\d:\d\d) as the time it was deleted$/,
       %{args: [thread, time]} = context do
    assert {:ok, _} = context.reply
    assert World.thread(context, thread)["deletedAt"] == on_day(context, time)
    context
  end

  step "thread {string} records when it was deleted", %{args: [thread]} = context do
    assert {:ok, _} = context.reply
    assert is_binary(World.thread(context, thread)["deletedAt"])
    context
  end

  step "{string} no longer appears among the project's threads", %{args: [thread]} = context do
    project = World.project(context).id
    World.await_row(thread, &(&1["deletedAt"] != nil))

    live =
      for {{_mc, id}, {"thread", row}} <- HalC2.Shell.rows(),
          row["projectId"] == project and row["deletedAt"] == nil,
          do: id

    refute thread in live
    context
  end

  step "thread {string} has a live provider session", %{args: [thread]} = context do
    context =
      context
      |> World.providers()
      |> World.named_thread(thread)
      |> World.dispatch_message(thread, "Hi")
      |> ok!()

    World.await_latest_run(context, thread, "completed")
    [pid] = for {pid, _} <- Registry.lookup(HalC2.Codex.Registry, thread), do: pid
    assert [%{"status" => status}] = World.entities(context, thread, "provider-session")
    assert status != "stopped"
    Map.put(context, :runtime, pid)
  end

  step "the provider session of {string} is stopped before {string} is removed",
       %{args: [thread, _]} = context do
    assert {:ok, _} = context.reply

    assert [%{"status" => "stopped", "id" => session}] =
             World.entities(context, thread, "provider-session")

    refute Process.alive?(context.runtime)

    # The session stops in the same commit that deletes the thread, never after it.
    events = World.events(context, thread)
    stopped = Enum.find(events, &(&1.entity == session and &1.patch["s"]["status"] == "stopped"))
    deleted = Enum.find(events, &(&1.kind == "thread" and is_binary(&1.patch["s"]["deletedAt"])))
    assert stopped.seq <= deleted.seq
    context
  end

  # On a socket of its own: the row is sent before the client that deletes has its
  # reply, and a socket waiting for a reply drops what arrives first.
  step "a client subscribes to the shell", context do
    client = HalC2.Test.Mc.sub(World.client(context, "subscriber"), 900, %{"type" => "shell"})
    {%{"t" => "shell"} = frame, client} = HalC2.Test.WsClient.recv(client, 1_000)
    context |> World.put_client("subscriber", client) |> Map.put(:shell_frame, frame)
  end

  step "the subscriber receives a thread-removed event for {string}",
       %{args: [thread]} = context do
    assert {:ok, _} = context.reply

    {frame, client} =
      HalC2.Test.Mc.await(World.client(context, "subscriber"), fn frame ->
        frame["t"] == "shell.rows" and
          Enum.any?(
            frame["rows"],
            &match?([^thread, "thread", %{"deletedAt" => d}] when is_binary(d), &1)
          )
      end)

    assert frame["id"] == 900
    World.put_client(context, "subscriber", client)
  end

  # --- read state -----------------------------------------------------------------

  step "thread {string} has a completed turn the user has not seen",
       %{args: [thread]} = context do
    context = World.named_thread(context, thread)
    World.add_run(context, thread, "completed", World.iso_from_now(-60_000))
  end

  step "a client records a visit to {string}", %{args: [thread]} = context do
    at = World.iso_from_now(0)

    context
    |> Map.put(:visited_at, at)
    |> thread_command("thread.visit", thread, %{"visitedAt" => at})
  end

  step "thread {string} is read as of that visit", %{args: [thread]} = context do
    assert {:ok, _} = context.reply
    visited = World.thread(context, thread)["lastVisitedAt"]
    assert visited == context.visited_at
    run = World.latest_run(context, thread)
    assert visited >= run["completedAt"]
    assert World.await_row(thread, &(&1["lastVisitedAt"] == visited))
    context
  end

  step ~r/^thread "(?<thread>[^"]+)" was visited at (?<time>\d\d:\d\d)$/,
       %{args: [thread, time]} = context do
    context = Map.put(context, :utc_day, Date.utc_today())

    context
    |> World.named_thread(thread)
    |> thread_command("thread.visit", thread, %{"visitedAt" => on_day(context, time)})
    |> ok!()
  end

  step ~r/^thread "(?<thread>[^"]+)" is still read as of (?<time>\d\d:\d\d)$/,
       %{args: [thread, time]} = context do
    assert {:ok, _} = context.reply
    assert World.thread(context, thread)["lastVisitedAt"] == on_day(context, time)
    context
  end

  step "thread {string} was visited", %{args: [thread]} = context do
    context
    |> World.named_thread(thread)
    |> thread_command("thread.visit", thread, %{"visitedAt" => World.iso_from_now(0)})
    |> ok!()
  end

  # Its one turn is still running: nothing has finished that could be unread.
  step "thread {string} exists in {string} and has no completed run",
       %{args: [thread, project]} = context do
    context |> World.named_thread(thread, project) |> World.add_run(thread, "running")
  end

  step "thread {string} was last visited just before its latest turn finished",
       %{args: [thread]} = context do
    assert {:ok, _} = context.reply
    completed = World.latest_run(context, thread)["completedAt"]
    expected = HalC2.Projection.JS.iso(HalC2.Projection.JS.epoch_ms(completed) - 1)
    assert World.thread(context, thread)["lastVisitedAt"] == expected
    context
  end

  step "a thread-marked-unread event is recorded", context do
    visited = World.thread(context, context.thread)["lastVisitedAt"]
    assert %{"s" => %{"lastVisitedAt" => ^visited}} = last_thread_patch(context, context.thread)
    context
  end

  step ~r/^thread "(?<thread>[^"]+)" was last updated at (?<time>\d\d:\d\d)$/,
       %{args: [thread, time]} = context do
    context = context |> World.named_thread(thread) |> Map.put(:utc_day, Date.utc_today())
    World.patch_thread(context, thread, %{"updatedAt" => on_day(context, time)})
    Map.put(context, :updated_at, World.row(context, thread)["updatedAt"])
  end

  step ~r/^the last activity of thread "(?<thread>[^"]+)" is still (?<time>\d\d:\d\d)$/,
       %{args: [thread, time]} = context do
    assert {:ok, _} = context.reply
    assert World.thread(context, thread)["updatedAt"] == on_day(context, time)
    visited = World.thread(context, thread)["lastVisitedAt"]
    row = World.await_row(World.thread_id(context, thread), &(&1["lastVisitedAt"] == visited))
    assert row["updatedAt"] == context.updated_at
    context
  end

  # --- modes ----------------------------------------------------------------------

  step ~r/^a client sets the (?<mode>runtime mode|interaction mode) of "(?<thread>[^"]+)" to "(?<value>[^"]+)"$/,
       %{args: [mode, thread, value]} = context do
    {type, key} =
      case mode do
        "runtime mode" -> {"thread.runtime-mode.set", "runtimeMode"}
        "interaction mode" -> {"thread.interaction-mode.set", "interactionMode"}
      end

    context
    |> Map.put(:thread_before, World.thread(context, thread))
    |> thread_command(type, thread, %{key => value})
  end

  @codex_policies %{
    "approval-required" => "untrusted",
    "auto-accept-edits" => "on-request",
    "full-access" => "never"
  }

  step ~r/^the next turn of "(?<thread>[^"]+)" starts with (?<mode>runtime mode|interaction mode) "(?<value>[^"]+)"$/,
       %{args: [thread, mode, value]} = context do
    context = context |> World.providers() |> World.dispatch_message(thread, "Hi") |> ok!()
    World.await_latest_run(context, thread, "completed")
    [turn] = World.codex_requests(context, "turn/start")

    case mode do
      "runtime mode" -> assert turn["approvalPolicy"] == @codex_policies[value]
      "interaction mode" -> assert turn["collaborationMode"]["mode"] == value
    end

    context
  end

  # --- parent runs ----------------------------------------------------------------

  step "a running turn in thread {string} created thread {string}",
       %{args: [parent, child]} = context do
    context
    |> World.running_turn(parent)
    |> World.named_thread(child, nil, %{"title" => "Child work"})
    |> Map.merge(%{parent: parent, child: child})
  end

  step "the creation is recorded on the parent", context do
    run =
      Enum.find(World.entities(context, context.parent, "run"), &(&1["id"] == context.running))

    World.command(context, %{
      "type" => "thread.created.record",
      "parentThreadId" => context.parent,
      "parentRunId" => run["id"],
      "parentNodeId" => run["rootNodeId"],
      "targetThreadId" => context.child,
      "targetRunId" => nil
    })
  end

  step "the parent's timeline links to {string} and the run that created it",
       %{args: [child]} = context do
    assert {:ok, _} = context.reply
    items = HalC2.Projection.Timeline.local_items(World.state(context, context.parent))

    assert %{"runId" => run_id, "title" => "Child work", "targetModel" => "gpt-5.4"} =
             Enum.find(items, &(&1["type"] == "thread_created" and &1["targetThreadId"] == child))

    assert run_id == context.running
    context
  end

  # --- subagents ------------------------------------------------------------------

  step "the provider in {string} starts a subagent with a thread of its own",
       %{args: [parent]} = context do
    ids = %{
      thread: id(context, parent),
      run: "run-parent",
      root_node: "node:root:run-parent",
      provider_thread: "pt-parent",
      driver: "codex"
    }

    sub =
      HalC2.Orchestration.NativeSubagent.start(ids, "agent-1", %{"prompt" => "Map the routes"})

    context |> put_in([:threads, "subagent"], sub.child) |> Map.put(:subagent, sub.child)
  end

  step "the subagent's thread has no title regeneration mark", context do
    thread = World.thread(context, "subagent")
    assert thread["title"] != nil
    assert thread["titleRegeneration"] == nil
    context
  end

  step "its title can be regenerated", context do
    context =
      context
      |> World.text_writers([:codex], %{"title" => "Route map"})
      |> regenerate("subagent")
      |> ok!()

    World.await_state(context, "subagent", fn state ->
      thread = HalC2.StreamState.get(state, "thread")[context.subagent]
      thread["title"] == "Route map" and thread["titleRegeneration"] == nil
    end)

    context
  end

  # --- cleanup on archive and delete ------------------------------------------------

  # Terminals of the thread, running, each with output it saved to disk.
  defp open_terminals(context, thread, ids) do
    context =
      if (context[:threads] || %{})[thread],
        do: context,
        else: World.named_thread(context, thread)

    thread_id = id(context, thread)
    cwd = HalC2.Test.Mc.tmp_dir(context.mc, "terminal")
    cleanup_runs_recorded()

    pids =
      for terminal <- ids do
        World.open_terminal(thread_id, cwd, terminal)
        HalC2.Terminal.put_scrollback(thread_id, terminal, "$ make #{terminal}\nbuilt\n")

        [pid] =
          for {pid, _} <- Registry.lookup(HalC2.Terminal.Registry, {thread_id, terminal}), do: pid

        pid
      end

    assert length(HalC2.Terminal.saved_scrollback(thread_id)) == length(ids)
    Map.merge(context, %{thread: thread, terminals: pids})
  end

  # Cleanup is recorded work that runs after the command's reply: with the effects
  # worker up, `drained/1` can wait for it.
  defp cleanup_runs_recorded, do: HalC2.Test.Mc.ensure(HalC2.Orchestration.Effects)

  defp drained(context) do
    assert {:ok, _} = context.reply
    :ok = HalC2.Orchestration.Effects.drain(id(context, context.thread), 20_000)
    context
  end

  defp terminals_closed(context) do
    context = drained(context)
    assert Enum.all?(context.terminals, &(not Process.alive?(&1)))
    thread_id = id(context, context.thread)

    assert Registry.select(HalC2.Terminal.Registry, [{{{thread_id, :_}, :"$1", :_}, [], [:"$1"]}]) ==
             []

    context
  end

  defp saved_output_deleted(context) do
    assert HalC2.Terminal.saved_scrollback(id(context, context.thread)) == []
    context
  end

  step "thread {string} has two open terminals with saved output", %{args: [thread]} = context do
    open_terminals(context, thread, ["term-1", "term-2"])
  end

  step "thread {string} has an open terminal with saved output", %{args: [thread]} = context do
    open_terminals(context, thread, ["term-1"])
  end

  step("both terminals are closed", context, do: terminals_closed(context))
  step("the terminal is closed", context, do: terminals_closed(context))
  step("their saved output is deleted", context, do: saved_output_deleted(context))
  step("its saved output is deleted", context, do: saved_output_deleted(context))

  # A provider-lane effect of the thread, held where it starts until the scenario
  # lets it finish: cleanup queued behind provider work would wait for it.
  step "provider work for {string} is still running", %{args: [thread]} = context do
    thread_id = id(context, thread)
    World.put_app_env(:effects_hook, {__MODULE__, :hold_effect, [self(), thread_id]})

    HalC2.Orchestration.Effects.enqueue(thread_id, "provider-turn.start", %{
      "runId" => "run-held"
    })

    receive do
      {:effect_held, effect, pid} -> Map.put(context, :held_effect, {effect, pid})
    after
      10_000 -> flunk("the provider work never started")
    end
  end

  @doc false
  def hold_effect(
        test,
        thread,
        :execute,
        %{"threadId" => thread, "type" => "provider-turn.start"} = record
      ) do
    id = record["id"]
    send(test, {:effect_held, id, self()})

    receive do
      {:release_effect, ^id} -> :ok
    after
      30_000 -> :ok
    end
  end

  def hold_effect(_test, _thread, _stage, _record), do: :ok

  step "the terminal of {string} is opened again with new output", %{args: [thread]} = context do
    thread_id = id(context, thread)
    World.open_terminal(thread_id, HalC2.Test.Mc.tmp_dir(context.mc, "terminal"), "term-1")
    HalC2.Terminal.put_scrollback(thread_id, "term-1", "$ make again\nbuilt\n")

    [pid] =
      for {pid, _} <- Registry.lookup(HalC2.Terminal.Registry, {thread_id, "term-1"}), do: pid

    Map.put(context, :reopened, pid)
  end

  step "the provider work finishes", context do
    {effect, pid} = context.held_effect
    send(pid, {:release_effect, effect})
    drained(context)
  end

  step "the reopened terminal is still running", context do
    thread_id = id(context, context.thread)
    assert Process.alive?(context.reopened)
    assert [{pid, _}] = Registry.lookup(HalC2.Terminal.Registry, {thread_id, "term-1"})
    assert pid == context.reopened
    context
  end

  step "its new output is kept", context do
    assert [{"term-1", output}] = HalC2.Terminal.saved_scrollback(id(context, context.thread))
    assert output =~ "make again"
    context
  end

  step "thread {string} is idle with a live provider session that left work running in the background",
       %{args: [thread]} = context do
    context = World.providers(context)

    # thread-organization.feature's background has made it already.
    context =
      if (context[:threads] || %{})[thread],
        do: Map.put(context, :thread, thread),
        else: World.named_thread(context, thread)

    context = context |> World.dispatch_message(thread, "Hi") |> ok!()
    World.await_latest_run(context, thread, "completed")
    # The session's runtime outlives the turn: the provider process stays up.
    [pid] = for {pid, _} <- Registry.lookup(HalC2.Codex.Registry, id(context, thread)), do: pid
    assert [%{"status" => status}] = World.entities(context, thread, "provider-session")
    assert status != "stopped"
    Map.put(context, :runtime, pid)
  end

  # "waiting": the provider finished the run and the thread has not settled it, as a
  # thread imported from T3 Code can hold one; this MC records none itself.
  step "its provider finished the latest turn of {string}, which has not settled",
       %{args: [thread]} = context do
    [run] = World.entities(context, thread, "run")
    World.put_entity(context, thread, "run", run["id"], %{"s" => %{"status" => "waiting"}})
  end

  step "the latest turn of {string} is completed", %{args: [thread]} = context do
    assert [%{"status" => "completed"}] = World.entities(context, thread, "run")
    context
  end

  step "the provider session of {string} is stopped with the reason {string}",
       %{args: [thread, reason]} = context do
    assert {:ok, _} = context.reply

    assert [%{"status" => "stopped", "stopReason" => ^reason}] =
             World.entities(context, thread, "provider-session")

    context
  end

  step "the background work ends with it", context do
    refute Process.alive?(context.runtime)
    assert Registry.lookup(HalC2.Codex.Registry, id(context, context.thread)) == []
    context
  end

  # A pending upload the thread then claims, as a message, an answer or a recording
  # claims one (`HalC2.Attachments.claim/2`).
  defp claimed_file(thread_id, name) do
    cleanup_runs_recorded()
    id = "pending-#{HalC2.Environment.uuid4()}"
    bytes = "bytes of #{name}"
    File.mkdir_p!(HalC2.Attachments.dir())
    File.write!(Path.join(HalC2.Attachments.dir(), id <> Path.extname(name)), bytes)

    {:ok, [claimed]} =
      HalC2.Attachments.claim(thread_id, [
        %{"id" => id, "name" => name, "sizeBytes" => byte_size(bytes), "type" => "file"}
      ])

    path = HalC2.Attachments.path(claimed)
    assert File.regular?(path)
    {claimed, path}
  end

  defp thread_files(thread_id) do
    prefix = HalC2.Attachments.thread_segment(thread_id) <> "-"

    case File.ls(HalC2.Attachments.dir()) do
      {:ok, names} -> Enum.filter(names, &String.starts_with?(&1, prefix))
      {:error, _} -> []
    end
  end

  step "thread {string} has messages with two attached files", %{args: [thread]} = context do
    context = World.named_thread(context, thread)
    thread_id = id(context, thread)

    files =
      for name <- ["plan.md", "trace.txt"] do
        {claimed, path} = claimed_file(thread_id, name)

        World.add_message(context, thread, "user", "See #{name}", nil, %{
          "attachments" => [claimed]
        })

        path
      end

    # One of them is gone before the thread is.
    File.rm!(hd(files))
    Map.put(context, :attached, files)
  end

  defp attachments_removed(context) do
    context = drained(context)
    assert Enum.all?(context.attached, &(not File.exists?(&1)))
    assert thread_files(id(context, context.thread)) == []
    context
  end

  step("both attached files are removed from the MC's attachment storage", context,
    do: attachments_removed(context)
  )

  step "a file that is already gone does not stop the rest from being removed", context do
    [gone, other] = context.attached
    refute File.exists?(gone)
    refute File.exists?(other)
    context
  end

  step "the user answered a question in thread {string} with an attached file",
       %{args: [thread]} = context do
    context = World.named_thread(context, thread)
    {claimed, path} = claimed_file(id(context, thread), "screenshot.png")

    World.put_entity(context, thread, "turn-item", "turn-item:question:q1", %{
      "s" => %{
        "id" => "turn-item:question:q1",
        "type" => "user_input_request",
        "status" => "completed",
        "requestId" => "runtime-request:q1",
        "questionAnswer" => %{
          "requestId" => "runtime-request:q1",
          "answers" => %{"q1" => "Here"},
          "attachmentsByQuestionId" => %{"q1" => [claimed]}
        }
      }
    })

    Map.put(context, :attached, [path])
  end

  # The MC keeps no separate extracted text: the answer's text names the file, and
  # nothing of the thread stays in the storage.
  step(
    "the attached file and its extracted text are removed from the MC's attachment storage",
    context,
    do: attachments_removed(context)
  )

  step "an agent in thread {string} recorded the preview", %{args: [thread]} = context do
    context =
      context
      |> World.create_project("demo")
      |> World.create_project("elsewhere")
      |> World.named_thread("origin", "elsewhere")
      |> World.named_thread(thread, "demo")

    # The thread t1 was forked from has a recording of its own, which t1's fork copied.
    {origin, origin_path} = claimed_file(id(context, "origin"), "origin.webm")
    {:ok, copy} = HalC2.Attachments.copy(id(context, thread), origin["id"])
    {_recording, path} = claimed_file(id(context, thread), "recording.webm")

    Map.merge(context, %{
      thread: thread,
      attached: [path, HalC2.Attachments.path(%{"id" => copy})],
      kept: origin_path
    })
  end

  step "a client deletes the project of {string}", %{args: [thread]} = context do
    {reply, context} =
      World.call(context, "projects.mutate", %{
        "type" => "project.delete",
        "projectId" => World.thread(context, thread)["projectId"],
        # Confirmed: the project's threads go with it.
        "force" => true,
        "commandId" => "delete-project-of-#{thread}"
      })

    context |> Map.put(:reply, reply) |> Map.put(:thread, thread)
  end

  step("the recording is removed from the MC's attachment storage", context,
    do: attachments_removed(context)
  )

  step "a recording of the thread {string} was forked from is kept", %{args: [_]} = context do
    assert File.regular?(context.kept)
    context
  end

  # Holds the thread's cleanup work, as an MC that stopped before it ran leaves it.
  def hold_cleanup(test, thread_id, :execute, record) do
    if record["threadId"] == thread_id and
         record["type"] in ~w(terminal.cleanup attachment.cleanup) do
      send(test, {:cleanup_held, self()})

      receive do
        :release_cleanup -> :ok
      end
    end

    :ok
  end

  def hold_cleanup(_test, _thread_id, _stage, _record), do: :ok

  step "a client deleted {string} and the MC stopped before its terminals and attached files were cleaned up",
       %{args: [thread]} = context do
    context = context |> World.providers() |> World.named_thread(thread)
    thread_id = id(context, thread)
    HalC2.Terminal.put_scrollback(thread_id, "term-1", "$ npm test\n3 passed\n")
    {_claimed, path} = claimed_file(thread_id, "notes.txt")

    Application.put_env(:hal_c2, :effects_hook, {__MODULE__, :hold_cleanup, [self(), thread_id]})
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :effects_hook) end)

    context = context |> thread_command("thread.delete", thread) |> ok!()

    # The thread's effects run one at a time: the second cleanup waits behind the held
    # one, which dies with the effects worker when the MC stops. Nothing holds the
    # replays.
    receive do
      {:cleanup_held, _pid} -> Application.delete_env(:hal_c2, :effects_hook)
    end

    Map.put(context, :attached, [path])
  end

  step "the terminals' saved output and the attached files of {string} are removed",
       %{args: [thread]} = context do
    thread_id = id(context, thread)
    # The work held before the stop never ran; what removes the files is its replay.
    :ok = HalC2.Orchestration.Effects.drain(thread_id, 20_000)
    assert HalC2.Terminal.saved_scrollback(thread_id) == []
    assert Enum.all?(context.attached, &(not File.exists?(&1)))
    assert thread_files(thread_id) == []
    context
  end

  step "thread {string} has a running turn and a queued message {string}",
       %{args: [thread, text]} = context do
    context |> World.running_turn(thread) |> World.queue_message(thread, text)
  end

  step "the running turn and the run for {string} are cancelled", %{args: [_text]} = context do
    assert {:ok, _} = context.reply
    runs = World.entities(context, context.thread, "run")
    [queued] = context.queued

    for run_id <- [context.running, queued] do
      assert %{"status" => "cancelled"} = Enum.find(runs, &(&1["id"] == run_id))
    end

    context
  end

  step "nothing of {string} starts afterwards", %{args: [thread]} = context do
    context = drained(context)
    statuses = for run <- World.entities(context, thread, "run"), do: run["status"]
    assert Enum.all?(statuses, &(&1 == "cancelled"))
    # Only the turn that was running ever reached the provider.
    assert length(World.codex_requests(context, "turn/start")) == 1
    assert Registry.lookup(HalC2.Codex.Registry, id(context, thread)) == []
    context
  end

  # hal-c2#612: the turn's runtime starts under the Codex plugin's sessions supervisor,
  # held until a Then lets it go, so the delete finds no runtime to stop.
  step "thread {string} has a turn whose provider session has not started yet",
       %{args: [thread]} = context do
    context = context |> World.providers() |> World.named_thread(thread)
    sessions = HalC2.Plugins.sessions("codex")

    HalC2.Test.CallTrace.calls(
      {DynamicSupervisor, :start_child, 2},
      [[sessions, {HalC2.Codex.ThreadRuntime, id(context, thread)}]]
    )

    :ok = :sys.suspend(sessions)

    ExUnit.Callbacks.on_exit(fn ->
      try do
        :sys.resume(sessions)
      catch
        :exit, _ -> :ok
      end
    end)

    # The message's dispatch starts the turn, so it waits on the runtime with it.
    sending = Task.async(fn -> World.dispatch_message(context, thread, "never sent").reply end)
    assert_receive {:trace, _, :call, {DynamicSupervisor, :start_child, _}}, 10_000
    [run] = World.entities(context, thread, "run")
    Map.merge(context, %{starting: run["id"], sessions: sessions, sending: sending})
  end

  step "the starting turn is cancelled and never reaches the provider", context do
    assert {:ok, _} = context.reply
    :ok = :sys.resume(context.sessions)
    Task.await(context.sending, 20_000)
    context = drained(context)
    assert [%{"status" => "cancelled"}] = World.entities(context, context.thread, "run")
    assert World.codex_requests(context, "turn/start") == []
    assert Registry.lookup(HalC2.Codex.Registry, id(context, context.thread)) == []
    context
  end

  step "stopping that turn answers {string}", %{args: [message]} = context do
    command = %{
      "type" => "run.interrupt",
      "threadId" => id(context, context.thread),
      "runId" => context.starting
    }

    assert {:error, ^message, _} = World.command(context, command).reply
    context
  end

  step "thread {string} waits on an approval and on a question", %{args: [thread]} = context do
    context = World.running_turn(context, thread)

    requests =
      for {kind, name} <- [{"command", "approval"}, {"user_input", "question"}] do
        request = "runtime-request:#{name}"

        World.put_entity(context, thread, "runtime-request", request, %{
          "s" => %{
            "id" => request,
            "nodeId" => "node:#{name}",
            "runId" => context.running,
            "kind" => kind,
            "status" => "pending",
            "responseCapability" => %{"type" => "message"},
            "createdAt" => World.iso_from_now(0),
            "resolvedAt" => nil
          }
        })

        request
      end

    Map.put(context, :requests, requests)
  end

  step "both requests are cancelled with the reason {string}", %{args: [reason]} = context do
    assert {:ok, _} = context.reply
    requests = World.entities(context, context.thread, "runtime-request")

    for request <- context.requests do
      assert %{
               "status" => "cancelled",
               "responseCapability" => %{"type" => "not_resumable", "reason" => ^reason}
             } = Enum.find(requests, &(&1["id"] == request))
    end

    context
  end

  step "neither can be answered any more", context do
    for {request, answer} <-
          Enum.zip(context.requests, [%{"decision" => "accept"}, %{"answers" => %{"0" => "Red"}}]) do
      reply =
        thread_command(
          context,
          "runtime-request.respond",
          context.thread,
          Map.put(answer, "requestId", request)
        ).reply

      assert elem(reply, 0) == :error, "answered: #{inspect(reply)}"
    end

    context
  end

  # --- refused changes --------------------------------------------------------------

  defp error(context) do
    case context.reply do
      {:error, message} -> message
      {:error, message, _detail} -> message
      other -> flunk("expected a refusal, got #{inspect(other)}")
    end
  end

  step "a client records a visit to {string} at {string}", %{args: [thread, at]} = context do
    context
    |> Map.put(:visit_before, World.thread(context, thread)["lastVisitedAt"])
    |> thread_command("thread.visit", thread, %{"visitedAt" => at})
  end

  step "the command fails saying the visit time is not a valid timestamp", context do
    assert error(context) =~ "is not a valid timestamp"
    context
  end

  step "the read watermark of {string} is unchanged", %{args: [thread]} = context do
    assert World.thread(context, thread)["lastVisitedAt"] == context.visit_before
    context
  end

  step "a client prepared a workspace change for {string} while it was empty",
       %{args: [thread]} = context do
    assert World.entities(context, thread, "message") == []
    before = World.thread(context, thread)

    Map.merge(context, %{
      thread: thread,
      workspace_before: {before["branch"], before["worktreePath"]},
      prepared: %{
        "branch" => "feature/empty-start",
        "worktreePath" => "/work/feature-empty-start",
        "expectedEmpty" => true
      }
    })
  end

  step "a message reaches {string} before the change is applied", %{args: [thread]} = context do
    context = World.add_message(context, thread, "user", "Start on the parser")
    thread_command(context, "thread.metadata.update", thread, context.prepared)
  end

  step "a run the agent started reaches {string} before the change is applied",
       %{args: [thread]} = context do
    context = World.add_run(context, thread, "running")
    assert World.entities(context, thread, "message") == []
    thread_command(context, "thread.metadata.update", thread, context.prepared)
  end

  step "the change fails with {string}", %{args: [message]} = context do
    assert error(context) == message
    context
  end

  step "the branch and worktree of {string} are unchanged", %{args: [thread]} = context do
    after_ = World.thread(context, thread)
    assert {after_["branch"], after_["worktreePath"]} == context.workspace_before
    context
  end

  step ~r/^the creation is recorded (?<how>on a node that is not the root of the creating run|for a "child" that lives in another project|with a run that is not a run of "child")$/,
       %{args: [how]} = context do
    run =
      Enum.find(World.entities(context, context.parent, "run"), &(&1["id"] == context.running))

    command = %{
      "type" => "thread.created.record",
      "parentThreadId" => context.parent,
      "parentRunId" => run["id"],
      "parentNodeId" => run["rootNodeId"],
      "targetThreadId" => context.child,
      "targetRunId" => nil
    }

    command =
      case how do
        "on a node" <> _ ->
          %{command | "parentNodeId" => "node:not-the-root"}

        "for a" <> _ ->
          World.patch_thread(context, context.child, %{"projectId" => "another-project"})
          command

        "with a run" <> _ ->
          %{command | "targetRunId" => "run-of-someone-else"}
      end

    World.command(context, command)
  end

  @provenance %{
    "the parent node is not the root of that run" => "is not the root of run",
    "the target thread belongs to another project" => "belongs to another project",
    "the target run does not belong to the thread" => "does not belong to thread"
  }

  step ~r/^the command fails saying (?<reason>the parent node is not the root of that run|the target thread belongs to another project|the target run does not belong to the thread)$/,
       %{args: [reason]} = context do
    assert error(context) =~ Map.fetch!(@provenance, reason)
    # Nothing links the child.
    items = HalC2.Projection.Timeline.local_items(World.state(context, context.parent))
    refute Enum.any?(items, &(&1["type"] == "thread_created"))
    context
  end

  # --- agent-only transcripts -------------------------------------------------------

  # Runs no user message started, as an app agent's thread holds them: each with an
  # item and, when `files` is given, a checkpoint listing that many files.
  defp agent_runs(context, thread, count, files) do
    context = World.named_thread(context, thread)
    thread_id = id(context, thread)

    changes =
      Enum.flat_map(1..count, fn n ->
        run = %{"id" => "run-#{n}", "ordinal" => n, "status" => "completed"}
        item = %{"id" => "item-#{n}", "runId" => run["id"], "type" => "reasoning", "ordinal" => n}

        checkpoint =
          if files > 0 do
            listed =
              for f <- 1..files,
                  do: %{
                    "path" => "src/module_#{n}_#{f}.ex",
                    "kind" => "modified",
                    "additions" => 3,
                    "deletions" => 1
                  }

            [
              {"checkpoint", "checkpoint-#{n}",
               %{
                 "s" => %{
                   "id" => "checkpoint-#{n}",
                   "runId" => run["id"],
                   "status" => "ready",
                   "files" => listed
                 }
               }}
            ]
          else
            []
          end

        [{"run", run["id"], %{"s" => run}}, {"turn-item", item["id"], %{"s" => item}}] ++
          checkpoint
      end)

    {:ok, _} = HalC2.Streams.commit(thread_id, :thread, changes)
    Map.merge(context, %{thread: thread, agent_runs: count})
  end

  defp history_page(context, cursor) do
    input = %{"threadId" => id(context, context.thread)}
    input = if cursor, do: Map.put(input, "cursor", cursor), else: input
    {reply, context} = World.call!(context, "hal-c2.threadHistory", input)
    {reply, context}
  end

  defp page_items(page),
    do: for(["turn-item", "item-" <> n, _] <- page["rows"], do: String.to_integer(n))

  # Every page from the snapshot back to the start of the history.
  defp all_pages(context, cursor, acc) do
    {page, context} = history_page(context, cursor)
    acc = [page | acc]

    if page["cursor"],
      do: all_pages(context, page["cursor"], acc),
      else: {Enum.reverse(acc), context}
  end

  step "a thread of an app agent that has no user prompts and a long history", context do
    agent_runs(context, "agent", 320, 0)
  end

  step "a client asks for earlier turns repeatedly", context do
    {pages, context} = all_pages(context, nil, [])
    Map.put(context, :pages, pages)
  end

  step "each page is bounded and the full transcript is reached", context do
    assert length(context.pages) > 1

    for page <- context.pages do
      runs = for ["turn-item", _, %{"runId" => run}] <- page["rows"], uniq: true, do: run
      assert length(runs) <= 150
    end

    items = Enum.flat_map(context.pages, &page_items/1)
    assert Enum.sort(items) == Enum.to_list(1..context.agent_runs)
    assert Enum.uniq(items) == items
    context
  end

  step "a thread with no user messages whose checkpoints list many files", context do
    agent_runs(context, "agent", 160, 40)
  end

  step "a client opens the thread", context do
    {page, context} = history_page(context, nil)
    Map.put(context, :history, page)
  end

  step "its most recent rows are shown", context do
    # The newest rows, with none skipped, and not all of them.
    items = Enum.sort(page_items(context.history))
    assert items != []
    assert items == Enum.to_list((context.agent_runs - length(items) + 1)..context.agent_runs)
    assert length(items) < context.agent_runs
    context
  end

  step "earlier turns can still be loaded", context do
    assert is_binary(context.history["cursor"])
    {pages, _context} = all_pages(context, context.history["cursor"], [])
    items = page_items(context.history) ++ Enum.flat_map(pages, &page_items/1)
    assert Enum.sort(items) == Enum.to_list(1..context.agent_runs)
    context
  end

  # --- messages arriving together ---------------------------------------------------------

  # The thread's stream is held while both arrive, so each has reached it, the user's
  # first, before either is decided: what is asked of the thread before a message is
  # taken in would show as the wrong order.
  step "a user message arrives on a thread just before an agent message is dispatched on the same thread",
       context do
    context = context |> World.providers() |> World.named_thread("shared")
    stream = HalC2.Streams.ensure("shared")
    :ok = :sys.suspend(stream)
    ExUnit.Callbacks.on_exit(fn -> if Process.alive?(stream), do: :sys.resume(stream) end)

    user = World.message_command(context, "shared", "say from the user")
    rpc = System.unique_integer([:positive])

    client =
      context
      |> World.client()
      |> Mc.rpc(context.mc.environment, rpc, "orchestration.dispatchCommand", user)

    :ok = WsClient.await_calls(stream, 1)

    # As `hal_c2_thread_send` dispatches it, without what the tool reads of the thread first:
    # one thing asked on the user's side then lets this one past.
    agent =
      context
      |> World.message_command("shared", "say from the agent")
      |> Map.merge(%{"createdBy" => "agent", "creationSource" => "mcp"})

    sending = Task.async(fn -> HalC2.Orchestration.dispatch(agent) end)
    :ok = WsClient.await_calls(stream, 2)

    context
    |> World.put_client(client)
    |> Map.merge(%{stream: stream, rpc: rpc, user: user, agent: agent, sending: sending})
  end

  step "both messages are accepted concurrently", context do
    :ok = :sys.resume(context.stream)
    assert {:ok, _} = Task.await(context.sending, 30_000)
    {reply, client} = Mc.await(World.client(context), Mc.reply?(context.rpc))
    assert reply["t"] == "rpc.result", inspect(reply)
    World.put_client(context, client)
  end

  step "intake is serialized per thread before lineage lookup so the user message always keeps an earlier run ordinal",
       context do
    ordinals =
      Map.new(World.runs(context, "shared"), &{&1["userMessageId"], &1["ordinal"]})

    assert ordinals == %{context.user["messageId"] => 1, context.agent["messageId"] => 2}
    # The agent's keeps who sent it.
    messages = World.entities(context, "shared", "message")

    assert %{"createdBy" => "agent"} =
             Enum.find(messages, &(&1["id"] == context.agent["messageId"]))

    context
  end
end
