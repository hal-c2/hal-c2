defmodule HalC2.Steps.Orchestration.LaunchingThreads do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  Steps for features/mc/orchestration/launching-threads.feature.

  A launch goes through `orchestration.launchThread` on the scenario's socket and
  names the thread it makes "new" (`context.thread`). A new worktree is held while
  it is prepared: the project's `post-checkout` hook and its blocking setup script
  each wait for a gate file (`context.gates`), which steps write with an exit code.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @fake_text Path.expand("../../support/fake_text_cli.py", __DIR__)
  @png <<137, 80, 78, 71, 13, 10, 26, 10, 1, 2, 3>>

  # --- launching ---------------------------------------------------------------------

  step "a client launches a thread in {string} at the project root with message {string}",
       %{args: [project, text]} = context do
    launch(context, project, %{"initialMessage" => message(text)})
  end

  step "a client launches a thread in {string} at the project root on branch {string}",
       %{args: [project, branch]} = context do
    launch(context, project, %{"workspaceStrategy" => %{"type" => "root", "branch" => branch}})
  end

  step "a client launches a thread in {string} in existing worktree {string} on branch {string}",
       %{args: [project, path, branch]} = context do
    # The name stands for a worktree of the project's repository.
    dir = Path.join(Mc.tmp_dir(context.mc, "worktree"), "checkout")
    World.git!(World.project(context, project).root, ["worktree", "add", "-q", "-b", branch, dir])
    strategy = %{"type" => "existing_worktree", "worktreePath" => dir, "branch" => branch}

    context
    |> Map.update(:worktrees, %{path => dir}, &Map.put(&1, path, dir))
    |> launch(project, %{"workspaceStrategy" => strategy})
  end

  step "a client launches a thread in {string} with no message", %{args: [project]} = context do
    launch(context, project, %{})
  end

  step "a client launches thread {string} with message {string}",
       %{args: [thread, text]} = context do
    fields = %{"threadId" => World.thread_id(context, thread), "initialMessage" => message(text)}
    context |> launch(nil, fields) |> Map.put(:thread, thread)
  end

  step "a client launches a thread with command {string} and message {string}",
       %{args: [command, text]} = context do
    launch(context, nil, %{"commandId" => command, "initialMessage" => message(text)})
  end

  step "a client launches a thread in {string} asking to reuse an existing thread without naming one",
       %{args: [project]} = context do
    input =
      context |> input(project, %{"reuseExistingThread" => true}) |> Map.delete("threadId")

    {reply, context} = World.call(context, "orchestration.launchThread", input)
    Map.put(context, :reply, reply)
  end

  step "a client launches thread {string} in {string} asking to reuse it",
       %{args: [thread, project]} = context do
    input =
      input(context, project, %{
        "threadId" => World.thread_id(context, thread),
        "reuseExistingThread" => true,
        "initialMessage" => message("Look")
      })

    context = Map.put(context, :stream_before, committed(context, thread))
    {reply, context} = World.call(context, "orchestration.launchThread", input)
    Map.put(context, :reply, reply)
  end

  step "thread {string} is deleted", %{args: [thread]} = context do
    context = ensure_thread(context, thread)

    {{:ok, _}, context} =
      World.dispatch(context, %{"type" => "thread.delete", "threadId" => thread})

    context
  end

  # A sent turn leaves both a message and a run: each of these holds only what it names,
  # so that it stands on that check of `reusable?/3` alone.
  step "thread {string} already has a message", %{args: [thread]} = context do
    context = ensure_thread(context, thread)
    message = %{"id" => "m-only", "role" => "user", "text" => "Hi"}
    World.put_entity(context, thread, "message", "m-only", %{"s" => message})
    context
  end

  step "thread {string} already has a run", %{args: [thread]} = context do
    context = ensure_thread(context, thread)
    run = %{"id" => "r-only", "status" => "completed", "ordinal" => 1}
    World.put_entity(context, thread, "run", "r-only", %{"s" => run})
    context
  end

  step "the refused launch writes nothing to thread {string}", %{args: [thread]} = context do
    assert committed(context, thread) == context.stream_before
    context
  end

  step "a new thread exists in {string}", %{args: [project]} = context do
    assert World.thread(context, "new")["projectId"] == World.project(context, project).id
    context
  end

  step "the launch reports the thread was not resumed", context do
    assert {:ok, %{"resumed" => false}} = context.launch
    context
  end

  step "the launch reports the thread was resumed", context do
    assert {:ok, %{"resumed" => true}} = context.launch
    context
  end

  step "the retry reports the thread was resumed", context do
    assert {:ok, %{"resumed" => true}} = context.retry
    context
  end

  step "the new thread records branch {string}", %{args: [branch]} = context do
    assert %{"branch" => ^branch, "worktreePath" => nil} = World.thread(context, "new")
    context
  end

  step "the new thread records worktree {string} and branch {string}",
       %{args: [path, branch]} = context do
    dir = context.worktrees[path]
    assert %{"branch" => ^branch, "worktreePath" => ^dir} = World.thread(context, "new")
    context
  end

  step "the thread has no runs", context do
    assert World.runs(context, "new") == []
    assert World.state(context, "new") |> HalC2.StreamState.list("message") == []
    context
  end

  step "{string} is sent to {string} like any other message", %{args: [text, thread]} = context do
    [run] = runs_when(context, thread, ["completed"])

    assert World.state(context, thread)
           |> HalC2.StreamState.get("message")
           |> Map.fetch!(run["userMessageId"])
           |> Map.fetch!("text") == text

    assert List.last(World.provider_prompts(context, "codex")) == text
    context
  end

  # The launch sent its first message as a command of its own: sending that command
  # id again is answered from the first outcome, with no second message.
  step "the first message is dispatched as command {string}", %{args: [id]} = context do
    runs_when(context, "new", ["completed"])
    command = World.message_command(context, "new", "Hello again", %{"commandId" => id})
    {reply, context} = World.dispatch(context, command)
    assert {:ok, %{"sequence" => _}} = reply

    assert [%{"text" => "Hello"}] =
             World.state(context, "new")
             |> HalC2.StreamState.list("message")
             |> Enum.filter(&(&1["role"] == "user"))

    context
  end

  # The same input, command id and message id included, as a client retrying sends it.
  step "the client sends the same launch again after a reconnect", context do
    {reply, context} = World.call(context, "orchestration.launchThread", context.launch_input)
    Map.put(context, :launch, reply)
  end

  step "the thread has one user message", context do
    assert [%{"text" => "Hello"}] = user_messages(context)
    context
  end

  # --- titles --------------------------------------------------------------------------

  step "the text generation model fails twice and then succeeds", context do
    text_model(context, 2, "Parser cleanup")
  end

  step "the text generation model answers {string}", %{args: [title]} = context do
    text_model(context, 0, title)
  end

  step "a client launches a thread with message {string} asking for a generated title",
       %{args: [text]} = context do
    titled_launch(context, text)
  end

  step "a client launches a thread asking for a generated title", context do
    titled_launch(context, "Tidy up the parser")
  end

  step "a client launches a thread with an empty message asking for a generated title",
       context do
    titled_launch(context, "")
  end

  # The fake text CLI answers "codex title".
  step "the thread is later retitled with a generated title", context do
    World.await_row(World.thread_id(context, "new"), &(&1["title"] == "codex title"), 5_000)
    assert [call] = text_calls(context)
    assert call["prompt"] =~ "Refactor the parser"
    context
  end

  # The effect's retry waits 100ms and then 200ms between attempts.
  step "the thread is retitled after the third attempt", context do
    World.await_row(World.thread_id(context, "new"), &(&1["title"] == "Parser cleanup"), 15_000)
    assert length(text_calls(context)) == 3
    assert System.monotonic_time(:millisecond) - context.launched_at >= 300
    context
  end

  step "the thread keeps its original title", context do
    await_title_tasks(context)
    assert [_] = text_calls(context)
    assert World.thread(context, "new")["title"] == "Launched"
    context
  end

  step "no title is generated", context do
    assert context.title_tasks == []
    assert text_calls(context) == []
    assert World.thread(context, "new")["title"] == "Launched"
    context
  end

  step "title generation waits until it is released", context do
    Application.put_env(:hal_c2, :effects_hook, {__MODULE__, :hold_title, [self()]})
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :effects_hook) end)
    context
  end

  step "the user renames the thread to {string} before its title arrives",
       %{args: [title]} = context do
    assert_receive {:title_held, held}, 5_000

    {reply, context} =
      World.dispatch(context, %{
        "type" => "thread.metadata.update",
        "threadId" => World.thread_id(context, "new"),
        "title" => title
      })

    assert {:ok, _} = reply
    Map.put(context, :held, held)
  end

  step "the thread keeps the title {string} once title generation ends",
       %{args: [title]} = context do
    ref = Process.monitor(context.held)
    send(context.held, :release)
    assert_receive {:DOWN, ^ref, _, _, _}, 10_000
    await_title_tasks(context)
    assert [_] = text_calls(context)
    assert %{"title" => ^title, "titleRegeneration" => nil} = World.thread(context, "new")
    context
  end

  # Holds a title effect before it runs until it is sent `:release`, or a minute passes.
  def hold_title(test, :execute, %{"type" => "thread-title.generate"}) do
    send(test, {:title_held, self()})

    receive do
      :release -> :ok
    after
      60_000 -> :ok
    end
  end

  def hold_title(_test, _stage, _record), do: :ok

  # An agent's launch (MCP `hal_c2_thread_launch`) with a title and no message. The
  # title model refines that title to `@refined`.
  @refined "Retry webhook deliveries after a timeout"

  step "the agent launched an empty thread titled {string}", %{args: [title]} = context do
    context
    |> text_model(0, @refined)
    |> launch("demo", %{"title" => title, "createdBy" => "agent", "creationSource" => "mcp"})
    |> Map.put(:launch_title, title)
  end

  step "the user first sends {string}", %{args: [text]} = context do
    command = World.message_command(context, "new", text)
    {reply, context} = World.dispatch(context, command)
    assert {:ok, _} = reply
    Map.merge(context, %{first_message: command, first_text: text})
  end

  # The message's commit marks a title in flight and leaves the launch title; the
  # only title the thread takes after it is the refined one.
  step "the thread keeps {string} while the title is refined", %{args: [title]} = context do
    await_title_tasks(context)
    events = World.events(context, "new")
    id = World.thread_id(context, "new")
    request = context.first_message["commandId"]

    marked =
      Enum.find(events, fn event ->
        event.kind == "thread" and event.entity == id and
          match?(%{"s" => %{"titleRegeneration" => %{"requestId" => ^request}}}, event.patch)
      end)

    assert marked, "the first message marked no title in flight"

    # Each title the thread has had, with the event that gave it.
    {titles, _row} =
      events
      |> Enum.filter(&(&1.kind == "thread" and &1.entity == id and is_map(&1.patch)))
      |> Enum.reduce({[], nil}, fn event, {titles, row} ->
        next = HalC2.Patch.apply(row, event.patch)
        changed = next["title"] != (row || %{})["title"]
        {if(changed, do: titles ++ [{event.seq, next["title"]}], else: titles), next}
      end)

    assert [{_, ^title}, {refined_at, @refined}] = titles
    assert marked.seq < refined_at
    assert World.thread(context, "new")["titleRegeneration"] == nil
    context
  end

  step "the title model receives that title along with the first message", context do
    assert [call] = text_calls(context)
    assert call["prompt"] =~ "The previous title was #{JSON.encode!(context.launch_title)}."
    assert call["prompt"] =~ context.first_text
    context
  end

  # --- new worktrees -----------------------------------------------------------------

  step "a client launches a thread in {string} in a new worktree with message {string}",
       %{args: [project, text]} = context do
    launch_in_worktree(context, project, text)
  end

  # The retry is made from the stream hook, at the first stream call the launch makes
  # once its thread is committed.
  step "a client launches a thread in {string} in a new worktree and retries it the moment the thread exists",
       %{args: [project]} = context do
    context = context |> World.worktree_setup() |> hold(project) |> World.providers()
    strategy = %{"type" => "worktree", "baseRef" => "main"}

    input =
      input(context, project, %{
        "workspaceStrategy" => strategy,
        "initialMessage" => message("Hello")
      })

    Process.put(:retry_launch, input)
    Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :retry_launch, []})
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:hal_c2, :streams_hook) end)
    launch = HalC2.Orchestration.launch_thread(input)
    Application.delete_env(:hal_c2, :streams_hook)
    retry = Process.delete(:retried) || flunk("the launch was never retried")

    context
    |> Map.merge(%{launch: launch, retry: retry, launch_input: input})
    |> put_in([:threads, "new"], input["threadId"])
    |> Map.put(:thread, "new")
  end

  def retry_launch(:ensured, stream_id) do
    with %{"threadId" => ^stream_id} = input <- Process.get(:retry_launch) do
      # Unset while it looks, so the hook does not call itself.
      Process.delete(:retry_launch)

      if Map.has_key?(
           HalC2.Streams.state(stream_id) |> HalC2.StreamState.get("thread"),
           stream_id
         ),
         do: Process.put(:retried, HalC2.Orchestration.launch_thread(input)),
         else: Process.put(:retry_launch, input)
    end
  end

  def retry_launch(_stage, _stream_id), do: :ok

  # The waiting run is the scenario's run (`context.running`), as a stop names it.
  step "a launched thread's first run is preparing its worktree", context do
    context = launch_in_worktree(context, nil, "Hello")
    assert [%{"status" => "preparing", "id" => run_id}] = await_run(context, "preparing")
    Map.put(context, :running, run_id)
  end

  # archive-delete.feature: the idle thread, still empty, takes a launch in a new
  # worktree as a client's draft does, its checkout held. The test process watches the
  # setup (`HalC2.WorktreeSetup.subscribe/2`).
  step "{string} has a turn whose worktree is still being prepared",
       %{args: [thread]} = context do
    context = context |> World.worktree_setup() |> hold(nil)
    id = World.thread_id(context, thread)
    HalC2.WorktreeSetup.subscribe(id, self())

    context =
      launch(context, nil, %{
        "threadId" => id,
        "reuseExistingThread" => true,
        "title" => thread,
        "workspaceStrategy" => %{"type" => "worktree", "baseRef" => "main"},
        "initialMessage" => message("Hello")
      })

    [%{"id" => run_id}] = runs_when(context, thread, ["preparing"])
    Map.put(context, :preparing_run, run_id)
  end

  step "the first run is preparing", context do
    assert [%{"status" => "preparing"} = run] = await_run(context, "preparing")

    assert %{
             "type" => "command_execution",
             "status" => "running",
             "input" => "Preparing workspace"
           } =
             preparation_item(context, run)

    context
  end

  step "no turn starts yet", context do
    assert [%{"status" => "preparing"}] = World.runs(context, "new")
    assert World.state(context, "new") |> HalC2.StreamState.list("provider-turn") == []
    refute "turn/start" in World.codex_methods(context)
    context
  end

  step "the worktree and its setup script are ready", context do
    open_gate(context, :checkout, "0")
    open_gate(context, :setup, "0")
    context
  end

  step "the run starts with the message it was waiting with", context do
    [run] = runs_when(context, "new", ["completed"])

    message =
      World.state(context, "new")
      |> HalC2.StreamState.get("message")
      |> Map.fetch!(run["userMessageId"])

    assert message["text"] == "Hello"
    assert World.provider_prompts(context, "codex") == ["Hello"]
    assert preparation_item(context, run)["title"] == "Workspace ready"
    context
  end

  step "a baseline checkpoint is captured before the turn", context do
    state = World.state(context, "new")
    %{"worktreePath" => path} = World.thread(context, "new")
    [scope] = HalC2.StreamState.list(state, "checkpoint-scope")
    assert scope["cwd"] == path

    ordinals =
      state
      |> HalC2.StreamState.list("checkpoint")
      |> Enum.map(& &1["ordinalWithinScope"])
      |> Enum.sort()

    assert ordinals == [0, 1]
    World.git!(path, ["rev-parse", "--verify", HalC2.Checkpoint.ref(scope["id"], 0)])
    context
  end

  step "adding the worktree fails", context do
    open_gate(context, :checkout, "1")
    await_run(context, "failed")
    context
  end

  # A thread whose interrupted run was settled answers its next message.
  step "the thread can take its next message", context do
    title = World.current(context)
    context = World.post_message(context, title, "hello")
    World.await_runs(context, title, ["interrupted", "completed"], 10_000)
    assert "Hello from claude" in World.replies(context, title)
    context
  end

  step "the thread's next message waits instead of running in the project's own checkout",
       context do
    context = World.post_message(context, "new", "Next")
    assert [%{"status" => "failed"}, %{"status" => "queued"}] = World.runs(context, "new")
    assert World.thread(context, "new")["worktreePath"] == nil
    refute "turn/start" in World.codex_methods(context)
    context
  end

  # The gates are the project's own, so the setup of the retry passes them too.
  step "retrying the setup runs what the thread was sent, in its new worktree", context do
    sent =
      for %{"userMessageId" => id} <- World.runs(context, "new"), do: message_text(context, id)

    for name <- [:checkout, :setup], do: open_gate(context, name, "0")

    {reply, context} =
      World.call(context, "worktreeSetup.retry", %{"threadId" => World.thread_id(context, "new")})

    assert {:ok, %{"retried" => true}} = reply
    runs_when(context, "new", Enum.map(sent, fn _ -> "completed" end))
    assert World.provider_prompts(context, "codex") == sent

    %{"worktreePath" => path} = World.thread(context, "new")
    assert path in World.worktrees(World.project(context, nil).root)
    assert [%{"params" => %{"cwd" => ^path}}] = World.codex_sessions(context)
    context
  end

  defp message_text(context, id),
    do: HalC2.StreamState.fetch(World.state(context, "new"), "message", id)["text"]

  step "the user cancels the setup before the agent starts", context do
    thread_id = World.thread_id(context, "new")
    current = HalC2.WorktreeSetup.subscribe(thread_id, self())
    open_gate(context, :checkout, "0")
    script? = &(&1["setupScript"] != nil)

    # The script may already be running, as an earlier step saw.
    snapshot =
      if current && script?.(current), do: current, else: await_setup(thread_id, script?)

    assert File.dir?(snapshot["worktreePath"])
    {reply, context} = World.call(context, "worktreeSetup.cancel", %{"threadId" => thread_id})
    assert {:ok, %{"cancelled" => true}} = reply
    Map.put(context, :worktree_path, snapshot["worktreePath"])
  end

  step "the run is cancelled", context do
    assert [%{"status" => "cancelled"} = run] = await_run(context, "cancelled")
    assert preparation_item(context, run)["status"] == "cancelled"
    context
  end

  step "the new worktree is removed", context do
    refute File.exists?(context.worktree_path)
    World.await_row(World.thread_id(context, "new"), &(&1["worktreePath"] == nil))
    context
  end

  step "thread {string} has a run that already started", %{args: [thread]} = context do
    context = World.create_thread(context, thread, nil)
    run = World.finish_turn(context, thread, "Hi")
    assert run["status"] == "completed"
    Map.merge(context, %{thread: thread, started_run: run["id"]})
  end

  step "the MC releases that run as prepared", context do
    thread_id = World.thread_id(context, context.thread)
    {:error, message} = HalC2.Orchestration.release_prepared(thread_id, context.started_run)
    Map.put(context, :reply, {:error, message, nil})
  end

  step "a client launches a thread in a new worktree of a project this MC does not have",
       context do
    fields = %{
      "projectId" => "project-elsewhere",
      "workspaceStrategy" => %{"type" => "worktree", "baseRef" => "main"},
      "initialMessage" => message("Hello")
    }

    context = World.worktree_setup(context)

    {reply, context} =
      World.call(context, "orchestration.launchThread", input(context, nil, fields))

    Map.put(context, :reply, reply)
  end

  # --- attachments -------------------------------------------------------------------

  step "the user uploaded {string} but has not sent it", %{args: [name]} = context do
    {:ok, %{"attachmentId" => id, "relativeUrl" => "/api/attachments/upload/" <> token}} =
      HalC2.Attachments.create_upload_url(%{
        "name" => name,
        "mimeType" => "image/png",
        "sizeBytes" => byte_size(@png)
      })

    :ok = HalC2.Attachments.store(token, @png)
    Map.put(context, :upload, id)
  end

  step "a client launches a thread with message {string} attaching {string}",
       %{args: [text, name]} = context do
    attachment = %{
      "type" => "image",
      "id" => context.upload,
      "name" => name,
      "mimeType" => "image/png",
      "sizeBytes" => byte_size(@png)
    }

    launch(context, nil, %{"initialMessage" => message(text, [attachment])})
  end

  step "{string} belongs to the new thread", %{args: [name]} = context do
    [%{"attachments" => [attachment]}] = user_messages(context)
    assert attachment["name"] == name
    assert attachment["id"] != context.upload

    assert String.starts_with?(
             attachment["id"],
             HalC2.Attachments.thread_segment(World.thread_id(context, "new")) <> "-"
           )

    assert File.read!(HalC2.Attachments.path(attachment)) == @png
    context
  end

  step "the first message carries the attachment", context do
    [%{"attachments" => [attachment]} = message] = user_messages(context)
    assert message["text"] == "Look"
    [run] = runs_when(context, "new", ["completed"])
    assert run["userMessageId"] == message["id"]
    assert [prompt] = World.provider_prompts(context, "codex")
    assert prompt =~ HalC2.Attachments.path(attachment)
    context
  end

  # --- prepared-run commands ---------------------------------------------------------

  step "a client reports progress for the worktree phase and then the setup phase", context do
    Enum.reduce(["worktree", "setup"], context, fn phase, context ->
      context = prepared(context, "prepared-run.progress", %{"phase" => phase})
      Map.update(context, :phases, [item_title(context)], &(&1 ++ [item_title(context)]))
    end)
  end

  step "a client releases the prepared run", context do
    context = prepared(context, "prepared-run.release", %{})
    Map.update(context, :phases, [item_title(context)], &(&1 ++ [item_title(context)]))
  end

  step "the run records each phase and then starts", context do
    assert context.phases == ["Preparing worktree", "Starting setup script", "Workspace ready"]
    [run] = runs_when(context, "new", ["completed"])
    assert %{"status" => "completed", "exitCode" => 0} = preparation_item(context, run)
    assert World.provider_prompts(context, "codex") == ["Hello"]
    context
  end

  step "a client fails the prepared run with a failure description", context do
    failure = %{
      "class" => "provider_error",
      "message" => "The sandbox image could not be pulled.",
      "code" => "image_pull_failed",
      "retryable" => true
    }

    context
    |> prepared("prepared-run.fail", %{"failure" => failure})
    |> Map.put(:failure, failure)
  end

  step "the run is failed with that description", context do
    assert [%{"status" => "failed"} = run] = World.runs(context, "new")

    assert %{"status" => "failed", "output" => output, "exitCode" => 1} =
             preparation_item(context, run)

    assert output == context.failure["message"]

    assert [%{"failure" => failure, "status" => "failed"}] =
             World.state(context, "new")
             |> HalC2.StreamState.list("turn-item")
             |> Enum.filter(&(&1["type"] == "error"))

    assert failure == context.failure
    context
  end

  step "the worktree setup crashes", context do
    ExUnit.CaptureLog.capture_log(fn -> GenServer.stop(HalC2.WorktreeSetup, :crash) end)
    context
  end

  step "the run is failed because the worktree setup stopped", context do
    assert [%{"status" => "failed"} = run] = World.runs(context, "new")

    assert %{"status" => "failed", "output" => "The worktree setup stopped" <> _} =
             preparation_item(context, run)

    context
  end

  # --- how preparation stands --------------------------------------------------------

  # The MC's own setup reports the worktree phase at once, so the item is read as the
  # launch made it.
  step "nothing has been reported yet", context do
    Map.put(context, :as_launched, true)
  end

  step "the worktree phase is reported", context do
    prepared(context, "prepared-run.progress", %{"phase" => "worktree"})
  end

  step "the setup script phase is reported", context do
    prepared(context, "prepared-run.progress", %{"phase" => "setup"})
  end

  step "the run is released", context do
    prepared(context, "prepared-run.release", %{})
  end

  step "the preparation fails", context do
    failure = %{
      "class" => "provider_error",
      "message" => "The sandbox image could not be pulled.",
      "code" => nil,
      "retryable" => false
    }

    prepared(context, "prepared-run.fail", %{"failure" => failure})
  end

  step "the user stops the run while it waits", context do
    {reply, context} =
      World.dispatch(context, %{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, "new"),
        "runId" => context[:running] || hd(World.runs(context, "new"))["id"]
      })

    assert {:ok, _} = reply
    context
  end

  step "the setup script would have finished", context do
    open_gate(context, :setup, "0")
    context
  end

  # The stop's own receipt: the cancel's clean-up has closed the terminal by then.
  step "the setup ends as cancelled without an error", context do
    thread_id = World.thread_id(context, "new")
    snapshot = await_setup(thread_id, &(&1["phase"] != "running"))
    assert {snapshot["phase"], snapshot["error"]} == {"cancelled", nil}
    [run] = World.runs(context, "new")
    assert run["status"] == "interrupted"
    context
  end

  step "the run's workspace preparation item is titled {string} and is {word}",
       %{args: [title, status]} = context do
    [run] = World.runs(context, "new")
    id = "turn-item:workspace-preparation:#{run["id"]}"

    item =
      if context[:as_launched],
        do: Enum.find_value(World.events(context, "new"), &(&1.entity == id && &1.patch["s"])),
        else: preparation_item(context, run)

    assert {item["title"], item["status"]} == {title, status}
    if status != "running", do: assert(item["completedAt"])
    context
  end

  # The project's blocking setup script exits with the code the message names.
  step "the preparation fails with {string}", %{args: [message]} = context do
    [_, code] = Regex.run(~r/exited with (\d+)\./, message)
    open_gate(context, :checkout, "0")
    open_gate(context, :setup, code)
    assert [%{"status" => "failed"}] = await_run(context, "failed")
    Map.put(context, :failure_message, message)
  end

  step "the run records an error titled {string} with that message",
       %{args: [title]} = context do
    assert [%{"title" => ^title, "status" => "failed", "failure" => failure}] = errors(context)
    assert failure["message"] == context.failure_message
    Map.put(context, :failure, failure)
  end

  step "the failure is marked as not worth retrying", context do
    assert context.failure["retryable"] == false
    context
  end

  step "a client reports workspace progress for that run", context do
    {reply, context} =
      World.dispatch(context, %{
        "type" => "prepared-run.progress",
        "threadId" => World.thread_id(context, context.thread),
        "runId" => context.started_run,
        "phase" => "worktree"
      })

    Map.put(context, :reply, reply)
  end

  step "it fails saying the run is not awaiting workspace preparation", context do
    assert {:error, message, _} = context.reply
    assert message == "Run #{context.started_run} is not awaiting workspace preparation."
    [run] = World.runs(context, context.thread)
    assert run["status"] == "completed"
    context
  end

  # --- stopping before the agent -------------------------------------------------------

  step "the run is interrupted without the provider being asked", context do
    assert {:ok, _} = context.reply
    assert [%{"status" => "interrupted", "completedAt" => ended}] = World.runs(context, "new")
    assert ended
    assert World.state(context, "new") |> HalC2.StreamState.list("provider-turn") == []
    assert World.codex_methods(context) -- ["initialize", "initialized"] == []
    context
  end

  step "the run records {string}", %{args: [message]} = context do
    [run] = World.runs(context, "new")

    assert %{"type" => "run_interrupt_result", "status" => "interrupted", "message" => ^message} =
             World.state(context, "new")
             |> HalC2.StreamState.get("turn-item")
             |> Map.fetch!("turn-item:run:#{run["id"]}:signal:interrupt-result")

    context
  end

  # --- the setup terminal ------------------------------------------------------------

  step "a launched thread's setup script is running in its setup terminal", context do
    context = launch_in_worktree(context, nil, "Hello")
    thread_id = World.thread_id(context, "new")
    HalC2.WorktreeSetup.subscribe(thread_id, self())
    open_gate(context, :checkout, "0")
    await_setup(thread_id, &("setting up" in script_tail(&1)))
    :ok = HalC2.Terminal.save(thread_id)
    assert "setup" in HalC2.Terminal.running(thread_id)

    assert {"setup", history} =
             List.keyfind(HalC2.Terminal.saved_scrollback(thread_id), "setup", 0)

    assert history =~ "setting up"
    context
  end

  step "the setup terminal is closed and its history is deleted", context do
    thread_id = World.thread_id(context, "new")
    refute "setup" in HalC2.Terminal.running(thread_id)
    refute List.keyfind(HalC2.Terminal.saved_scrollback(thread_id), "setup", 0)
    context
  end

  step "the thread records no branch and no worktree", context do
    assert %{"worktreePath" => nil, "branch" => nil} = World.thread(context, "new")
    context
  end

  # --- retrying ------------------------------------------------------------------------

  step "a run failed with {string}", %{args: [title]} = context do
    context = launch_in_worktree(context, nil, "Hello")
    open_gate(context, :checkout, "0")
    open_gate(context, :setup, "1")
    assert [%{"status" => "failed"} = run] = await_run(context, "failed")
    assert [%{"title" => ^title}] = errors(context)
    %{"worktreePath" => path} = World.thread(context, "new")
    assert File.dir?(path)
    Map.merge(context, %{failed_run: run["id"], worktree_path: path})
  end

  # The user corrected the script: it goes well this time.
  step "the user chooses Retry", context do
    open_gate(context, :setup, "0")

    {reply, context} =
      World.call(context, "worktreeSetup.retry", %{"threadId" => World.thread_id(context, "new")})

    assert {:ok, %{"retried" => true}} = reply
    context
  end

  step "the preparation runs again for the same run, reusing a worktree the failed attempt created",
       context do
    assert [%{"id" => run_id}] = runs_when(context, "new", ["completed"])
    assert run_id == context.failed_run
    assert World.thread(context, "new")["worktreePath"] == context.worktree_path
    assert World.provider_prompts(context, "codex") == ["Hello"]
    assert errors(context) == []
    context
  end

  # --- a slow checkout -----------------------------------------------------------------

  # Every deadline git could be given has passed before the hook is done: a checkout
  # given one is cut short at once. It goes back as it was when the hook finishes.
  step "the project's post-checkout hook takes six minutes", context do
    previous = Application.get_env(:hal_c2, :worktree_timeout)
    Application.put_env(:hal_c2, :worktree_timeout, 0)
    ExUnit.Callbacks.on_exit(fn -> restore_app_env(:worktree_timeout, previous) end)
    Map.put(context, :deadline_was, previous)
  end

  step "the hook finishes", context do
    restore_app_env(:worktree_timeout, context.deadline_was)
    open_gate(context, :checkout, "0")
    open_gate(context, :setup, "0")
    context
  end

  step "the worktree is ready and the run starts", context do
    [run] = runs_when(context, "new", ["completed"])
    assert preparation_item(context, run)["title"] == "Workspace ready"
    assert File.dir?(World.thread(context, "new")["worktreePath"])
    assert World.provider_prompts(context, "codex") == ["Hello"]
    context
  end

  # Another launch, whose hook says who it and its git are, and where, then waits for good.
  step "cancelling the setup before then still stops git and its hook", context do
    %{root: root} = World.project(context, nil)
    dir = Mc.tmp_dir(context.mc, "slow-hook")
    fifo = Path.join(dir, "pids")
    {_, 0} = System.cmd("mkfifo", [fifo])

    File.write!(Path.join([root, ".git", "hooks", "post-checkout"]), """
    #!/bin/sh
    printf '%s\\t%s\\t%s\\t%s\\n' "$$" "$PPID" "$(pwd)" "$(git symbolic-ref --short HEAD)" > #{sh(fifo)}
    i=0
    while [ -d #{sh(dir)} ] && [ $i -lt 1500 ]; do sleep 0.02; i=$((i+1)); done
    """)

    worktrees = World.worktrees(root)

    reader =
      Port.open({:spawn_executable, System.find_executable("cat")}, [:binary, args: [fifo]])

    input =
      input(context, nil, %{
        "workspaceStrategy" => %{"type" => "worktree", "baseRef" => "main"},
        "initialMessage" => message("Again")
      })

    {reply, context} = World.call(context, "orchestration.launchThread", input)
    assert {:ok, %{"threadId" => thread_id}} = reply

    [hook, git, path, branch] =
      receive do
        {^reader, {:data, data}} -> data |> String.trim_trailing("\n") |> String.split("\t")
      after
        10_000 -> flunk("the hook never started")
      end

    assert branch =~ "hal-c2/"
    pids = Enum.map([hook, git], &String.to_integer/1)
    assert Enum.all?(pids, &alive?/1)
    {reply, context} = World.call(context, "worktreeSetup.cancel", %{"threadId" => thread_id})
    assert {:ok, %{"cancelled" => true}} = reply
    assert Enum.filter(pids, &alive?/1) == []
    checkout = %{root: root, path: path, branch: branch, worktrees: worktrees}
    Map.put(context, :cancelled_checkout, checkout)
  end

  step "that cancel leaves neither its worktree nor its new branch behind", context do
    %{root: root, path: path, branch: branch, worktrees: worktrees} = context.cancelled_checkout
    refute File.exists?(path)
    assert World.worktrees(root) == worktrees
    assert World.git!(root, ["branch", "--list", branch]) == ""
    context
  end

  # --- after a restart ---------------------------------------------------------------

  # Its first message still waits for the worktree nobody makes any more.
  step "that thread's setup reads as failed, to be retried", context do
    shape = %{
      "type" => "worktreeSetup",
      "mc" => Atom.to_string(node()),
      "threadId" => World.thread_id(context, "new")
    }

    client = context.mc |> Mc.connect() |> Mc.sub(7, shape)
    {frame, _client} = Mc.await(client, &(&1["t"] == "worktreeSetup" and &1["id"] == 7))
    assert %{"phase" => "failed", "error" => error} = frame["event"]
    assert error =~ "Retry the setup to make the worktree"
    context
  end

  # --- worktree bases ------------------------------------------------------------------

  # The remote's default moved from "development" to "main" and "development" was deleted
  # there; a prune dropped the local copy, but origin/HEAD still names it.
  step "the remote deleted its previous default branch but the local remote HEAD still points there",
       context do
    root = World.project(context, "demo").root
    remote = bare_remote(context, root)
    World.git!(root, ~w(push -q origin main main:development))
    World.git!(root, ~w(fetch -q origin))
    World.git!(root, ~w(remote set-head origin development))
    World.git!(remote, ~w(symbolic-ref HEAD refs/heads/main))
    World.git!(root, ~w(push -q origin --delete development))
    World.git!(root, ~w(fetch -q --prune origin))
    context
  end

  step "an agent requests a new worktree from that stale remote reference", context do
    context =
      context
      |> World.worktree_setup()
      |> World.launch_titled("caller", "demo", "wait for it")

    World.await_runs(context, "caller", ["running"])
    before = project_threads(context)

    result =
      World.mcp_tool(context, "caller", "hal_c2_thread_launch", %{
        "title" => "From the old default",
        "message" => "Hello",
        "workspaceStrategy" => %{"type" => "worktree", "baseRef" => "origin/HEAD"}
      })

    Map.merge(context, %{mcp_result: result, threads_before: before})
  end

  step "the MC refuses the base before creating a thread", context do
    assert {:error, "invalid_request", message} = context.mcp_result
    assert message =~ ~s("origin/HEAD")
    assert message =~ "git remote set-head origin --auto"
    assert project_threads(context) == context.threads_before
    root = World.project(context, "demo").root
    assert [_] = Regex.scan(~r/^worktree /m, World.git!(root, ~w(worktree list --porcelain)))
    context
  end

  # Deleted in the remote itself, with nothing fetched since.
  step "the remote deleted the branch {string} but the project still has its copy",
       %{args: [branch]} = context do
    root = World.project(context, "demo").root
    remote = bare_remote(context, root)
    World.git!(root, ~w(push -q origin main) ++ ["main:#{branch}"])
    World.git!(root, ~w(fetch -q origin))
    World.git!(remote, ["update-ref", "-d", "refs/heads/#{branch}"])
    assert World.git!(root, ["rev-parse", "--verify", "refs/remotes/origin/#{branch}"]) != ""
    context
  end

  step "a client and an agent each request a new worktree fetched first from {string}",
       %{args: [branch]} = context do
    context =
      context
      |> World.worktree_setup()
      |> World.launch_titled("caller", "demo", "wait for it")

    World.await_runs(context, "caller", ["running"])
    before = project_threads(context)
    strategy = %{"type" => "worktree", "baseRef" => branch, "startFromOrigin" => true}

    input =
      input(context, "demo", %{
        "workspaceStrategy" => strategy,
        "initialMessage" => message("Hello")
      })

    {client, context} = World.call(context, "orchestration.launchThread", input)

    agent =
      World.mcp_tool(context, "caller", "hal_c2_thread_launch", %{
        "title" => "From the deleted branch",
        "message" => "Hello",
        "workspaceStrategy" => strategy
      })

    Map.merge(context, %{refusals: {client, agent}, threads_before: before})
  end

  step "the MC refuses both before creating a thread, naming {string} as deleted on the remote",
       %{args: [branch]} = context do
    named = ~s("origin/#{branch}", a branch the remote "origin" has deleted.)
    assert {{:error, client, _}, {:error, "invalid_request", agent}} = context.refusals
    assert client =~ named
    assert agent =~ named
    assert project_threads(context) == context.threads_before
    root = World.project(context, "demo").root
    assert [_] = Regex.scan(~r/^worktree /m, World.git!(root, ~w(worktree list --porcelain)))
    context
  end

  # The remote's "trunk" and the checkout's "main" each have a commit of their own, so
  # where the worktree starts tells them apart.
  step "a scheduled task names a deleted branch on a remote whose default is {string}",
       %{args: [default]} = context do
    root = World.project(context, "demo").root
    remote = bare_remote(context, root)
    World.git!(root, ~w(checkout -q -b staging))
    World.git!(root, ~w(commit -q --allow-empty -m trunk))
    World.git!(root, ~w(push -q origin) ++ ["staging:#{default}", "staging:release/old"])
    World.git!(root, ~w(checkout -q main))
    World.git!(root, ~w(branch -q -D staging))
    World.git!(root, ~w(commit -q --allow-empty -m local))
    World.git!(remote, ["symbolic-ref", "HEAD", "refs/heads/#{default}"])
    World.git!(root, ~w(fetch -q origin))
    World.git!(root, ~w(remote set-head origin --auto))
    World.git!(root, ~w(push -q origin --delete release/old))
    scheduled_task(context, %{"baseRef" => "release/old", "startFromOrigin" => true})
  end

  # origin/HEAD names a branch the remote deleted, and the saved base never was.
  step "neither the saved base nor a remote default resolves to a commit", context do
    root = World.project(context, "demo").root
    bare_remote(context, root)
    World.git!(root, ~w(push -q origin main:gone))
    World.git!(root, ~w(fetch -q origin))
    World.git!(root, ~w(remote set-head origin gone))
    World.git!(root, ~w(push -q origin --delete gone))
    World.git!(root, ~w(commit -q --allow-empty -m local))
    scheduled_task(context, %{"baseRef" => "release/old", "startFromOrigin" => false})
  end

  step ~r/^(?:the task launches in a new worktree|a worktree launches from a checkout with a current commit)$/,
       context do
    {result, context} = World.call!(context, "scheduledTasks.runNow", %{"id" => context.task})
    assert %{"lastRunStatus" => "succeeded"} = result["task"] || result

    id = await_nightly()

    path = World.await_row(id, &is_binary(&1["worktreePath"]))["worktreePath"]
    Map.put(context, :worktree, path)
  end

  step "the worktree starts from that remote's {string}", %{args: [branch]} = context do
    root = World.project(context, "demo").root

    assert World.git!(context.worktree, ~w(rev-parse HEAD)) ==
             World.git!(root, ["rev-parse", "refs/remotes/origin/#{branch}"])

    context
  end

  step "the new worktree starts from that commit", context do
    root = World.project(context, "demo").root

    assert World.git!(context.worktree, ~w(rev-parse HEAD)) ==
             World.git!(root, ~w(rev-parse HEAD))

    context
  end

  # --- waiting from the terminal (upstream #34696) ----------------------------------

  # The fake's first turn starts a background command (task task-build-1), replies
  # "They are running" and ends; the agent marks the command as work it waits on.
  step "a Claude thread whose first turn ended while a background command it awaits runs",
       context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on("Background", "claudeAgent", "background commands: build")

    World.await_runs(context, "Background", ["completed"])
    id = World.thread_id(context, "Background")

    assert {:ok, ["task-build-1"]} =
             HalC2.Claude.ThreadRuntime.await_background(id, ["task-build-1"], true)

    World.await_row(id, &match?([_], &1["pendingBackgroundTasks"]))
    context
  end

  # The wait watches the thread's stream until it ends (`HalC2.Mcp.Tools`): the
  # stream's server, traced, shows the wait's process and when it stops watching.
  step "the operator waits on that thread from the terminal with {string}",
       %{args: ["hal-c2 thread wait"]} = context do
    context = World.providers(context)
    {:ok, _} = Application.ensure_all_started(:inets)
    id = World.thread_id(context, "Background")
    cwd = World.project(context, "demo").root
    server = HalC2.Streams.ensure(id)
    :erlang.trace(server, true, [:receive])

    ExUnit.Callbacks.on_exit(fn ->
      if Process.alive?(server), do: :erlang.trace(server, false, [:receive])
    end)

    wait = Task.async(fn -> HalC2.ThreadCommand.run(["wait", id], cwd) end)

    waiter =
      receive do
        {:trace, ^server, :receive, {:"$gen_call", {pid, _}, {:subscribe, pid, nil, :watch}}} ->
          pid
      after
        15_000 -> flunk("the terminal never waited on the thread")
      end

    Map.merge(context, %{terminal_wait: wait, waiter: {server, waiter}})
  end

  # Claude says the command ended, then answers it in a wake turn of its own. In the
  # gap between, the command's notice waits for that turn's run. Whether the wait had
  # stopped watching is read while that run is still going.
  step "the background command finishes and triggers the wake turn", context do
    claude_says(context, %{
      "type" => "system",
      "subtype" => "task_notification",
      "task_id" => "task-build-1",
      "tool_use_id" => "build-1",
      "status" => "completed",
      "summary" => "The build passed"
    })

    claude_says(context, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-build-done",
        "content" => [%{"type" => "text", "text" => "The build passed"}]
      }
    })

    World.await_runs(context, "Background", ["completed", "running"])
    {server, waiter} = context.waiter
    _ = :sys.get_state(server)
    :erlang.trace(server, false, [:receive])
    stopped = stopped_watching?(server, waiter)

    claude_says(context, %{"type" => "result", "subtype" => "success", "is_error" => false})
    World.await_runs(context, "Background", ["completed", "completed"])
    Map.put(context, :stopped_in_gap, stopped)
  end

  step "the wait stays blocked through the gap and prints the wake turn's final reply",
       context do
    refute context.stopped_in_gap
    assert {:ok, ["The build passed"], 0} = Task.await(context.terminal_wait, 15_000)
    context
  end

  # --- helpers -----------------------------------------------------------------------

  defp message(text, attachments \\ []),
    do: %{
      "messageId" => "msg-#{System.unique_integer([:positive])}",
      "text" => text,
      "attachments" => attachments
    }

  defp input(context, project, fields) do
    Map.merge(
      %{
        "commandId" => "cmd-launch-#{System.unique_integer([:positive])}",
        "threadId" => "th-new-#{System.unique_integer([:positive])}",
        "projectId" => World.project(context, project).id,
        "title" => "Launched",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "workspaceStrategy" => %{"type" => "root"}
      },
      fields
    )
  end

  # Launches over the socket; the new thread is "new" unless it resumed one.
  defp launch(context, project, fields) do
    context = World.providers(context)
    input = input(context, project, fields)
    :ok = HalC2.Streams.subscribe(input["threadId"], self(), nil)
    {reply, context} = World.call(context, "orchestration.launchThread", input)
    assert {:ok, %{"threadId" => id}} = reply
    World.await_row(id, & &1)

    context = Map.merge(context, %{launch: reply, launch_input: input})

    if Map.values(context.threads) |> Enum.member?(id),
      do: context,
      else: context |> put_in([:threads, "new"], id) |> Map.put(:thread, "new")
  end

  # An empty bare repository, the project's "origin".
  defp bare_remote(context, root) do
    remote = Mc.tmp_dir(context.mc, "origin")
    World.git!(remote, ~w(init -q --bare))
    World.git!(root, ["remote", "add", "origin", remote])
    remote
  end

  # Saves the scheduled task "Nightly", which starts a new worktree from `base`.
  defp scheduled_task(context, base) do
    Mc.ensure(HalC2.ScheduledTasks)
    Mc.ensure(HalC2.Flows.Supervisor)
    context = World.worktree_setup(context)

    {%{"task" => %{"id" => id}}, context} =
      World.call!(context, "scheduledTasks.upsert", %{
        "title" => "Nightly",
        "prompt" => "Hello",
        "enabled" => true,
        "schedule" => %{"type" => "interval", "everyMs" => 3_600_000},
        "projectId" => World.project(context, "demo").id,
        "workspaceStrategy" => Map.put(base, "type", "worktree"),
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    Map.put(context, :task, id)
  end

  # The thread the scheduled task launched, once its sidebar row lands.
  defp await_nightly do
    find =
      Enum.find_value(HalC2.Shell.rows(), fn
        {{_, id}, {"thread", %{"title" => "Nightly"}}} -> id
        _ -> nil
      end)

    find ||
      receive do
        {:hal_c2_shell, _} -> await_nightly()
      after
        5_000 -> flunk("the task launched no thread")
      end
  end

  defp project_threads(context) do
    project = World.project(context, "demo").id
    for {{_mc, id}, {"thread", row}} <- HalC2.Shell.rows(), row["projectId"] == project, do: id
  end

  # All a commit to the thread's stream would change.
  defp committed(context, thread), do: Map.take(World.state(context, thread), [:seq, :entities])

  # In project "demo" when the scenario has one (agent-session-import shares these
  # steps without it).
  defp ensure_thread(context, thread) do
    project = if Map.has_key?(context[:projects] || %{}, "demo"), do: "demo"

    if Map.has_key?(context[:threads] || %{}, thread),
      do: context,
      else: World.named_thread(context, thread, project)
  end

  defp launch_in_worktree(context, project, text) do
    context = context |> World.worktree_setup() |> hold(project)
    strategy = %{"type" => "worktree", "baseRef" => "main"}

    launch(context, project, %{"workspaceStrategy" => strategy, "initialMessage" => message(text)})
  end

  # Holds preparation at the checkout (the project's post-checkout hook) and at its
  # blocking setup script until the step opens each gate with an exit code. Gates
  # left shut open with the scenario's end; the waits also stop when their
  # directory is gone.
  defp hold(context, project) do
    %{id: id, root: root} = World.project(context, project)
    dir = Mc.tmp_dir(context.mc, "gates")
    gates = %{checkout: Path.join(dir, "checkout"), setup: Path.join(dir, "setup")}

    for {name, gate} <- gates do
      # The setup script says something first, so its terminal has history.
      File.write!(Path.join(dir, "#{name}.sh"), """
      #{if name == :setup, do: "echo 'setting up'", else: ""}
      i=0
      while [ ! -f #{sh(gate)} ] && [ -d #{sh(dir)} ] && [ $i -lt 1500 ]; do sleep 0.02; i=$((i+1)); done
      exit $(cat #{sh(gate)} 2>/dev/null || echo 1)
      """)
    end

    hook = Path.join([root, ".git", "hooks", "post-checkout"])
    File.mkdir_p!(Path.dirname(hook))
    File.write!(hook, "#!/bin/sh\nexec sh #{sh(Path.join(dir, "checkout.sh"))}\n")
    File.chmod!(hook, 0o755)

    ExUnit.Callbacks.on_exit(fn ->
      for {_, gate} <- gates, not File.exists?(gate), do: File.write(gate, "1")
    end)

    {:ok, _} =
      HalC2.Projects.mutate(%{
        "type" => "project.update",
        "projectId" => id,
        "scripts" => [
          %{
            "id" => "setup",
            "name" => "Setup",
            "command" => "sh #{sh(Path.join(dir, "setup.sh"))}",
            "icon" => "configure",
            "runOnWorktreeCreate" => true,
            "async" => false
          }
        ]
      })

    World.await_row(id, &match?([_], &1["scripts"]))
    Map.put(context, :gates, gates)
  end

  defp open_gate(context, name, code), do: File.write!(context.gates[name], code)

  defp await_run(context, status), do: runs_when(context, "new", [status])

  # The thread's runs once they have exactly `statuses`.
  defp runs_when(context, thread, statuses) do
    World.await_runs(context, thread, statuses, 10_000)
    World.runs(context, thread)
  end

  defp await_setup(thread_id, fun) do
    receive do
      {:hal_c2_worktree_setup, ^thread_id, snapshot} ->
        if fun.(snapshot), do: snapshot, else: await_setup(thread_id, fun)
    after
      10_000 -> flunk("the worktree setup never got there")
    end
  end

  # A process that has not ended: there and not a zombie.
  defp alive?(pid) do
    case File.read("/proc/#{pid}/stat") do
      {:ok, stat} -> not String.match?(stat, ~r/\) Z /)
      {:error, _} -> false
    end
  end

  defp script_tail(snapshot) do
    Enum.find_value(snapshot["stages"] || [], [], &(&1["id"] == "setup-script" && &1["tail"])) ||
      []
  end

  defp errors(context) do
    World.state(context, "new")
    |> HalC2.StreamState.list("turn-item")
    |> Enum.filter(&(&1["type"] == "error"))
  end

  defp preparation_item(context, run) do
    World.state(context, "new")
    |> HalC2.StreamState.get("turn-item")
    |> Map.fetch!("turn-item:workspace-preparation:#{run["id"]}")
  end

  defp item_title(context), do: preparation_item(context, hd(World.runs(context, "new")))["title"]

  defp prepared(context, type, fields) do
    [run] = World.runs(context, "new")

    command =
      Map.merge(
        %{"type" => type, "threadId" => World.thread_id(context, "new"), "runId" => run["id"]},
        fields
      )

    {reply, context} = World.dispatch(context, command)
    assert {:ok, %{"sequence" => _}} = reply
    context
  end

  defp user_messages(context) do
    World.state(context, "new")
    |> HalC2.StreamState.list("message")
    |> Enum.filter(&(&1["role"] == "user"))
  end

  # Title generation runs `codex exec` through a per-scenario fake: it fails its
  # first `fails` calls and then answers `title`, logging each call.
  defp text_model(context, fails, title) do
    dir = Mc.tmp_dir(context.mc, "text")
    script = Path.join(dir, "codex")

    File.write!(script, """
    #!/usr/bin/env python3
    import json, os, sys
    args = sys.argv[1:]
    # Asked which MCP servers to switch off, after any config overrides; not a
    # generation attempt.
    if args[-3:] == ["mcp", "list", "--json"]:
        print("[]")
        sys.exit(0)
    prompt = sys.stdin.read()
    with open(#{inspect(text_log(context))}, "a") as f:
        f.write(json.dumps({"argv": args, "prompt": prompt}) + "\\n")
    with open(#{inspect(text_log(context))}) as f:
        calls = len(f.read().splitlines())
    if calls <= #{inspect(fails)}:
        sys.exit(1)
    with open(args[args.index("--output-last-message") + 1], "w") as f:
        f.write(json.dumps({"title": #{inspect(title)}, "needsRefinement": False}))
    """)

    File.chmod!(script, 0o755)
    use_text_command(script)
    Map.put(context, :text_model, script)
  end

  defp use_text_command(command) do
    previous = Application.get_env(:hal_c2, :text_codex_command)
    Application.put_env(:hal_c2, :text_codex_command, command)
    ExUnit.Callbacks.on_exit(fn -> restore_app_env(:text_codex_command, previous) end)
  end

  defp text_log(context), do: Path.join(context.mc.home, "text-calls.jsonl")

  defp text_calls(context) do
    case File.read(text_log(context)) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      {:error, :enoent} -> []
    end
  end

  # Launches from this process, so the title generation it starts can be awaited.
  defp titled_launch(context, text) do
    context =
      if context[:text_model] do
        context
      else
        System.put_env("FAKE_TEXT_LOG", text_log(context))
        ExUnit.Callbacks.on_exit(fn -> System.delete_env("FAKE_TEXT_LOG") end)
        use_text_command(@fake_text)
        context
      end

    started = System.monotonic_time(:millisecond)

    context =
      World.launch_titled(context, "new", nil, text, %{
        "title" => "Launched",
        "generateTitle" => true
      })

    Map.merge(context, %{thread: "new", launched_at: started, title_tasks: title_tasks(context)})
  end

  # The title effects recorded for the launched thread, once there are any.
  defp title_tasks(context) do
    case context.threads["new"] do
      nil ->
        []

      id ->
        id
        |> HalC2.Orchestration.Effects.effects()
        |> Enum.filter(&(&1["type"] == "thread-title.generate"))
    end
  end

  defp await_title_tasks(context) do
    assert :ok =
             HalC2.Orchestration.Effects.drain(World.thread_id(context, "new"), 10_000)
  end

  # Whether `waiter` stopped watching the stream (`HalC2.Streams.Server.unsubscribe/2`)
  # in what `server` received while traced; the trace's other messages go with it.
  defp stopped_watching?(server, waiter) do
    receive do
      {:trace, ^server, :receive, {:"$gen_cast", {:unsubscribe, ^waiter}}} -> true
      {:trace, ^server, :receive, _} -> stopped_watching?(server, waiter)
    after
      0 -> false
    end
  end

  defp claude_runtime(context) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, "Background"))
    pid
  end

  defp claude_says(context, message) do
    pid = claude_runtime(context)
    send(pid, {:claude, :sys.get_state(pid).session, {:message, message}})
  end

  # Puts an app env key back as it was; one that was unset stays unset (a nil value
  # would override `Application.get_env/3` defaults in later scenarios).
  defp restore_app_env(key, nil), do: Application.delete_env(:hal_c2, key)
  defp restore_app_env(key, value), do: Application.put_env(:hal_c2, key, value)
end
