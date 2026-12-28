defmodule HalC2.Steps.Orchestration.CheckpointsAndRollback do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  Steps for `features/mc/orchestration/checkpoints-and-rollback.feature`: real turns
  on the fake Codex CLI (`test/support/fake_codex.py`: "write NAME", "indent NAME",
  "fill NAME", "fail") capture real checkpoints in a git worktree of the thread's own.
  """

  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Checkpoint
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World
  alias HalC2.Test.OtherMc

  # --- setup ---------------------------------------------------------------------

  step "thread {string} exists in {string} in its own worktree",
       %{args: [thread, project]} = context do
    {path, branch} = worktree(context, project, thread)

    context
    |> World.create_thread(thread, project, %{"worktreePath" => path, "branch" => branch})
    |> Map.put(:run_title, thread)
  end

  step "thread {string} works in a folder that is not a git repository",
       %{args: [thread]} = context do
    folder = Path.join(context.mc.home, "plain-#{thread}")
    File.mkdir_p!(folder)
    refute Checkpoint.repo?(folder)

    context
    |> World.create_thread(thread, "demo", %{"worktreePath" => folder})
    |> Map.put(:run_title, thread)
  end

  step "thread {string} works in the project root", %{args: [thread]} = context do
    World.patch_thread(context, thread, %{"worktreePath" => nil, "branch" => nil})
  end

  step "thread {string} also points at the worktree of {string}",
       %{args: [other, thread]} = context do
    path = World.thread(context, thread)["worktreePath"]
    World.create_thread(context, other, "demo", %{"worktreePath" => path})
  end

  step ~r/^thread "(?<other>[^"]+)" is running a turn in a (?<where>folder inside|folder around|linked worktree inside) the worktree of "(?<thread>[^"]+)"$/,
       %{args: [other, where, thread]} = context do
    worktree = World.thread(context, thread)["worktreePath"]

    path =
      case where do
        "folder inside" ->
          tap(Path.join(worktree, "packages/app"), &File.mkdir_p!/1)

        "folder around" ->
          Path.dirname(worktree)

        "linked worktree inside" ->
          path = Path.join(worktree, ".worktrees/#{other}")
          World.git!(worktree, ["worktree", "add", "-q", "-b", other, path])
          File.write!(Path.join(path, "unsaved.txt"), "being written\n")
          path
      end

    working(context, other, path, thread)
  end

  step "thread {string} is running a turn in the worktree of {string} through a symbolic link",
       %{args: [other, thread]} = context do
    link = Path.join(context.mc.home, "link-#{other}")
    File.ln_s!(World.thread(context, thread)["worktreePath"], link)
    working(context, other, link, thread)
  end

  # `other` at work in `path` while `thread` has a run to rewind.
  defp working(context, other, path, thread) do
    context = World.create_thread(context, other, "demo", %{"worktreePath" => path})
    World.send_turn(context, other, "wait for me")
    World.await_runs(context, other, ["running"])

    context
    |> complete_through(thread, 2)
    |> Map.merge(%{busy: path, busy_before: folder_files(path)})
  end

  step "the command fails saying that {string} is running a turn in that folder",
       %{args: [other]} = context do
    assert {:error, message, _} = context.reply

    assert message =~
             ~s("#{other}" is running a turn in #{Checkpoint.Restores.real(context.busy)})

    assert message =~ "without restoring files"
    context
  end

  step "no file in the worktree of {string} is changed", %{args: [thread]} = context do
    assert tree(cwd(context, thread)) == context.tree_before
    assert File.exists?(Path.join(cwd(context, thread), "run-2.txt"))
    context
  end

  step "the worktree of {string} holds its files as of run {int}",
       %{args: [thread, n]} = context do
    assert {:ok, _} = context.reply
    cwd = cwd(context, thread)
    assert File.exists?(Path.join(cwd, "run-#{n}.txt"))
    refute File.exists?(Path.join(cwd, "run-#{n + 1}.txt"))
    context
  end

  step "the files in the folder of {string} are as they were", context do
    assert context.busy_before["unsaved.txt"] == "being written\n"
    assert folder_files(context.busy) == context.busy_before
    context
  end

  defp folder_files(path) do
    for name <- File.ls!(path),
        file = Path.join(path, name),
        File.regular?(file),
        into: %{},
        do: {name, File.read!(file)}
  end

  step "the user has staged {string} in the worktree", %{args: [file]} = context do
    cwd = cwd(context, "t1")
    File.write!(Path.join(cwd, file), "staged change\n", [:append])
    World.git!(cwd, ["add", file])
    context
  end

  # A file where the ref namespace needs a directory makes every checkpoint write fail.
  step ~r/^capturing the (workspace|baseline) of "(?<thread>[^"]+)" fails$/,
       %{args: [_what, thread]} = context do
    common =
      String.trim(
        git(cwd(context, thread), ~w(rev-parse --path-format=absolute --git-common-dir))
      )

    File.write!(Path.join(common, "refs/hal-c2"), "")
    Map.put(context, :run_title, thread)
  end

  # --- runs ----------------------------------------------------------------------

  step "a run of {string} completes after changing {string}", %{args: [thread, file]} = context do
    complete(context, thread, "write #{file}")
  end

  step "a run of {string} completes", %{args: [thread]} = context do
    run = World.finish_turn(context, thread, "hello")
    assert run["status"] == "completed"
    Map.put(context, :run_title, thread)
  end

  step "a run of {string} completed and captured a checkpoint", %{args: [thread]} = context do
    context = complete(context, thread, "write a.txt")
    assert %{"status" => "ready"} = checkpoint(context, thread, 1)
    context
  end

  step "run {int} of {string} completed", %{args: [n, thread]} = context do
    complete_through(context, thread, n)
  end

  step "runs {int} and {int} of {string} completed with checkpoints",
       %{args: [_first, last, thread]} = context do
    complete_through(context, thread, last)
  end

  step "runs {int}, {int} and {int} of {string} completed with checkpoints",
       %{args: [_first, _second, last, thread]} = context do
    complete_through(context, thread, last)
  end

  step "run {int} of {string} failed", %{args: [n, thread]} = context do
    context = complete_through(context, thread, n - 1)
    assert %{"status" => "failed"} = World.finish_turn(context, thread, "fail")
    context
  end

  step "run {int} of {string} only re-indented a file", %{args: [n, thread]} = context do
    context = complete_through(context, thread, n - 1)
    File.write!(Path.join(cwd(context, thread), "notes.txt"), "one\ntwo\n")
    complete(context, thread, "indent notes.txt")
  end

  step "run {int} of {string} produced a diff larger than 10 MB",
       %{args: [n, thread]} = context do
    context = complete_through(context, thread, n - 1)
    complete(context, thread, "fill big.txt", 60_000)
  end

  step "run {int} of {string} created {string} and the ignored {string}",
       %{args: [n, thread, file, ignored]} = context do
    cwd = cwd(context, thread)
    File.write!(Path.join(cwd, ".gitignore"), Path.dirname(ignored) <> "/\n")
    World.git!(cwd, ~w(add .gitignore))
    World.git!(cwd, ~w(commit -q -m ignore))
    context = complete_through(context, thread, n - 1)
    # Written between the runs, so run `n`'s checkpoint is the first to see it.
    File.mkdir_p!(Path.join(cwd, Path.dirname(ignored)))
    File.write!(Path.join(cwd, ignored), "built\n")
    complete(context, thread, "write #{file}")
  end

  step "thread {string} is a fork of {string} after run {int}",
       %{args: [fork, thread, n]} = context do
    fork(context, fork, thread, n)
  end

  defp fork(context, fork, thread, n) do
    context = complete_through(context, thread, n)
    run = Enum.find(World.runs(context, thread), &(&1["ordinal"] == n))
    id = "th-#{fork}-#{System.unique_integer([:positive])}"

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.fork",
        "commandId" => "cmd-fork-#{id}",
        "createdBy" => "user",
        "creationSource" => "web",
        "sourceThreadId" => World.thread_id(context, thread),
        "targetThreadId" => id,
        "sourcePoint" => %{"type" => "run", "runId" => run["id"]}
      })

    World.await_row(id, & &1)
    put_in(context, [:threads, fork], id)
  end

  step "the host loses power right after the capture", context do
    # Git flushes checkpoint objects and refs before publishing them; what is on
    # disk now is what a machine that lost power comes back to.
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  # --- checkpoints ---------------------------------------------------------------

  step "a ready checkpoint for that run exists under a hidden checkpoint ref", context do
    checkpoint = last_checkpoint(context)
    assert checkpoint["status"] == "ready"
    assert "refs/hal-c2/orchestration-v2/checkpoints/" <> _ = checkpoint["ref"]
    cwd = cwd(context, context.run_title)
    assert Checkpoint.exists?(cwd, checkpoint["ref"])
    # Hidden: no branch or tag shows it.
    refute git(cwd, ~w(for-each-ref refs/heads refs/tags)) =~ "checkpoint"
    context
  end

  step "the checkpoint lists {string} with its added and removed line counts",
       %{args: [file]} = context do
    assert [%{"path" => ^file, "additions" => 1, "deletions" => 0}] =
             last_checkpoint(context)["files"]

    context
  end

  step "{string} is still the only staged change", %{args: [file]} = context do
    assert git(cwd(context, "t1"), ~w(diff --cached --name-only)) == file <> "\n"
    context
  end

  step "the run's checkpoint is missing", context do
    assert %{"status" => "missing"} = last_checkpoint(context)
    context
  end

  step "the run's checkpoint has status error", context do
    assert %{"status" => "error", "files" => []} = last_checkpoint(context)
    context
  end

  step "the turn starts anyway", context do
    World.await_runs(context, context.run_title, ["completed"])
    assert [[%{"text" => "Hi"} | _]] = World.provider_inputs(context)
    context
  end

  step "the checkpoint ref is readable after the MC restarts", context do
    %{"ref" => ref} = checkpoint(context, "t1", 1)
    assert Checkpoint.exists?(cwd(context, "t1"), ref)

    {reply, context} =
      World.call(context, "orchestration.getTurnDiff", %{
        "threadId" => World.thread_id(context, "t1"),
        "fromTurnCount" => 0,
        "toTurnCount" => 1
      })

    assert {:ok, %{"diff" => diff}} = reply
    assert diff =~ "+++ b/a.txt"
    context
  end

  # --- diffs ---------------------------------------------------------------------

  step "a client asks for the diff from turn {int} to turn {int} of {string}",
       %{args: [from, to, thread]} = context do
    diff(context, thread, from, to)
  end

  step "a client asks for the full diff of {string} through turn {int}",
       %{args: [thread, to]} = context do
    {reply, context} =
      World.call(context, "orchestration.getFullThreadDiff", %{
        "threadId" => World.thread_id(context, thread),
        "toTurnCount" => to
      })

    Map.put(context, :reply, reply)
  end

  step "a client asks for the diff of turn {int}", %{args: [n]} = context do
    diff(context, context.run_title, n - 1, n)
  end

  step "asking again without ignoring whitespace shows the re-indentation", context do
    context = diff(context, context.run_title, 0, 1, %{"ignoreWhitespace" => false})
    assert {:ok, %{"diff" => patch}} = context.reply
    assert patch =~ "-one\n"
    assert patch =~ "+  one\n"
    context
  end

  step "the patch shows what run {int} changed", %{args: [n]} = context do
    patch = patch(context)
    assert patch =~ "+++ b/run-#{n}.txt"
    refute patch =~ "run-#{n - 1}.txt"
    context
  end

  step "the patch shows everything runs {int} and {int} changed", %{args: [a, b]} = context do
    patch = patch(context)
    assert patch =~ "+++ b/run-#{a}.txt"
    assert patch =~ "+++ b/run-#{b}.txt"
    context
  end

  step "the patch starts from the workspace before the first run of {string}",
       %{args: [thread]} = context do
    patch = patch(context)
    first = Enum.min_by(World.runs(context, thread), & &1["ordinal"])
    assert first["ordinal"] == 1
    assert patch =~ "+++ b/run-1.txt"
    assert patch =~ "+++ b/run-2.txt"
    refute patch =~ "README.md"
    context
  end

  step "the patch is empty", context do
    assert patch(context) == ""
    context
  end

  step "the request fails instead of sending the whole patch", context do
    assert {:error, message, _detail} = context.reply
    assert byte_size(message) < 10_000
    context
  end

  # --- rewinding -----------------------------------------------------------------

  step "the user rewinds {string} to the checkpoint of run {int}",
       %{args: [thread, n]} = context do
    rewind(context, thread, n)
  end

  step "the user rewinds {string} to run {int}", %{args: [thread, n]} = context do
    cond do
      # A thread that moved to another machine is rewound there.
      context[:move_to] ->
        HalC2.Steps.Threads.MovingBetweenMachines.rewind_moved(context, thread, n)

      # Held at its restore so a later step can act while it runs.
      context[:rewind_gate] ->
        held_rewind(context, thread, n)

      true ->
        context |> ensure_later_runs(thread, n) |> rewind(thread, n)
    end
  end

  step "the user rewinds {string} to run {int} restoring files", %{args: [thread, n]} = context do
    context |> ensure_later_runs(thread, n) |> rewind(thread, n, %{"restoreFiles" => true})
  end

  # Git cannot write the worktree's index while another git process holds its lock.
  step "the user rewinds {string} to run {int} and restoring the files fails",
       %{args: [thread, n]} = context do
    cwd = cwd(context, thread)
    lock = Path.join(String.trim(git(cwd, ["rev-parse", "--absolute-git-dir"])), "index.lock")
    ref = checkpoint(context, thread, n)["ref"]
    commit = git(cwd, ["rev-parse", ref])
    before = tree(cwd)
    File.write!(lock, "")
    context = rewind(context, thread, n)
    File.rm!(lock)
    Map.merge(context, %{tree_before: before, checkpoint_commit: commit})
  end

  step "the user rewinds {string} to run {int} without restoring files",
       %{args: [thread, n]} = context do
    rewind(context, thread, n, %{"restoreFiles" => false})
  end

  step "the user rewinds {string} to the baseline checkpoint", %{args: [thread]} = context do
    rewind(context, thread, 0)
  end

  step "the user rewinds thread {string} to a checkpoint", %{args: [id]} = context do
    scope = Checkpoint.scope_id(id)

    {reply, context} =
      World.dispatch(context, %{
        "type" => "checkpoint.rollback",
        "threadId" => id,
        "scopeId" => scope,
        "checkpointId" => Checkpoint.checkpoint_id(scope, 1)
      })

    Map.put(context, :reply, reply)
  end

  step "the user rewinds it to run {int}", %{args: [n]} = context do
    rewind(context, context.run_title, n)
  end

  step "the user rewinds it to an early run", context do
    rewind(context, context.run_title, 1)
  end

  step ~r/^"(?<thread>[^"]+)" was rewound past runs (?<a>\d+) and (?<b>\d+)$/,
       %{args: [thread, _a, b]} = context do
    context = context |> complete_through(thread, String.to_integer(b)) |> rewind(thread, 1)
    assert {:ok, _} = context.reply
    context
  end

  step "runs 1, 2 and 3 of {string} completed and {string} was rewound to run 2 and then to run 1",
       %{args: [thread, thread]} = context do
    context = complete_through(context, thread, 3)

    Enum.reduce([2, 1], context, fn n, context ->
      context = rewind(context, thread, n)
      assert {:ok, _} = context.reply, "rewinding to run #{n} failed: #{inspect(context.reply)}"
      context
    end)
  end

  # Codex cuts its history before the first turn it drops (the fake names the cut
  # thread after that turn), so after both rewinds its conversation ends with turn 1.
  step "the provider receives the history through run {int}", %{args: [1]} = context do
    if context[:during_rewind],
      do: history_after_held_rewind(context),
      else: history_after_two_rewinds(context)
  end

  # The message sent while the rewind ran: one revert, then its turn starts on
  # the rewound conversation (run 3, after run 1).
  defp history_after_held_rewind(context) do
    thread = context.run_title
    run = World.await_latest_run(context, thread, "completed", 10_000)
    assert run["ordinal"] == 3
    assert rewind_requests(context) == ["thread/revert"]

    assert [%{"beforeTurnId" => "native-turn-2"}] =
             World.codex_requests(context, "thread/revert")

    start = List.last(World.codex_requests(context, "turn/start"))
    assert hd(start["input"])["text"] == "Again"
    assert start["threadId"] == "native-thread-1-before-native-turn-2"

    state = World.state(context, thread)
    [provider_thread] = StreamState.list(state, "provider-thread")
    assert start["threadId"] == get_in(provider_thread, ["nativeThreadRef", "nativeId"])
    assert provider_thread["lastRunOrdinal"] == 3
    Map.put(context, :again, start)
  end

  defp history_after_two_rewinds(context) do
    thread = context.run_title
    assert {:ok, _} = context.reply, "message.dispatch failed: #{inspect(context.reply)}"
    run = World.await_latest_run(context, thread, "completed", 10_000)
    assert run["ordinal"] == 4

    # Each rewind cut the conversation before the first turn still in it: run 3's, then
    # run 2's (run 3's was already gone and is not counted again).
    assert rewind_requests(context) == ["thread/revert", "thread/revert"]

    assert [%{"beforeTurnId" => "native-turn-3"}, %{"beforeTurnId" => "native-turn-2"}] =
             World.codex_requests(context, "thread/revert")

    start = List.last(World.codex_requests(context, "turn/start"))
    assert hd(start["input"])["text"] == "Again"
    assert start["threadId"] == "native-thread-1-before-native-turn-2"

    state = World.state(context, thread)
    [provider_thread] = StreamState.list(state, "provider-thread")
    assert start["threadId"] == get_in(provider_thread, ["nativeThreadRef", "nativeId"])
    assert provider_thread["lastRunOrdinal"] == 4
    Map.put(context, :again, start)
  end

  step "neither rolled-back run is replayed", context do
    thread = context.run_title
    runs = runs_by_ordinal(World.state(context, thread))

    assert %{1 => "completed", 2 => "rolled_back", 3 => "rolled_back", 4 => "completed"} =
             Map.new(runs, fn {ordinal, run} -> {ordinal, run["status"]} end)

    # The provider continued its own conversation: no transcript was handed over, and
    # nothing of runs 2 and 3 was sent to it again.
    prompt = Enum.map_join(context.again["input"], "\n", &(&1["text"] || ""))
    refute prompt =~ "<conversation_history>"
    refute prompt =~ "run-2.txt" or prompt =~ "run-3.txt"
    assert World.entities(context, thread, "context-handoff") == []

    assert Enum.count(World.provider_prompts(context, "codex"), &(&1 =~ "write run-2.txt")) == 1
    assert Enum.count(World.provider_prompts(context, "codex"), &(&1 =~ "write run-3.txt")) == 1
    context
  end

  step "the provider still holds the conversation through run {int}", %{args: [n]} = context do
    thread = context.run_title
    assert {:error, "Could not restore the checkpoint: " <> _, _} = context.reply
    # It was never asked to drop a turn, and its conversation is the one run 2 ended in.
    assert rewind_requests(context) == []
    state = World.state(context, thread)
    [provider_thread] = StreamState.list(state, "provider-thread")
    assert provider_thread["lastRunOrdinal"] == n
    assert get_in(provider_thread, ["nativeThreadRef", "nativeId"]) == "native-thread-1"
    assert Enum.map(World.runs(context, thread), & &1["status"]) == ["completed", "completed"]
    context
  end

  step "the next message to {string} continues after run {int}", %{args: [thread, n]} = context do
    assert %{"status" => "completed", "ordinal" => ordinal} =
             World.finish_turn(context, thread, "Next")

    assert ordinal == n + 1
    start = List.last(World.codex_requests(context, "turn/start"))
    assert start["threadId"] == "native-thread-1"
    prompt = Enum.map_join(start["input"], "\n", &(&1["text"] || ""))
    assert prompt == "Next"
    assert rewind_requests(context) == []
    context
  end

  step "every run after run {int} of {string} is already rolled back",
       %{args: [n, thread]} = context do
    context =
      context
      |> complete_through(thread, n + 1)
      |> rewind(thread, n, %{"restoreFiles" => false})

    assert {:ok, _} = context.reply
    Map.put(context, :rewind_requests, rewind_requests(context))
  end

  step "a Claude thread whose run 1 recorded no provider message", context do
    {path, branch} = worktree(context, "demo", "claude")

    context =
      context
      |> World.create_thread("claude", "demo", %{
        "worktreePath" => path,
        "branch" => branch,
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "haiku"}
      })
      |> Map.put(:run_title, "claude")

    for text <- ["hello", "hello again"],
        do: assert(%{"status" => "completed"} = World.finish_turn(context, "claude", text))

    turn =
      context
      |> World.state("claude")
      |> StreamState.list("provider-turn")
      |> Enum.find(&(&1["ordinal"] == 1))

    assert get_in(turn, ["nativeTurnRef", "nativeId"])
    put(context, "claude", "provider-turn", turn["id"], %{"nativeTurnRef" => nil})
  end

  step "a Codex thread whose history needs more than one page to rewind", context do
    context = World.providers(context)
    ["env" | rest] = Application.get_env(:hal_c2, :codex_command)
    Application.put_env(:hal_c2, :codex_command, ["env", "FAKE_CODEX_PAGE_SIZE=1" | rest])
    complete_through(context, "t1", 3)
  end

  # The outline's situations. Checkpoint ids in its messages are the names it gives.
  # A thread of this feature (`context.run_title`, its worktree) first completes a
  # run to rewind to; elsewhere (runs, queue-and-steering) the turn just runs.
  step "{string} has a running turn", %{args: [thread]} = context do
    if context[:run_title] do
      context = complete_through(context, thread, 1)
      World.send_turn(context, thread, "wait for me")
      World.await_runs(context, thread, ["completed", "running"])
      context
    else
      World.running_turn(context, thread)
    end
  end

  step "the checkpoint of run {int} is missing", %{args: [n]} = context do
    context = complete_through(context, "t1", n)
    real = checkpoint(context, "t1", n)
    id = "checkpoint-#{n}"
    entity = %{real | "id" => id, "status" => "missing"}
    put(context, "t1", "checkpoint", id, entity)
    Map.put(context, :rewind_checkpoint, id)
  end

  step "the checkpoint is named with a different scope", context do
    context = complete_through(context, "t1", 1)
    entity = %{checkpoint(context, "t1", 1) | "id" => "checkpoint-1"}
    put(context, "t1", "checkpoint", "checkpoint-1", entity)
    Map.merge(context, %{rewind_checkpoint: "checkpoint-1", rewind_scope: "other-scope"})
  end

  step "{string} has no active provider thread", %{args: [thread]} = context do
    context = complete_through(context, thread, 1)
    World.patch_thread(context, thread, %{"activeProviderThreadId" => nil})
  end

  # --- rewind outcomes -----------------------------------------------------------

  step "runs {int} and {int} are rolled back and their root nodes too",
       %{args: [a, b]} = context do
    assert {:ok, _} = context.reply
    state = World.state(context, context.run_title)
    runs = runs_by_ordinal(state)

    for n <- [a, b] do
      run = runs[n]
      assert run["status"] == "rolled_back"
      assert StreamState.get(state, "node")[run["rootNodeId"]]["status"] == "rolled_back"
    end

    assert runs[a - 1]["status"] == "completed"
    context
  end

  step "the checkpoints of runs {int} and {int} are stale and their refs are deleted",
       %{args: [a, b]} = context do
    cwd = cwd(context, context.run_title)

    for n <- [a, b] do
      checkpoint = checkpoint(context, context.run_title, n)
      assert checkpoint["status"] == "stale"
      refute Checkpoint.exists?(cwd, checkpoint["ref"])
    end

    assert Checkpoint.exists?(cwd, checkpoint(context, context.run_title, a - 1)["ref"])
    context
  end

  step "the provider conversation continues from run {int}", %{args: [n]} = context do
    state = World.state(context, context.run_title)
    thread = StreamState.get(state, "thread")[World.thread_id(context, context.run_title)]
    provider_thread = StreamState.get(state, "provider-thread")[thread["activeProviderThreadId"]]
    assert provider_thread["lastRunOrdinal"] == n
    # Codex cut its history before the first dropped turn.
    assert get_in(provider_thread, ["nativeThreadRef", "nativeId"]) ==
             "native-thread-1-before-native-turn-#{n + 1}"

    context
  end

  step "the worktree matches the checkpoint of run {int}", %{args: [n]} = context do
    assert_worktree(context, checkpoint(context, context.run_title, n)["ref"])
  end

  step "the worktree matches the workspace before run {int}", %{args: [n]} = context do
    assert_worktree(context, checkpoint(context, context.run_title, n - 1)["ref"])
  end

  step "run {int} is rolled back", %{args: [n]} = context do
    assert {:ok, _} = context.reply
    runs = runs_by_ordinal(World.state(context, context.run_title))
    assert runs[n]["status"] == "rolled_back"
    for {ordinal, run} <- runs, ordinal < n, do: assert(run["status"] == "completed")
    context
  end

  step "the worktree is unchanged", context do
    assert tree(cwd(context, context.run_title)) == context.tree_before
    context
  end

  step "the file {string} is gone", %{args: [file]} = context do
    assert {:ok, _} = context.reply
    refute File.exists?(Path.join(cwd(context, context.run_title), file))
    context
  end

  step "{string} is still there", %{args: [file]} = context do
    assert File.read!(Path.join(cwd(context, context.run_title), file)) == "built\n"
    context
  end

  step "nothing is left staged", context do
    assert git(cwd(context, context.run_title), ~w(diff --cached --name-only)) == ""
    context
  end

  step "clients see the worktree's git status after the restore", context do
    assert {:ok, _} = context.reply
    cwd = cwd(context, context.run_title)
    local = HalC2.Vcs.local_status(cwd)
    refute Enum.any?(local["workingTree"]["files"], &(&1["path"] == "run-2.txt"))
    assert_receive {:hal_c2_vcs, ^cwd, %{"_tag" => "localUpdated", "local" => ^local}}, 5_000
    context
  end

  step "the items of runs {int} and {int} are not shown", %{args: [a, b]} = context do
    state = World.state(context, context.run_title)
    runs = runs_by_ordinal(state)
    hidden = MapSet.new([runs[a]["id"], runs[b]["id"]])
    items = StreamState.list(state, "turn-item")
    # They are still stored, only hidden.
    assert Enum.any?(items, &MapSet.member?(hidden, &1["runId"]))
    refute Enum.any?(context.timeline, &MapSet.member?(hidden, &1["runId"]))
    assert Enum.any?(context.timeline, &(&1["runId"] == runs[a - 1]["id"]))
    context
  end

  step "the command fails explaining that file restore requires an isolated worktree",
       context do
    assert {:error, "File restore requires an isolated worktree." <> _, _} = context.reply
    context
  end

  step "suggests rewinding the conversation without restoring files", context do
    {:error, message, _} = context.reply
    assert message =~ "Rewind the conversation without restoring files instead."
    context
  end

  step "the provider is not asked to drop any turns", context do
    assert {:ok, _} = context.reply
    assert context.rewind_requests != []
    assert rewind_requests(context) == context.rewind_requests
    context
  end

  step "the rewind ends with an error", context do
    assert {:error, "Could not restore the checkpoint: " <> detail, _} = context.reply
    assert detail =~ "index.lock"
    assert tree(cwd(context, context.run_title)) == context.tree_before
    context
  end

  # No run is active or rolled back, and the thread takes its next message.
  step "{string} is not left waiting", %{args: [thread]} = context do
    assert Enum.map(World.runs(context, thread), & &1["status"]) == ["completed", "completed"]
    assert %{"status" => "completed", "ordinal" => 3} = World.finish_turn(context, thread, "Next")
    context
  end

  step "the checkpoint of run {int} is still the last valid checkpoint", %{args: [n]} = context do
    checkpoint = checkpoint(context, context.run_title, n)
    assert checkpoint["status"] == "ready"

    assert git(cwd(context, context.run_title), ["rev-parse", checkpoint["ref"]]) ==
             context.checkpoint_commit

    context
  end

  # Codex answers thread/revert with its own reason (the turn is not on the
  # latest history page); there is no thread/rollback fallback to ask instead.
  step "the command fails explaining the provider could not roll back", context do
    assert {:error, "Failed to roll back codex provider thread " <> rest, _} = context.reply
    assert rest =~ "is not on the latest history page"
    assert rewind_requests(context) == ["thread/revert"]
    context
  end

  step "no run is marked rolled back", context do
    statuses = context |> World.runs(context.run_title) |> Enum.map(& &1["status"])
    assert statuses == ["completed", "completed", "completed"]
    context
  end

  # --- capture corners -----------------------------------------------------------

  step "the worktree of {string} is a sparse checkout that leaves out the folder {string}",
       %{args: [thread, folder]} = context do
    cwd = sparse_fixture(context, thread, folder)
    World.git!(cwd, ["sparse-checkout", "set", "--cone", "src"])
    refute File.exists?(Path.join(cwd, "#{folder}/guide.md"))
    context |> Map.put(:sparse_folder, folder) |> Map.put(:run_title, thread)
  end

  step "the checkpoint still holds {string}", %{args: [folder]} = context do
    checkpoint = last_checkpoint(context)
    assert checkpoint["status"] == "ready"

    assert git(cwd(context, context.run_title), [
             "show",
             "#{checkpoint["ref"]}:#{folder}/guide.md"
           ]) == "guide\n"

    context
  end

  step "the turn's diff does not list the files of {string} as removed",
       %{args: [folder]} = context do
    files = last_checkpoint(context)["files"]
    refute Enum.any?(files, &String.starts_with?(&1["path"], folder <> "/"))
    context = diff(context, context.run_title, 0, 1)
    refute patch(context) =~ "guide.md"
    context
  end

  step "the worktree of {string} holds a folder {string} that is its own repository with no commits",
       %{args: [thread, folder]} = context do
    nested = Path.join(cwd(context, thread), folder)
    File.mkdir_p!(nested)
    World.git!(nested, ~w(init -q -b main))
    File.write!(Path.join(nested, "lib.txt"), "lib\n")
    Map.put(context, :run_title, thread)
  end

  step "the checkpoint is captured without {string}", %{args: [folder]} = context do
    checkpoint = last_checkpoint(context)
    assert checkpoint["status"] == "ready"

    tree =
      git(cwd(context, context.run_title), ["ls-tree", "-r", "--name-only", checkpoint["ref"]])

    assert tree =~ "README.md"
    refute tree =~ folder
    context
  end

  step "the worktree of {string} holds more than {int} untracked folders that need checking for their own repositories",
       %{args: [thread, count]} = context do
    cwd = cwd(context, thread)

    for i <- 1..(count + 1) do
      nested = Path.join(cwd, "nested-#{i}")
      File.mkdir_p!(nested)
      World.git!(nested, ~w(init -q -b main))
      File.write!(Path.join(nested, "lib.txt"), "lib\n")
    end

    Map.put(context, :run_title, thread)
  end

  # One run is already captured, so only the next run's capture pays the slow
  # probing (its baseline is the checkpoint that already exists).
  step "the worktree of {string} holds untracked folders that take longer than 5 seconds to check",
       %{args: [thread]} = context do
    context = complete_through(context, thread, 1)
    cwd = cwd(context, thread)
    nested = Path.join(cwd, "slow-lib")
    File.mkdir_p!(nested)
    World.git!(nested, ~w(init -q -b main))
    File.write!(Path.join(nested, "lib.txt"), "lib\n")

    dir = HalC2.Test.Mc.tmp_dir(context.mc, "slow-git")
    script = Path.join(dir, "git")

    File.write!(script, """
    #!/bin/sh
    case "$PWD" in */slow-lib) case "$*" in *rev-parse*) exec sleep 10;; esac;; esac
    exec #{sh(System.find_executable("git"))} "$@"
    """)

    File.chmod!(script, 0o755)
    World.put_app_env(:git_command, script)
    Map.put(context, :run_title, thread)
  end

  step "the checkpoint is marked as an error", context do
    assert %{"status" => "error", "files" => []} = last_checkpoint(context)
    context
  end

  step "a checkpoint of {string} exists only under the old hidden namespace",
       %{args: [thread]} = context do
    context = complete(context, thread, "write a.txt")
    cwd = cwd(context, thread)
    checkpoint = checkpoint(context, thread, 1)
    legacy = String.replace_prefix(checkpoint["ref"], "refs/hal-c2/", "refs/t3/")
    oid = String.trim(git(cwd, ["rev-parse", checkpoint["ref"]]))
    World.git!(cwd, ["update-ref", legacy, oid])
    World.git!(cwd, ["update-ref", "-d", checkpoint["ref"]])
    Map.merge(context, %{legacy_ref: legacy, legacy_checkpoint: checkpoint})
  end

  step "the user views that turn's diff or rewinds to it", context do
    thread = context.run_title

    {diff_reply, context} =
      World.call(context, "orchestration.getTurnDiff", %{
        "threadId" => World.thread_id(context, thread),
        "fromTurnCount" => 0,
        "toTurnCount" => 1
      })

    cwd = cwd(context, thread)
    File.write!(Path.join(cwd, "a.txt"), "changed after\n")
    File.write!(Path.join(cwd, "extra.txt"), "extra\n")
    context |> rewind(thread, 1) |> Map.put(:diff_reply, diff_reply)
  end

  step "the old checkpoint is used", context do
    assert {:ok, %{"diff" => diff}} = context.diff_reply
    assert diff =~ "+++ b/a.txt"
    assert {:ok, _} = context.reply
    cwd = cwd(context, context.run_title)
    assert File.read!(Path.join(cwd, "a.txt")) == "write a.txt\n"
    refute File.exists?(Path.join(cwd, "extra.txt"))
    context
  end

  step "the thread's checkpoints are deleted", context do
    cwd = cwd(context, context.run_title)

    for checkpoint <-
          StreamState.list(World.state(context, context.run_title), "checkpoint"),
        do: Checkpoint.delete_ref(cwd, checkpoint["ref"])

    context
  end

  step "the old checkpoint is deleted along with the new ones", context do
    cwd = cwd(context, context.run_title)
    refute Checkpoint.exists?(cwd, context.legacy_checkpoint["ref"])

    {:ok, %{status: status}} =
      HalC2.Git.run(cwd, ["rev-parse", "--verify", "--quiet", context.legacy_ref <> "^{commit}"])

    assert status != 0
    context
  end

  step "the user has no git name or email configured", context do
    cwd = cwd(context, "t1")

    for key <- ~w(user.name user.email),
        do: HalC2.Git.run(cwd, ["config", "--unset", key])

    context
  end

  step "the checkpoint is captured", context do
    checkpoint = last_checkpoint(context)
    assert checkpoint["status"] == "ready"
    cwd = cwd(context, context.run_title)
    assert Checkpoint.exists?(cwd, checkpoint["ref"])

    assert git(cwd, ["log", "-1", "--format=%an <%ae>", checkpoint["ref"]]) ==
             "HAL-C2 <hal-c2@users.noreply.github.com>\n"

    context
  end

  step "a checkpoint of {string} was captured a moment ago", %{args: [thread]} = context do
    cwd = cwd(context, thread)
    File.mkdir_p!(Path.join(cwd, "src"))
    File.write!(Path.join(cwd, "src/a.ts"), "one\n")
    World.git!(cwd, ["add", "src/a.ts"])
    World.git!(cwd, ~w(commit -q -m a))
    complete(context, thread, "hello")
  end

  step "{string} was edited again within the same second without its size or modification time changing",
       %{args: [file]} = context do
    path = Path.join(cwd(context, context.run_title), file)
    %{mtime: mtime} = File.stat!(path, time: :posix)
    File.write!(path, "two\n")
    File.touch!(path, mtime)
    context
  end

  step "the checkpoint holds the new content of {string}", %{args: [file]} = context do
    checkpoint = last_checkpoint(context)
    assert checkpoint["status"] == "ready"

    assert git(cwd(context, context.run_title), ["show", "#{checkpoint["ref"]}:#{file}"]) ==
             "two\n"

    context
  end

  step ~r/^the index of the worktree of "(?<thread>[^"]+)" is (?<state>missing|not a valid index file)$/,
       %{args: [thread, state]} = context do
    cwd = cwd(context, thread)
    path = String.trim(git(cwd, ~w(rev-parse --path-format=absolute --git-path index)))

    bytes =
      case state do
        "missing" ->
          File.rm!(path)
          nil

        "not a valid index file" ->
          File.write!(path, "not an index")
          "not an index"
      end

    context
    |> Map.put(:index_state, {state, path, bytes})
    |> Map.put(:run_title, thread)
  end

  step "the checkpoint holds the files as they are on disk", context do
    checkpoint = last_checkpoint(context)
    assert checkpoint["status"] == "ready"
    cwd = cwd(context, context.run_title)

    assert git(cwd, ["show", "#{checkpoint["ref"]}:README.md"]) ==
             File.read!(Path.join(cwd, "README.md"))

    context
  end

  step ~r/^the index is still (?<state>missing|not a valid index file)$/,
       %{args: [state]} = context do
    assert {^state, path, bytes} = context.index_state

    case state do
      "missing" -> refute File.exists?(path)
      "not a valid index file" -> assert File.read!(path) == bytes
    end

    context
  end

  step "the worktree of {string} has a content filter configured and one file changed since the last commit",
       %{args: [thread]} = context do
    cwd = cwd(context, thread)
    log = Path.join(context.mc.home, "filter.log")
    File.write!(log, "")

    # The files are older than the index that adds them, so a capture that
    # keeps the index's stat data can tell they have not changed without
    # hashing them (a file stamped in the index's own second is "racily
    # clean" and git must check its content, filters and all).
    old = System.system_time(:second) - 120

    for name <- ~w(one.txt two.txt three.txt) do
      File.write!(Path.join(cwd, name), "#{name}\n")
      File.touch!(Path.join(cwd, name), old)
    end

    File.write!(Path.join(cwd, ".gitattributes"), "*.txt filter=logged\n")
    World.git!(cwd, ["config", "filter.logged.clean", "sh -c 'echo %f >> #{log}; cat'"])
    World.git!(cwd, ["add", ".gitattributes", "one.txt", "two.txt", "three.txt"])
    World.git!(cwd, ~w(commit -q -m filtered))
    File.write!(log, "")
    File.write!(Path.join(cwd, "two.txt"), "two changed\n")

    context
    |> Map.put(:filter_log, log)
    |> Map.put(:run_title, thread)
  end

  step "the filter ran only for the changed file", context do
    ran =
      context.filter_log
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.uniq()

    assert ran == ["two.txt"]
    context
  end

  step "the repository's metadata folder holds no leftover checkpoint files", context do
    common =
      String.trim(
        git(
          cwd(context, context.run_title),
          ~w(rev-parse --path-format=absolute --git-common-dir)
        )
      )

    leftovers =
      Enum.filter(File.ls!(common), &String.starts_with?(&1, "hal-c2-checkpoint-index-"))

    assert leftovers == []
    context
  end

  step "the worktree of {string} is a sparse checkout that is not folder-based",
       %{args: [thread]} = context do
    cwd = sparse_fixture(context, thread, "docs")
    World.git!(cwd, ["sparse-checkout", "set", "--no-cone", "/*", "!/docs/"])
    Map.put(context, :run_title, thread)
  end

  step "the checkpoint cannot reuse the worktree's index", context do
    World.git!(cwd(context, context.run_title), [
      "update-index",
      "--assume-unchanged",
      "README.md"
    ])

    context
  end

  step "the error says the checkpoint index cannot be rebuilt for a non-cone sparse checkout",
       context do
    assert {:error, reason} =
             Checkpoint.capture(cwd(context, context.run_title), "refs/hal-c2/test/non-cone")

    assert reason == "Cannot rebuild a checkpoint index for non-cone sparse checkout."
    context
  end

  step "the checkpoint of run {int} holds no files", %{args: [n]} = context do
    context = complete_through(context, "t1", 2)
    cwd = cwd(context, "t1")
    checkpoint = checkpoint(context, "t1", n)
    empty = Path.join(context.mc.home, "empty")
    File.write!(empty, "")
    tree = String.trim(git(cwd, ["hash-object", "-t", "tree", empty]))
    commit = String.trim(git(cwd, ["commit-tree", tree, "-m", "empty"]))
    World.git!(cwd, ["update-ref", checkpoint["ref"], commit])
    context
  end

  step "the user rewinds {string} to before run {int}", %{args: [thread, n]} = context do
    rewind(context, thread, n - 1)
  end

  step "the workspace folder still exists and is empty", context do
    assert {:ok, _} = context.reply
    cwd = cwd(context, context.run_title)
    assert File.dir?(cwd)
    # The worktree's own `.git` link file is git's, not the workspace's.
    assert File.ls!(cwd) -- [".git"] == []
    context
  end

  # --- diffs and file lists ------------------------------------------------------

  step "runs 1, 2 and 3 of {string} completed and the thread was rewound to run 1",
       %{args: [thread]} = context do
    context = context |> complete_through(thread, 3) |> rewind(thread, 1)
    assert {:ok, _} = context.reply
    context
  end

  step "a new run of {string} completed afterwards", %{args: [thread]} = context do
    complete_through(context, thread, 4)
  end

  step "the patch shows what the new run changed", context do
    patch = patch(context)
    assert patch =~ "+++ b/run-4.txt"
    refute patch =~ "run-2.txt"
    refute patch =~ "run-3.txt"
    context
  end

  step "the repository of {string} is configured to show diffs without path prefixes",
       %{args: [_project]} = context do
    World.git!(cwd(context, "t1"), ["config", "diff.noprefix", "true"])
    complete_through(context, "t1", 1)
  end

  step "every file in the patch is still named with its {string} and {string} prefixes",
       %{args: [from_prefix, to_prefix]} = context do
    assert {from_prefix, to_prefix} == {"a/", "b/"}
    patch = patch(context)

    # `/dev/null` names the empty side of an added or deleted file, not a file.
    headers =
      for line <- String.split(patch, "\n"),
          String.starts_with?(line, ["--- ", "+++ "]),
          not String.ends_with?(line, "/dev/null"),
          do: line

    assert headers != []
    assert Enum.all?(headers, &Regex.match?(~r/^(--- a\/|\+\+\+ b\/)/, &1)), inspect(headers)
    assert patch =~ "diff --git a/run-1.txt b/run-1.txt"
    context
  end

  step "a run of {string} completes after renaming {string} to {string}",
       %{args: [thread, old, new]} = context do
    File.write!(Path.join(cwd(context, thread), old), "one\ntwo\n")
    complete(context, thread, "rename #{old} #{new}")
  end

  step "a run of {string} completes after adding an image", %{args: [thread]} = context do
    complete(context, thread, "write-image image.png")
  end

  step "a run of {string} completes after adding an empty file", %{args: [thread]} = context do
    complete(context, thread, "write-empty empty.txt")
  end

  step "a run of {string} completes after editing a file whose name has spaces and non-Latin letters",
       %{args: [thread]} = context do
    name = "my файл.ts"
    File.write!(Path.join(cwd(context, thread), name), "before\n")

    context
    |> complete(thread, "write-named #{name}")
    |> Map.put(:exact_name, name)
  end

  step "a run of {string} completes after editing {string} and then {string}",
       %{args: [thread, first, second]} = context do
    for name <- [first, second],
        do: File.write!(Path.join(cwd(context, thread), name), "before\n")

    complete(context, thread, "write-all #{first} #{second}")
  end

  step "the checkpoint lists {string} and not {string}", %{args: [kept, gone]} = context do
    paths = Enum.map(last_checkpoint(context)["files"], & &1["path"])
    assert kept in paths
    refute gone in paths
    context
  end

  step "the checkpoint lists the image with no added or removed lines", context do
    assert [%{"path" => "image.png", "additions" => 0, "deletions" => 0}] =
             last_checkpoint(context)["files"]

    context
  end

  step "the checkpoint lists the file with no added or removed lines", context do
    assert [%{"path" => "empty.txt", "additions" => 0, "deletions" => 0}] =
             last_checkpoint(context)["files"]

    context
  end

  step "the checkpoint lists the file under its exact name", context do
    assert [%{"path" => path}] = last_checkpoint(context)["files"]
    assert path == context.exact_name
    context
  end

  step "the checkpoint lists {string} before {string}", %{args: [first, second]} = context do
    assert Enum.map(last_checkpoint(context)["files"], & &1["path"]) == [first, second]
    context
  end

  step "a run of {string} completes after writing a file of tens of megabytes",
       %{args: [thread]} = context do
    complete(context, thread, "fill big.txt", 60_000)
  end

  step "the checkpoint still lists that file with its line counts", context do
    checkpoint = last_checkpoint(context)
    assert checkpoint["status"] == "ready"

    assert Enum.any?(
             checkpoint["files"],
             &(&1["path"] == "big.txt" and &1["additions"] == 110_000 and &1["deletions"] == 0)
           )

    context
  end

  step "listing the files a run of {string} changed fails", %{args: [thread]} = context do
    dir = HalC2.Test.Mc.tmp_dir(context.mc, "numstat-git")
    script = Path.join(dir, "git")

    File.write!(script, """
    #!/bin/sh
    case "$*" in *--numstat*) echo "numstat unavailable" >&2; exit 1;; esac
    exec #{sh(System.find_executable("git"))} "$@"
    """)

    File.chmod!(script, 0o755)
    World.put_app_env(:git_command, script)
    Map.put(context, :run_title, thread)
  end

  step "the run completes", context do
    complete(context, context.run_title, "write changed.txt")
  end

  step "a ready checkpoint for that run exists with no files listed", context do
    checkpoint = last_checkpoint(context)
    assert checkpoint["status"] == "ready"
    assert checkpoint["files"] == []
    assert Checkpoint.exists?(cwd(context, context.run_title), checkpoint["ref"])
    context
  end

  step "thread {string} works in a subfolder of a repository, with no git folder of its own",
       %{args: [thread]} = context do
    sub = Path.join(World.project(context, "demo").root, "sub-#{thread}")
    File.mkdir_p!(sub)
    refute File.exists?(Path.join(sub, ".git"))
    assert Checkpoint.repo?(sub)

    context
    |> World.create_thread(thread, "demo", %{"worktreePath" => sub})
    |> Map.put(:run_title, thread)
  end

  step "a run of {string} completes after changing a file", %{args: [thread]} = context do
    complete(context, thread, "write changed.txt")
  end

  step "a client asks for the diff of turn {int} of {string}",
       %{args: [n, thread]} = context do
    diff(context, thread, n - 1, n)
  end

  step "a ready checkpoint for that run exists", context do
    checkpoint = last_checkpoint(context)
    assert checkpoint["status"] == "ready"
    cwd = cwd(context, context.run_title)
    assert Checkpoint.exists?(cwd, checkpoint["ref"])
    tree = git(cwd, ["ls-tree", "-r", "--name-only", checkpoint["ref"]])
    assert tree =~ "changed.txt"
    context
  end

  step "a run of {string} completed with a checkpoint", %{args: [thread]} = context do
    context = complete(context, thread, "write a.txt")
    checkpoint = last_checkpoint(context)
    assert %{"status" => "ready"} = checkpoint

    Map.merge(context, %{
      first_checkpoint: checkpoint,
      first_checkpoint_oid:
        String.trim(git(cwd(context, thread), ["rev-parse", checkpoint["ref"]]))
    })
  end

  step "the capture for that run is asked for again after a restart", context do
    thread = context.run_title
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    cwd = cwd(context, thread)
    # The workspace moves on, so a repeat capture would record something else.
    File.write!(Path.join(cwd, "a.txt"), "changed since\n")

    state = World.state(context, thread)
    run = context |> World.runs(thread) |> List.last()
    scope = state |> StreamState.list("checkpoint-scope") |> hd()

    ids = %{
      thread: World.thread_id(context, thread),
      run: run["id"],
      attempt: run["activeAttemptId"],
      root_node: run["rootNodeId"],
      provider_thread: run["providerThreadId"],
      driver: "codex",
      instance: run["providerInstanceId"]
    }

    turn = %{ids: ids, cwd: cwd, scope_id: scope["id"], run_ordinal: run["ordinal"]}

    assert :ok =
             HalC2.Orchestration.TurnWriter.finish(
               %{thread_id: World.thread_id(context, thread), turn: turn},
               "completed",
               nil
             )

    context
  end

  step "the run keeps the checkpoint it had", context do
    checkpoint = last_checkpoint(context)
    assert checkpoint == context.first_checkpoint

    assert String.trim(git(cwd(context, context.run_title), ["rev-parse", checkpoint["ref"]])) ==
             context.first_checkpoint_oid

    context
  end

  step "no second checkpoint item is added to the run", context do
    state = World.state(context, context.run_title)
    run = context |> World.runs(context.run_title) |> List.last()

    items =
      Enum.filter(
        StreamState.list(state, "turn-item"),
        &(&1["runId"] == run["id"] and &1["type"] == "checkpoint")
      )

    checkpoints =
      Enum.filter(StreamState.list(state, "checkpoint"), &(&1["runId"] == run["id"]))

    assert length(items) == 1
    assert length(checkpoints) == 1
    context
  end

  step "a run of {string} completed with a captured checkpoint", %{args: [thread]} = context do
    context = complete(context, thread, "write a.txt")
    checkpoint = last_checkpoint(context)
    assert %{"status" => "ready"} = checkpoint

    Map.merge(context, %{
      first_checkpoint: checkpoint,
      first_checkpoint_oid:
        String.trim(git(cwd(context, thread), ["rev-parse", checkpoint["ref"]]))
    })
  end

  step "the provider's own diff for that run arrives as a placeholder because no checkpoint was found",
       context do
    thread = context.run_title
    run = context |> World.runs(thread) |> List.last()

    {reply, context} =
      World.dispatch(context, %{
        "type" => "thread.turn.diff.complete",
        "threadId" => World.thread_id(context, thread),
        "turnId" => run["id"],
        "completedAt" => HalC2.Orchestration.Entities.now(),
        "checkpointRef" => "provider-diff:event-1",
        "status" => "missing",
        "files" => [],
        "checkpointTurnCount" => 2
      })

    Map.put(context, :reply, reply)
  end

  step "the command fails saying the turn already has a captured checkpoint", context do
    assert {:error, message, _} = context.reply
    assert message =~ "already has a captured checkpoint"
    context
  end

  # --- rollback safety -------------------------------------------------------------

  step "an archived thread {string} also points at the worktree of {string}",
       %{args: [other, thread]} = context do
    path = World.thread(context, thread)["worktreePath"]
    context = World.create_thread(context, other, "demo", %{"worktreePath" => path})

    {{:ok, _}, context} =
      World.dispatch(context, %{
        "type" => "thread.archive",
        "threadId" => World.thread_id(context, other)
      })

    World.await_thread(
      context,
      other,
      &(StreamState.get(&1, "thread")[World.thread_id(context, other)]["archivedAt"] != nil)
    )

    Map.put(context, :run_title, thread)
  end

  step "thread {string} points at the worktree of {string} through a symbolic link",
       %{args: [other, thread]} = context do
    target = World.thread(context, thread)["worktreePath"]
    link = Path.join(context.mc.home, "link-#{other}")
    File.ln_s!(target, link)

    context
    |> World.create_thread(other, "demo", %{"worktreePath" => link})
    |> Map.put(:run_title, thread)
  end

  step "thread {string} ran turns in the worktree of {string} before moving elsewhere",
       %{args: [other, thread]} = context do
    path = World.thread(context, thread)["worktreePath"]
    context = World.create_thread(context, other, "demo", %{"worktreePath" => path})
    context = complete(context, other, "write other.txt")
    {own, branch} = worktree(context, "demo", "#{other}-own")

    context
    |> World.patch_thread(other, %{"worktreePath" => own, "branch" => branch})
    |> Map.put(:run_title, thread)
  end

  step "the user rewinds {string} to run {int} and the thread's active provider changes before the rewind runs",
       %{args: [thread, n]} = context do
    dir = HalC2.Test.Mc.tmp_dir(context.mc, "rewind-gate")
    gate = Path.join(dir, "gate")
    {_, 0} = System.cmd("mkfifo", [gate])
    script = Path.join(dir, "git")

    File.write!(script, """
    #!/bin/sh
    case " $* " in *" restore "*) mkdir #{sh(dir <> "/held")} 2>/dev/null && read _ < #{sh(gate)};; esac
    exec #{sh(System.find_executable("git"))} "$@"
    """)

    File.chmod!(script, 0o755)
    World.put_app_env(:git_command, script)

    id = World.thread_id(context, thread)
    scope = Checkpoint.scope_id(id)

    command = %{
      "type" => "checkpoint.rollback",
      "threadId" => id,
      "scopeId" => scope,
      "checkpointId" => Checkpoint.checkpoint_id(scope, n)
    }

    task = Task.async(fn -> HalC2.Orchestration.dispatch(command) end)
    await_file(Path.join(dir, "held"))

    context =
      World.patch_thread(context, thread, %{
        "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "haiku"}
      })

    File.write!(gate, "go\n")
    reply = Task.await(task, 15_000)

    context
    |> Map.put(:reply, reply)
    |> Map.put(:run_title, thread)
  end

  step "the rewind fails saying the active provider changed before the rewind could run",
       context do
    assert {:error, message} = context.reply
    assert message =~ "Active provider changed before rollback"
    thread = context.run_title
    assert Enum.map(World.runs(context, thread), & &1["status"]) == ["completed", "completed"]
    assert File.exists?(Path.join(cwd(context, thread), "run-2.txt"))
    context
  end

  step "run {int} of {string} was stopped by the user after an assistant message",
       %{args: [n, thread]} = context do
    context = complete_through(context, thread, n - 1)
    context = World.send_turn(context, thread, "say and wait a partial answer")
    statuses = List.duplicate("completed", n - 1) ++ ["running"]
    World.await_runs(context, thread, statuses, 10_000)

    World.await_thread(context, thread, fn state ->
      Enum.any?(StreamState.list(state, "message"), &(&1["role"] == "assistant"))
    end)

    run = context |> World.runs(thread) |> List.last()

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, thread),
        "runId" => run["id"]
      })

    World.await_runs(
      context,
      thread,
      List.duplicate("completed", n - 1) ++ ["interrupted"],
      10_000
    )

    context
    |> Map.put(:stopped_run, run["id"])
    |> Map.put(:run_title, thread)
  end

  step "the user edits from that message", context do
    thread = context.run_title
    context = rewind(context, thread, 1)
    assert {:ok, _} = context.reply
    complete(context, thread, "write edited.txt")
  end

  step "the new turn starts from the checkpoint before that message", context do
    thread = context.run_title
    cwd = cwd(context, thread)
    refute File.exists?(Path.join(cwd, "partial.txt"))
    assert File.exists?(Path.join(cwd, "run-1.txt"))
    assert File.exists?(Path.join(cwd, "edited.txt"))
    assert [%{"beforeTurnId" => "native-turn-2"}] = World.codex_requests(context, "thread/revert")
    checkpoint = last_checkpoint(context)
    assert Enum.map(checkpoint["files"], & &1["path"]) == ["edited.txt"]
    context
  end

  step "the stopped run stays in the history", context do
    state = World.state(context, context.run_title)
    assert StreamState.get(state, "run")[context.stopped_run]
    assert Enum.any?(StreamState.list(state, "turn-item"), &(&1["runId"] == context.stopped_run))
    context
  end

  step "a Codex thread whose run 1 has no turn in the history the MC recorded for Codex",
       context do
    context = complete_through(context, "t1", 2)

    turn =
      context
      |> World.state("t1")
      |> StreamState.list("provider-turn")
      |> Enum.find(&(&1["ordinal"] == 1))

    assert turn

    put(context, "t1", "provider-turn", turn["id"], %{
      "providerThreadId" => "provider-thread:gone"
    })
  end

  step "the command fails saying the target turn was not found in the provider's turn history",
       context do
    assert {:error, message, _} = context.reply
    assert message =~ "target turn was not found in the provider's turn history"
    context
  end

  step "Codex is not asked to drop any turns", context do
    assert rewind_requests(context) == []
    context
  end

  # --- slow forge ------------------------------------------------------------------

  step "the project's Forgejo answers each pull request lookup after six seconds", context do
    root = World.project(context, "demo").root
    World.git!(root, ["remote", "add", "origin", "git@codeberg.org:acme/shop.git"])
    # Held on a gate the scenario releases once it has seen the checkpoint and
    # the next turn land: slower than six seconds, and not a race with them.
    gate = Path.join(context.mc.home, "forge-release")

    context
    |> World.fake_cli(["gh", "tea"])
    |> World.cli_rules([
      %{
        "cmd" => "tea",
        "args" => ["login list"],
        "stdout" => [
          %{
            "name" => "codeberg",
            "url" => "https://codeberg.org",
            "user" => "octocat",
            "default" => "true",
            "valid" => "true"
          }
        ]
      },
      %{
        "cmd" => "tea",
        "args" => ["api", "--login codeberg", "/api/v1/repos/acme/shop/pulls?state=all"],
        "stderr" => "HTTP/2.0 200 OK\n",
        "run" => "while [ ! -f #{sh(gate)} ]; do sleep 0.05; done",
        "stdout" => []
      }
    ])
    |> Map.merge(%{forge_root: root, forge_gate: gate})
  end

  step "twelve pull request lookups are waiting on it", context do
    root = context.forge_root

    tasks =
      for _ <- 1..12,
          do: Task.async(fn -> HalC2.Vcs.branch_pull_request(root, "t1") end)

    await_cli_calls(context, "repos/acme/shop/pulls", 12)
    Map.put(context, :forge_tasks, tasks)
  end

  step "a run of {string} completes and the user sends the next message",
       %{args: [thread]} = context do
    context = complete(context, thread, "write forge.txt")
    complete(context, thread, "write next.txt")
  end

  # The forge only answers once the gate opens, and the scenario opens it
  # last: a checkpoint (or turn) that is done before then never waited on an
  # answer. (A lookup task may already have given up on its own — the MC
  # stops waiting on a forge after ten seconds — which is also not waiting.)
  step "the run's checkpoint is captured without waiting on the forge", context do
    checkpoint = checkpoint(context, context.run_title, 1)
    assert checkpoint["status"] == "ready"
    assert Checkpoint.exists?(cwd(context, context.run_title), checkpoint["ref"])
    refute File.exists?(context.forge_gate)
    context
  end

  step "the next turn starts without waiting on the pull request status of {string}",
       %{args: [thread]} = context do
    assert [%{"ordinal" => 1}, %{"ordinal" => 2, "status" => "completed"}] =
             World.runs(context, thread) |> Enum.sort_by(& &1["ordinal"]) |> Enum.take(-2)

    refute File.exists?(context.forge_gate)

    # Released, the lookups do finish, with no pull request for the branch.
    File.write!(context.forge_gate, "")
    assert Task.await_many(context.forge_tasks, 15_000) == List.duplicate(nil, 12)
    context
  end

  # --- a status read after a saved checkpoint (upstream #20195) ------------------------

  step "a run's checkpoint has been saved", context do
    context = fake_git(context)
    context = complete(context, "t1", "write saved.txt")
    checkpoint = checkpoint(context, "t1", 1)
    assert checkpoint["status"] == "ready"
    Map.put(context, :saved_checkpoint, checkpoint)
  end

  # `git status` waits while the hold is in place, so the read runs past its limit.
  step "reading the project's status afterwards times out", context do
    File.write!(Path.join(context.fake_git, "hold-status"), "")
    World.put_app_env(:vcs_status_limits, timeout: 300)
    cwd = cwd(context, "t1")
    assert {:error, reason} = HalC2.Vcs.read_status(cwd)
    assert reason =~ "timed out"
    context
  end

  step "the checkpoint stays saved and is not captured again", context do
    saved = context.saved_checkpoint
    assert checkpoint(context, "t1", 1) == saved
    cwd = cwd(context, "t1")
    assert Checkpoint.exists?(cwd, saved["ref"])
    assert [_] = Enum.filter(git_calls(context), &(&1 =~ "update-ref #{saved["ref"]} "))
    context
  end

  # Another status read is still held while the next turn starts and ends.
  step "the user's next message starts its turn at once", context do
    World.put_app_env(:vcs_status_limits, [])
    cwd = cwd(context, "t1")
    held = Task.async(fn -> HalC2.Vcs.read_status(cwd) end)
    context = complete(context, "t1", "write next.txt")
    assert Enum.map(World.runs(context, "t1"), & &1["status"]) == ["completed", "completed"]
    assert Task.yield(held, 0) == nil
    File.rm!(Path.join(context.fake_git, "hold-status"))
    assert {:ok, _} = Task.await(held, 15_000)
    context
  end

  # --- a held lock in another language (upstream #32252) ------------------------------

  # Git as one following a Chinese system language answers: gettext prints its
  # messages in Chinese unless `LANGUAGE=C`. (The MC's own locale is left as it is,
  # so the hooks below see the user's.)
  step "the MC runs without a language set and Git would answer in Chinese", context do
    context = fake_git(context)
    File.write!(Path.join(context.fake_git, "chinese"), "")

    hooks =
      Path.join(String.trim(git(cwd(context, "t1"), ~w(rev-parse --git-common-dir))), "hooks")

    hooks = Path.expand(hooks, cwd(context, "t1"))
    File.mkdir_p!(hooks)
    hook = Path.join(hooks, "reference-transaction")

    File.write!(hook, """
    #!/bin/sh
    cat >/dev/null
    env | grep -E '^(LANG|LC_[A-Z]+)=' | sort > #{sh(context.fake_git)}'/hook-env.'$$
    """)

    File.chmod!(hook, 0o755)
    context
  end

  # The other process lets go of its lock right after the capture is first refused
  # (`fake_git/1`).
  step "another git process briefly holds a lock the checkpoint capture of {string} needs",
       %{args: [thread]} = context do
    cwd = cwd(context, thread)
    common = Path.expand(String.trim(git(cwd, ~w(rev-parse --git-common-dir))), cwd)
    ref = Checkpoint.ref(Checkpoint.scope_id(World.thread_id(context, thread)), 1)
    lock = Path.join(common, ref <> ".lock")
    File.mkdir_p!(Path.dirname(lock))
    File.write!(lock, "")
    File.write!(Path.join(context.fake_git, "held-lock"), lock)
    Map.merge(context, %{held_lock: lock, run_title: thread})
  end

  step "the checkpoint capture is retried once the lock is free and is captured", context do
    thread = context.run_title
    checkpoint = checkpoint(context, thread, 1)
    assert checkpoint["status"] == "ready"
    refute File.exists?(context.held_lock)
    assert Checkpoint.exists?(cwd(context, thread), checkpoint["ref"])
    # Refused once, in English, then captured.
    assert [_, _] = Enum.filter(git_calls(context), &(&1 =~ "update-ref #{checkpoint["ref"]} "))
    context
  end

  step "git hooks the capture runs still see the user's own locale", context do
    own =
      System.get_env()
      |> Enum.filter(fn {name, _} -> name == "LANG" or String.starts_with?(name, "LC_") end)
      |> Enum.map(fn {name, value} -> "#{name}=#{value}" end)
      |> Enum.sort()

    seen = Path.wildcard(Path.join(context.fake_git, "hook-env.*"))
    assert seen != []

    for file <- seen,
        do: assert(String.split(File.read!(file), "\n", trim: true) == own)

    context
  end

  # --- a stopped run's late capture (upstream #30830) -----------------------------------

  # The stop waits at the provider until `the stopped run's checkpoint is captured`.
  step "the user stopped a run of {string}", %{args: [thread]} = context do
    hold = Path.join(context.mc.home, "hold-interrupt")
    File.write!(hold, "")
    World.put_env("FAKE_CODEX_HOLD_INTERRUPT", hold)
    context = World.send_turn(context, thread, "say and wait a partial answer")

    # Stopped once Codex has the turn: it has said its partial answer.
    World.await_state(context, thread, fn state ->
      Enum.any?(StreamState.list(state, "message"), &(&1["text"] == "a partial answer"))
    end)

    run = context |> World.runs(thread) |> List.last()
    World.put_app_env(:codex_interrupt_timeout_ms, 60_000)

    # The stop waits on Codex, which holds it: it is under way once it is recorded.
    stop =
      Task.async(fn ->
        HalC2.Orchestration.dispatch(%{
          "type" => "run.interrupt",
          "threadId" => World.thread_id(context, thread),
          "runId" => run["id"]
        })
      end)

    World.await_state(context, thread, fn state ->
      StreamState.get(state, "turn-item")["turn-item:run:#{run["id"]}:signal:interrupt-request"] !=
        nil
    end)

    context
    |> Map.merge(%{stopped_run: run, interrupt_hold: hold, run_title: thread, stop: stop})
  end

  step "the user sent {string} before the stopped run's checkpoint was captured",
       %{args: [text]} = context do
    thread = context.run_title
    context = World.send_turn(context, thread, text)
    assert checkpoint(context, thread, 1) == nil

    assert StreamState.get(World.state(context, thread), "run")[context.stopped_run["id"]][
             "status"
           ] == "running"

    context
  end

  step "the stopped run's checkpoint is captured", context do
    File.rm!(context.interrupt_hold)
    assert {:ok, _} = Task.await(context.stop, 60_000)
    World.await_runs(context, context.run_title, ["interrupted", "completed"], 10_000)
    context
  end

  step "its baselines name the stopped run and the time it was asked for", context do
    stopped = checkpoint(context, context.run_title, 1)
    assert stopped["runId"] == context.stopped_run["id"]
    assert stopped["status"] == "ready"
    baseline = checkpoint(context, context.run_title, 0)
    assert baseline["status"] == "ready"
    assert baseline["runId"] == nil
    assert baseline["nodeId"] == context.stopped_run["rootNodeId"]
    assert baseline["capturedAt"] == stopped["capturedAt"]
    context
  end

  step "the run {string} started keeps its own baselines", %{args: [_text]} = context do
    thread = context.run_title
    [_, next] = World.runs(context, thread)
    own = checkpoint(context, thread, 2)
    assert own["runId"] == next["id"]
    assert own["nodeId"] == next["rootNodeId"]
    assert own["parentCheckpointId"] == checkpoint(context, thread, 1)["id"]
    # What the stopped run recorded is not taken over by the next.
    assert checkpoint(context, thread, 1)["nodeId"] == context.stopped_run["rootNodeId"]
    assert checkpoint(context, thread, 0)["nodeId"] == context.stopped_run["rootNodeId"]
    context
  end

  # --- the turn after a stopped turn (upstream #17150) ---------------------------------

  step "run {int} of {string} was stopped and run {int} of {string} completed",
       %{args: [stopped, thread, n, thread]} = context do
    context = complete_through(context, thread, stopped - 1)
    context = World.send_turn(context, thread, "say and wait a partial answer")

    World.await_runs(
      context,
      thread,
      List.duplicate("completed", stopped - 1) ++ ["running"],
      10_000
    )

    run = context |> World.runs(thread) |> List.last()

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, thread),
        "runId" => run["id"]
      })

    World.await_runs(
      context,
      thread,
      List.duplicate("completed", stopped - 1) ++ ["interrupted"],
      10_000
    )

    assert File.exists?(Path.join(cwd(context, thread), "partial.txt"))
    complete(context, thread, "write run-#{n}.txt")
  end

  # A failed run is no turn either: what it wrote stays out of the next turn's diff.
  step "run {int} of {string} failed after writing a file and run {int} of {string} completed",
       %{args: [failed, thread, n, thread]} = context do
    context = complete_through(context, thread, failed - 1)

    assert %{"status" => "failed"} =
             World.finish_turn(context, thread, "write partial.txt then fail", 10_000)

    assert File.exists?(Path.join(cwd(context, thread), "partial.txt"))
    context |> complete(thread, "write run-#{n}.txt") |> Map.put(:failed_ordinal, failed)
  end

  step "the failed run keeps what it wrote in a checkpoint of its own", context do
    failed = Enum.at(World.runs(context, context.run_title), context.failed_ordinal - 1)
    own = checkpoint(context, context.run_title, context.failed_ordinal)
    assert own["runId"] == failed["id"]
    assert own["status"] == "ready"
    assert own["files"] |> Enum.map(& &1["path"]) == ["partial.txt"]
    context
  end

  step "the patch shows only what run {int} changed", %{args: [n]} = context do
    patch = patch(context)
    assert patch =~ "+++ b/run-#{n}.txt"
    refute patch =~ "partial.txt"
    refute patch =~ "run-#{n - 2}.txt"
    context
  end

  # --- flagged entries (25,000 files) ----------------------------------------------

  step ~r/^the worktree of "(?<thread>[^"]+)" has 25,000 tracked files, one of them marked (?<flag>skip-worktree|assume-unchanged)$/,
       %{args: [thread, flag]} = context do
    cwd = cwd(context, thread)
    old = System.system_time(:second) - 120

    for d <- 0..249 do
      dir = Path.join(cwd, "many/d#{d}")
      File.mkdir_p!(dir)

      for f <- 0..99 do
        path = Path.join(dir, "f#{f}.txt")
        File.write!(path, "file #{d}/#{f}\n")
        File.touch!(path, old)
      end
    end

    World.git!(cwd, ["add", "many"])
    World.git!(cwd, ~w(commit -q -m many))
    assert length(String.split(git(cwd, ~w(ls-files)), "\n", trim: true)) >= 25_000

    # The no-flag time, after a warm capture of the same tree.
    :ok = Checkpoint.capture(cwd, "refs/hal-c2/test/many-warm")

    {baseline_us, :ok} =
      :timer.tc(fn -> Checkpoint.capture(cwd, "refs/hal-c2/test/many-base") end)

    target = "many/d0/f0.txt"
    World.git!(cwd, ["update-index", "--#{flag}", target])

    context
    |> Map.merge(%{many_baseline_ms: div(baseline_us, 1_000), many_target: target})
    |> Map.put(:run_title, thread)
  end

  step "the user edited that file without changing its size", context do
    path = Path.join(cwd(context, context.run_title), context.many_target)
    before = File.read!(path)
    edited = String.replace(before, "file", "EDIT")
    assert byte_size(edited) == byte_size(before)
    File.write!(path, edited)
    Map.put(context, :many_edited, edited)
  end

  step "the checkpoint is captured in about the time of a worktree with no such entry",
       context do
    checkpoint = last_checkpoint(context)
    assert checkpoint["status"] == "ready"
    cwd = cwd(context, context.run_title)

    {flagged_us, :ok} =
      :timer.tc(fn -> Checkpoint.capture(cwd, "refs/hal-c2/test/many-flagged") end)

    flagged_ms = div(flagged_us, 1_000)

    assert flagged_ms <= context.many_baseline_ms * 2 + 3_000,
           "capture with a flagged entry took #{flagged_ms} ms against a " <>
             "#{context.many_baseline_ms} ms baseline"

    context
  end

  step "the checkpoint holds the edited content of that file", context do
    checkpoint = last_checkpoint(context)

    assert git(cwd(context, context.run_title), [
             "show",
             "#{checkpoint["ref"]}:#{context.many_target}"
           ]) == context.many_edited

    context
  end

  # --- split index -----------------------------------------------------------------

  step "a repository that keeps its git index split, with shared index files that expire",
       context do
    cwd = cwd(context, "t1")
    World.git!(cwd, ~w(config core.splitIndex true))
    World.git!(cwd, ~w(config splitIndex.sharedIndexExpire now))
    World.git!(cwd, ~w(update-index --split-index))
    git_dir = String.trim(git(cwd, ["rev-parse", "--absolute-git-dir"]))
    shared = Path.wildcard(Path.join(git_dir, "sharedindex.*"))
    assert shared != []
    Map.put(context, :shared_index, shared)
  end

  step "a checkpoint is captured", context do
    complete(context, "t1", "write split.txt")
  end

  step "the shared index the repository uses is still there", context do
    assert last_checkpoint(context)["status"] == "ready"

    for file <- context.shared_index,
        do: assert(File.exists?(file), "#{file} is gone after the capture")

    context
  end

  step "git commands in the repository keep working", context do
    cwd = cwd(context, "t1")
    assert git(cwd, ~w(status --porcelain)) =~ "split.txt"
    assert git(cwd, ~w(ls-files)) =~ "README.md"
    context
  end

  # --- safecrlf --------------------------------------------------------------------

  step "the user's git has {string} set to true and converts line endings to CRLF",
       %{args: [key]} = context do
    assert key == "core.safecrlf"
    cwd = cwd(context, "t1")
    World.git!(cwd, ["config", key, "true"])
    World.git!(cwd, ~w(config core.autocrlf true))
    Map.put(context, :run_title, "t1")
  end

  step "run {int} of {string} wrote a file with only LF line endings",
       %{args: [n, thread]} = context do
    context = complete_through(context, thread, n - 1)
    File.write!(Path.join(cwd(context, thread), "lf.txt"), "only\nlf\n")
    Map.put(context, :run_title, thread)
  end

  step "run {int} completes", %{args: [n]} = context do
    complete(context, context.run_title, "write run-#{n}.txt")
  end

  step "run {int} has a checkpoint with its diff", %{args: [n]} = context do
    checkpoint = checkpoint(context, context.run_title, n)
    assert checkpoint["status"] == "ready"
    assert Enum.any?(checkpoint["files"], &(&1["path"] == "lf.txt"))
    context
  end

  step "the user's own git settings and index are unchanged", context do
    cwd = cwd(context, context.run_title)
    assert git(cwd, ~w(config core.safecrlf)) == "true\n"
    assert git(cwd, ~w(config core.autocrlf)) == "true\n"
    assert git(cwd, ~w(diff --cached --name-only)) == ""
    context
  end

  # --- restore in a repository with no commits --------------------------------------

  step "the worktree of {string} is a repository with no commits yet and the untracked file {string}",
       %{args: [thread, file]} = context do
    fresh = Path.join(context.mc.home, "fresh-#{thread}")
    File.mkdir_p!(fresh)
    World.git!(fresh, ~w(init -q -b main))
    File.write!(Path.join(fresh, file), "v1\n")

    context
    |> World.patch_thread(thread, %{"worktreePath" => fresh, "branch" => "main"})
    |> Map.put(:run_title, thread)
  end

  step "run {int} of {string} changed {string}", %{args: [n, thread, file]} = context do
    context = complete_through(context, thread, n - 1)
    File.write!(Path.join(cwd(context, thread), file), "v2\n")
    complete(context, thread, "write run-#{n}.txt")
  end

  step "{string} is untracked again, as it was before run {int}",
       %{args: [file, _n]} = context do
    assert {:ok, _} = context.reply
    cwd = cwd(context, context.run_title)
    assert File.read!(Path.join(cwd, file)) == "v1\n"
    assert git(cwd, ~w(status --porcelain -- file.txt)) == "?? #{file}\n"
    context
  end

  # --- restoring what a .gitignore hid ----------------------------------------------

  step "run {int} of {string} created {string} ignoring {string} and {string}",
       %{args: [n, thread, ignore_file, first, second]} = context do
    context = complete_through(context, thread, n - 1)
    path = Path.join(cwd(context, thread), ignore_file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#{first}\n#{second}\n")
    Map.put(context, :run_title, thread)
  end

  step "run {int} then created {string} and {string}",
       %{args: [n, first, second]} = context do
    thread = context.run_title
    cwd = cwd(context, thread)

    for file <- [first, second] do
      path = Path.join(cwd, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "hidden\n")
    end

    complete(context, thread, "write run-#{n}.txt")
  end

  step "the user rewinds {string} to run {int} and restores files",
       %{args: [thread, n]} = context do
    context |> ensure_later_runs(thread, n) |> rewind(thread, n, %{"restoreFiles" => true})
  end

  step "{string}, {string} and {string} are gone", %{args: files} = context do
    assert {:ok, _} = context.reply
    cwd = cwd(context, context.run_title)
    for file <- files, do: refute(File.exists?(Path.join(cwd, file)), "#{file} is still there")
    context
  end

  step "the next checkpoint of {string} holds none of them", %{args: [thread]} = context do
    context = complete(context, thread, "write after.txt")
    checkpoint = last_checkpoint(context)
    tree = git(cwd(context, thread), ["ls-tree", "-r", "--name-only", checkpoint["ref"]])
    refute tree =~ "web/.gitignore"
    refute tree =~ "node_modules"
    refute tree =~ ".env"
    context
  end

  step "run {int} of {string} created a chain of more than four nested .gitignore files, each hiding the next",
       %{args: [n, thread]} = context do
    context = complete_through(context, thread, n - 1)
    cwd = cwd(context, thread)
    levels = ~w(l1 l1/l2 l1/l2/l3 l1/l2/l3/l4 l1/l2/l3/l4/l5)

    for {level, next} <- Enum.zip(levels, tl(levels) ++ ["leaf"]) do
      File.mkdir_p!(Path.join(cwd, level))
      File.write!(Path.join(cwd, "#{level}/.gitignore"), "#{Path.basename(next)}/\n")
    end

    File.write!(Path.join(cwd, "l1/l2/l3/l4/l5/leaf.txt"), "leaf\n")
    complete(context, thread, "write run-#{n}.txt")
  end

  step "the restore fails with the clean error rather than reporting success", context do
    assert {:error, message, _} = context.reply
    assert message =~ "git clean could not remove"
    context
  end

  # --- ignored workspace folders -----------------------------------------------------

  # --- what checkpoints leave out ------------------------------------------------------

  step "the worktree of {string} holds the build cache {string}, the untracked file {string} over 50 MB and the tracked file {string} over 50 MB",
       %{args: [thread, cache, large, tracked]} = context do
    cwd = cwd(context, thread)
    over_bound(cwd, tracked)
    World.git!(cwd, ["add", tracked])
    World.git!(cwd, ~w(commit -q -m assets))
    build_cache(cwd, cache, "built\n")
    over_bound(cwd, large)
    context
  end

  step "the checkpoint holds {string} and {string} and nothing of {string} or {string}",
       %{args: [changed, tracked, cache, large]} = context do
    checkpoint = last_checkpoint(context)
    assert checkpoint["status"] == "ready"
    cwd = cwd(context, context.run_title)
    held = cwd |> git(["ls-tree", "-r", "--name-only", checkpoint["ref"]]) |> String.split("\n")
    assert changed in held
    assert tracked in held
    refute large in held
    refute Enum.any?(held, &String.starts_with?(&1, cache <> "/"))
    assert Enum.map(checkpoint["files"], & &1["path"]) == [changed]
    context
  end

  step "the checkpoint says it left out the build cache {string} and the large file {string}",
       %{args: [cache, large]} = context do
    checkpoint = last_checkpoint(context)

    told = [
      %{"path" => large, "reason" => "large"},
      %{"path" => cache, "reason" => "cache"}
    ]

    assert %{"leftOut" => ^told, "leftOutTotal" => 2} = checkpoint

    # The timeline's checkpoint item says it too.
    assert [%{"leftOut" => ^told, "leftOutTotal" => 2}] =
             for(
               item <- StreamState.list(World.state(context, context.run_title), "turn-item"),
               item["type"] == "checkpoint" and item["checkpointId"] == checkpoint["id"],
               do: item
             )

    context
  end

  step "run {int} of {string} completed beside the build cache {string} and the untracked file {string} over 50 MB",
       %{args: [n, thread, cache, large]} = context do
    cwd = cwd(context, thread)
    build_cache(cwd, cache, "built\n")
    over_bound(cwd, large)
    complete_through(context, thread, n)
  end

  step "run {int} of {string} created {string}, rebuilt {string} and left {string} over 50 MB and the build cache {string}",
       %{args: [n, thread, file, cache, large, other]} = context do
    context = complete_through(context, thread, n - 1)
    cwd = cwd(context, thread)
    # Written between the runs, so run `n`'s checkpoint is the first to see it.
    build_cache(cwd, cache, "built again\n")
    build_cache(cwd, other, "built\n")
    over_bound(cwd, large)

    context
    |> complete(thread, "write #{file}")
    |> Map.put(:beside_checkpoints, sizes_and_sums(cwd))
  end

  step "{string}, {string}, {string} and {string} are as they were before the rewind",
       %{args: paths} = context do
    assert {:ok, _} = context.reply
    now = sizes_and_sums(cwd(context, context.run_title))

    for path <- paths do
      of = fn files -> Map.filter(files, fn {file, _} -> hd(Path.split(file)) == path end) end
      before = of.(context.beside_checkpoints)
      assert before != %{}
      assert of.(now) == before
    end

    Map.put(context, :left_paths, paths)
  end

  step "the thread names them as not kept in the checkpoint", context do
    items = StreamState.list(World.state(context, context.run_title), "turn-item")

    assert [%{"message" => message} = notice] =
             Enum.filter(items, &(&1["title"] == "Not kept in this checkpoint"))

    assert notice["type"] == "system_notice"
    refute notice["level"]
    for path <- context.left_paths, do: assert(message =~ ~r/[ ]#{Regex.escape(path)}[ \/]/)
    context
  end

  step "thread {string} works in a subfolder that its repository ignores, with no tracked files",
       %{args: [thread]} = context do
    ignored_thread(context, thread, false)
  end

  step "thread {string} works in an ignored subfolder that holds tracked files",
       %{args: [thread]} = context do
    ignored_thread(context, thread, true)
  end

  defp ignored_thread(context, thread, tracked?) do
    root = World.project(context, "demo").root
    name = "ignored-#{thread}"
    sub = Path.join(root, name)
    File.mkdir_p!(sub)
    File.write!(Path.join(root, ".gitignore"), "#{name}/\n", [:append])
    World.git!(root, ["add", ".gitignore"])
    World.git!(root, ~w(commit -q -m ignore-sub))

    if tracked? do
      File.write!(Path.join(sub, "tracked.txt"), "v1\n")
      World.git!(root, ["add", "-f", "#{name}/tracked.txt"])
      World.git!(root, ~w(commit -q -m tracked-in-ignored))
    end

    context
    |> World.create_thread(thread, "demo", %{"worktreePath" => sub})
    |> Map.merge(%{run_title: thread, ignored_name: name})
  end

  step "the run's checkpoint is missing, not an error", context do
    assert %{"status" => "missing"} = last_checkpoint(context)
    context
  end

  step "a run of {string} completes after changing a tracked file", %{args: [thread]} = context do
    File.write!(Path.join(cwd(context, thread), "ignored.txt"), "ignored\n")
    complete(context, thread, "write tracked.txt")
  end

  step "a ready checkpoint holds that change", context do
    checkpoint = last_checkpoint(context)
    assert checkpoint["status"] == "ready"

    assert git(cwd(context, context.run_title), [
             "show",
             "#{checkpoint["ref"]}:#{context.ignored_name}/tracked.txt"
           ]) == "write tracked.txt\n"

    context
  end

  step "new files the repository ignores are left out", context do
    checkpoint = last_checkpoint(context)

    tree =
      git(cwd(context, context.run_title), ["ls-tree", "-r", "--name-only", checkpoint["ref"]])

    refute tree =~ "ignored.txt"
    context
  end

  # --- empty checkpoint in a subfolder ------------------------------------------------

  step "{string} is rooted at the folder {string} inside a git repository",
       %{args: [project, folder]} = context do
    root = World.project(context, project).root
    sub = Path.join(root, folder)
    File.mkdir_p!(sub)

    context
    |> World.patch_thread("t1", %{"worktreePath" => sub, "branch" => nil})
    |> Map.merge(%{run_title: "t1", subfolder: folder, folder_base: root})
  end

  step "the rewind succeeds", context do
    assert {:ok, _} = context.reply
    context
  end

  # --- plain flush --------------------------------------------------------------------

  step "the worktree of {string} is on a macOS network mount that refuses Git's full flush",
       %{args: [thread]} = context do
    dir = HalC2.Test.Mc.tmp_dir(context.mc, "fsync-git")
    script = Path.join(dir, "git")

    File.write!(script, """
    #!/bin/sh
    case "$*" in *fsyncMethod=fsync*) echo "fatal: fsync failed: Operation not supported" >&2; exit 1;; esac
    exec #{sh(System.find_executable("git"))} "$@"
    """)

    File.chmod!(script, 0o755)
    World.put_app_env(:git_command, script)
    Map.put(context, :run_title, thread)
  end

  step "the checkpoint is captured with a plain flush instead", context do
    checkpoint = last_checkpoint(context)
    assert checkpoint["status"] == "ready"
    assert Checkpoint.exists?(cwd(context, context.run_title), checkpoint["ref"])
    context
  end

  step "a capture that fails for another reason is still marked as an error", context do
    cwd = cwd(context, context.run_title)
    common = String.trim(git(cwd, ~w(rev-parse --path-format=absolute --git-common-dir)))
    # A file where the ref needs a directory: update-ref cannot succeed.
    File.write!(Path.join(common, "refs/hal-c2-blocked"), "")
    assert {:error, _} = Checkpoint.capture(cwd, "refs/hal-c2-blocked/x")
    context
  end

  # --- long paths ---------------------------------------------------------------------

  step "the MC runs on Windows and git's long paths setting is off", context do
    # The capture turns long paths on for itself; on this machine the setting
    # is only recorded off and the long path is exercised as far as it goes.
    World.git!(cwd(context, "t1"), ~w(config core.longpaths false))
    context
  end

  step "the worktree of {string} holds a file whose path is longer than 260 characters",
       %{args: [thread]} = context do
    long =
      Enum.map_join(1..10, "/", fn i -> "directory-number-#{i}-with-a-long-name" end) <>
        "/a-file-with-a-rather-long-name.txt"

    assert String.length(long) > 260
    path = Path.join(cwd(context, thread), long)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "long\n")

    context
    |> Map.merge(%{long_path: long, run_title: thread})
  end

  step "the checkpoint holds that file", context do
    checkpoint = last_checkpoint(context)
    assert checkpoint["status"] == "ready"

    tree =
      git(cwd(context, context.run_title), ["ls-tree", "-r", "--name-only", checkpoint["ref"]])

    assert tree =~ context.long_path
    context
  end

  step "rewinding {string} to that checkpoint restores it", %{args: [thread]} = context do
    path = Path.join(cwd(context, thread), context.long_path)
    File.write!(path, "changed\n")
    context = rewind(context, thread, 1)
    assert {:ok, _} = context.reply
    assert File.read!(path) == "long\n"
    context
  end

  # --- a repository in the way of a file ---------------------------------------------------

  step "a git repository in the worktree of {string} stands where the checkpoint of run 1 has a file",
       %{args: [thread]} = context do
    cwd = cwd(context, thread)
    File.rm!(Path.join(cwd, "run-1.txt"))
    nest = Path.join(cwd, "run-1.txt/nest")
    File.mkdir_p!(nest)
    World.git!(nest, ~w(init -q -b main))
    File.write!(Path.join(nest, "own.txt"), "the user's work\n")
    World.git!(nest, ~w(add own.txt))
    World.git!(nest, ~w(-c user.name=t -c user.email=t@t commit -q -m own))

    context
    |> Map.put(:nest_head, {nest, git(nest, ["rev-parse", "HEAD"])})
    |> as_before(thread)
  end

  step "the rewind is refused, naming the repository's folder and saying to move it out of the workspace",
       context do
    {nest, head} = context.nest_head
    assert File.dir?(nest), "the repository is gone"
    assert git(nest, ["rev-parse", "HEAD"]) == head
    assert {:error, message, _} = context.reply
    assert message =~ "delete the git repository in run-1.txt/nest, "
    assert message =~ "Move run-1.txt/nest out of the workspace and try again"
    context
  end

  step "says that the conversation can be rewound without restoring files", context do
    assert {:error, message, _} = context.reply
    assert message =~ "or rewind the conversation without restoring files"
    context
  end

  step "a bare git repository was made in the worktree of {string} after run 2",
       %{args: [thread]} = context do
    cwd = cwd(context, thread)
    World.git!(cwd, ~w(clone -q --bare . store.git))
    Map.put(context, :bare, files(Path.join(cwd, "store.git")))
  end

  step "the bare repository is as it was", context do
    assert files(Path.join(cwd(context, context.run_title), "store.git")) == context.bare
    context
  end

  # --- files that cannot be saved first ---------------------------------------------------

  # More untracked repositories with no commit than a capture looks through, so git
  # refuses to stage the worktree, for root too.
  step "the user has uncommitted work in the worktree of {string} that git cannot save",
       %{args: [thread]} = context do
    cwd = cwd(context, thread)
    File.write!(Path.join(cwd, "run-1.txt"), "the user's edit\n")
    File.write!(Path.join(cwd, "notes.txt"), "the user's notes\n")

    for i <- 1..65 do
      nested = Path.join(cwd, "nested-#{i}")
      for dir <- ~w(objects refs), do: File.mkdir_p!(Path.join([nested, ".git", dir]))
      File.write!(Path.join(nested, ".git/HEAD"), "ref: refs/heads/main\n")
      File.write!(Path.join(nested, "lib.txt"), "lib\n")
    end

    as_before(context, thread)
  end

  # What the rewind has to leave as it is.
  defp as_before(context, thread) do
    cwd = cwd(context, thread)

    Map.put(context, :unsaveable, %{
      files: files(cwd),
      refs: git(cwd, ["for-each-ref"]),
      state: World.state(context, thread)
    })
  end

  step "the rewind is refused, saying the files could not be saved first and git's reason",
       context do
    assert {:error, message, _} = context.reply
    assert message =~ "The files were not restored: your current files could not be saved first"
    assert message =~ "Nothing was changed."
    assert message =~ "does not have a commit checked out"
    context
  end

  step "the files, the thread and git's refs are as they were before the rewind", context do
    cwd = cwd(context, context.run_title)
    assert files(cwd) == context.unsaveable.files
    assert git(cwd, ["for-each-ref"]) == context.unsaveable.refs
    assert World.state(context, context.run_title) == context.unsaveable.state
    assert rewind_requests(context) == []
    context
  end

  step "the user's uncommitted work is untouched", context do
    assert files(cwd(context, context.run_title)) == context.unsaveable.files
    context
  end

  # --- a rewind whose last step fails ------------------------------------------------------

  step "the user has uncommitted work in the worktree of {string}",
       %{args: [thread]} = context do
    File.write!(Path.join(cwd(context, thread), "notes.txt"), "the user's notes\n")
    context
  end

  step "the MC cannot store changes to {string}", %{args: [thread]} = context do
    World.put_app_env(:effect_retry_ms, 1)
    refuse_changes(context, thread)
  end

  step "the rewind ends with an error saying what was rewound and how to get the uncommitted work back",
       context do
    assert {:error, message, _} = context.reply
    assert message =~ "Your files and the agent's conversation were rewound"
    assert message =~ "could not be recorded: the disk is full"
    assert message =~ "with your next message here, or when HAL-C2 restarts"
    refute File.exists?(Path.join(cwd(context, context.run_title), "run-2.txt"))
    assert_work_saved(context, message)
  end

  step "the thread still shows run {int}", %{args: [n]} = context do
    assert runs_by_ordinal(World.state(context, context.run_title))[n]["status"] == "completed"
    context
  end

  step "storage takes changes to {string} again and the user sends {string}",
       %{args: [thread, text]} = context do
    HalC2.Test.Machines.refuse_changes(nil)
    Map.put(context, :next_run, World.finish_turn(context, thread, text))
  end

  step "run {int} is hidden and {string} continues after run {int}",
       %{args: [hidden, text, last]} = context do
    assert %{"status" => "completed", "ordinal" => ordinal} = context.next_run
    assert ordinal == hidden + 1
    runs = runs_by_ordinal(World.state(context, context.run_title))
    assert runs[hidden]["status"] == "rolled_back"
    assert runs[last]["status"] == "completed"
    # The conversation the rewind cut before the first hidden run's turn.
    start = List.last(World.codex_requests(context, "turn/start"))
    assert start["threadId"] == "native-thread-1-before-native-turn-#{hidden}"
    assert Enum.map_join(start["input"], "\n", &(&1["text"] || "")) == text
    context
  end

  step "the agent was asked to rewind once", context do
    assert rewind_requests(context) == ["thread/revert"]
    context
  end

  step "the saved copy of the uncommitted work is removed", context do
    assert rewind_undo_refs(context) == []
    context
  end

  # The first try to record the rewind fails, and the MC stops before the next one, for
  # which the effects worker's clock never comes round.
  step "the MC stopped after rewinding {string} to run {int} but before recording it",
       %{args: [thread, n]} = context do
    File.write!(Path.join(cwd(context, thread), "notes.txt"), "the user's notes\n")
    World.put_app_env(:effects_timer, {__MODULE__, :retry_waits, [self()]})
    context = refuse_changes(context, thread)
    context = Map.put(context, :rewound_in, cwd(context, thread))
    asked = ask_to_rewind(context, thread, n)
    assert_receive {:retry_waits, {:retry, _}}, 15_000
    Mc.stop(context.mc)
    Task.await(asked)
    Application.delete_env(:hal_c2, :effects_timer)
    HalC2.Test.Machines.refuse_changes(nil)
    context
  end

  # Codex holds the rewind: it says so down a fifo (a receipt, not a poll).
  step "the MC stopped while the agent was rewinding {string} to run {int}",
       %{args: [thread, n]} = context do
    dir = Mc.tmp_dir(context.mc, "revert-hold")
    for fifo <- ~w(notify gate), do: {_, 0} = System.cmd("mkfifo", [Path.join(dir, fifo)])
    ["env" | rest] = Application.get_env(:hal_c2, :codex_command)
    World.put_app_env(:codex_command, ["env", "FAKE_CODEX_HOLD_REVERT=" <> dir | rest])
    # The Codex running now knows nothing of the hold; the next one resumes the thread.
    context = %{context | mc: Mc.restart(context.mc), clients: %{}}
    File.write!(Path.join(cwd(context, thread), "notes.txt"), "the user's notes\n")

    cat = System.find_executable("cat")
    args = [Path.join(dir, "notify")]
    port = Port.open({:spawn_executable, cat}, [:binary, :exit_status, args: args])
    context = Map.put(context, :rewound_in, cwd(context, thread))
    asked = ask_to_rewind(context, thread, n)
    assert_receive {^port, {:data, "held\n"}}, 15_000
    Mc.stop(context.mc)
    Task.await(asked)
    context
  end

  step "the user edited the files since", context do
    File.write!(Path.join(context.rewound_in, "run-1.txt"), "a newer edit\n")
    context
  end

  step "run {int} is hidden and the user's newer edits are untouched",
       %{args: [n]} = context do
    :ok = HalC2.Orchestration.Effects.drain(World.thread_id(context, context.run_title))
    runs = runs_by_ordinal(World.state(context, context.run_title))
    assert runs[n]["status"] == "rolled_back"
    assert runs[n - 1]["status"] == "completed"
    assert_newer_edit(context)
  end

  step "the thread says it cannot tell whether the conversation was rewound and how to get the uncommitted work back",
       context do
    :ok = HalC2.Orchestration.Effects.drain(World.thread_id(context, context.run_title))

    assert [%{"title" => "Rewind not finished", "level" => "error", "message" => message}] =
             for(
               %{"type" => "system_notice"} = item <-
                 World.entities(context, context.run_title, "turn-item"),
               do: item
             )

    assert message =~ "HAL-C2 cannot tell whether the agent's conversation was rewound"
    assert message =~ "The thread still shows the later turns"
    Map.put(context, :notice, message)
  end

  step "the thread still shows run {int} and the user's newer edits are untouched",
       %{args: [n]} = context do
    assert runs_by_ordinal(World.state(context, context.run_title))[n]["status"] == "completed"
    context = assert_newer_edit(context)
    # Last, as following the notice puts the older files back.
    assert_work_saved(context, context.notice)
  end

  @doc false
  def retry_waits(test, _ms, message), do: send(test, {:retry_waits, message})

  defp refuse_changes(context, thread) do
    ExUnit.Callbacks.on_exit(fn -> HalC2.Test.Machines.refuse_changes(nil) end)
    HalC2.Test.Machines.refuse_changes(World.thread_id(context, thread))
    context
  end

  # A rewind whose caller the MC's stop takes with it.
  defp ask_to_rewind(context, thread, n) do
    id = World.thread_id(context, thread)
    scope = Checkpoint.scope_id(id)

    command = %{
      "type" => "checkpoint.rollback",
      "threadId" => id,
      "scopeId" => scope,
      "checkpointId" => Checkpoint.checkpoint_id(scope, n),
      "restoreFiles" => true
    }

    Task.async(fn ->
      try do
        HalC2.Orchestration.dispatch(command)
      catch
        :exit, _ -> :stopped
      end
    end)
  end

  defp assert_newer_edit(context) do
    cwd = cwd(context, context.run_title)
    assert File.read!(Path.join(cwd, "run-1.txt")) == "a newer edit\n"
    context
  end

  # Runs the command `message` gives, which brings the uncommitted work back.
  defp assert_work_saved(context, message) do
    cwd = cwd(context, context.run_title)
    assert [ref] = rewind_undo_refs(context)
    assert message =~ "`git restore --source=#{ref} -- .` in #{cwd}"
    refute File.exists?(Path.join(cwd, "notes.txt"))
    git(cwd, ["restore", "--source=#{ref}", "--", "."])
    assert File.read!(Path.join(cwd, "notes.txt")) == "the user's notes\n"
    context
  end

  defp rewind_undo_refs(context) do
    context
    |> cwd(context.run_title)
    |> git(["for-each-ref", "--format=%(refname)", "refs/hal-c2/orchestration-v2/rewind-undo"])
    |> String.split("\n", trim: true)
  end

  # --- index lock on restore -----------------------------------------------------------

  step "another git process holds the index lock of the workspace", context do
    cwd = cwd(context, context.run_title)
    lock = Path.join(String.trim(git(cwd, ["rev-parse", "--absolute-git-dir"])), "index.lock")
    File.write!(lock, "")
    Map.put(context, :index_lock, lock)
  end

  step "the user rewinds {string} to run {int} and restores the files",
       %{args: [thread, n]} = context do
    rewind(context, thread, n, %{"restoreFiles" => true})
  end

  step "the rewind ends with an error saying git's index lock is held and to try again once it is free",
       context do
    assert {:error, message, _} = context.reply
    assert message =~ "index lock"
    assert message =~ "try again once it is free"
    context
  end

  step "the lock file and the workspace files are left as they were", context do
    assert File.exists?(context.index_lock)
    cwd = cwd(context, context.run_title)
    assert tree(cwd) == context.tree_before
    File.rm!(context.index_lock)
    context
  end

  # --- files marked skip-worktree ---------------------------------------------------------

  # `flagged.txt` is committed and marked skip-worktree in the user's index; the
  # next run's checkpoint holds it as committed, then the user changes it and
  # another run completes.
  step "a tracked file marked skip-worktree changed after a checkpoint", context do
    cwd = cwd(context, "t1")
    File.write!(Path.join(cwd, "flagged.txt"), "baseline\n")
    World.git!(cwd, ~w(add flagged.txt))
    World.git!(cwd, ~w(commit -q -m flagged))
    World.git!(cwd, ~w(update-index --skip-worktree flagged.txt))
    ordinal = length(World.runs(context, "t1")) + 1
    context = complete_through(context, "t1", ordinal)
    File.write!(Path.join(cwd, "flagged.txt"), "later\n")
    context = complete_through(context, "t1", ordinal + 1)
    Map.put(context, :flagged_checkpoint, ordinal)
  end

  step "the user restores the checkpoint's files", context do
    rewind(context, "t1", context.flagged_checkpoint, %{"restoreFiles" => true})
  end

  step "the file on disk matches the checkpoint", context do
    assert {:ok, _} = context.reply
    cwd = cwd(context, "t1")
    ref = checkpoint(context, "t1", context.flagged_checkpoint)["ref"]
    assert git(cwd, ["show", "#{ref}:flagged.txt"]) == "baseline\n"
    assert File.read!(Path.join(cwd, "flagged.txt")) == "baseline\n"
    context
  end

  step "the user's index still marks that file skip-worktree", context do
    assert git(cwd(context, "t1"), ~w(ls-files -v flagged.txt)) == "S flagged.txt\n"
    context
  end

  step "the files of {string} are still left out of the worktree", %{args: [folder]} = context do
    cwd = cwd(context, "t1")
    refute File.exists?(Path.join(cwd, folder))
    assert git(cwd, ["ls-files", "-v", "#{folder}/guide.md"]) == "S #{folder}/guide.md\n"
    context
  end

  # --- a restore stopped part way ---------------------------------------------------------

  # The rewind's restore is held at its clean, after git has put the checkpoint's
  # files back but before the files run 1 lacks are removed. The held git says
  # where it is (`held`) and never goes on: what the stopped worker left running
  # is not git's to finish.
  step "restoring files from a checkpoint has begun changing the worktree", context do
    # Run 2 changes the file run 1 wrote, so putting run 1 back changes the worktree
    # before the clean.
    context =
      context
      |> complete("t1", "write run-1.txt")
      |> complete("t1", "indent run-1.txt")

    cwd = cwd(context, "t1")
    head = git(cwd, ~w(rev-parse HEAD))
    before = tree(cwd)
    dir = HalC2.Test.Mc.tmp_dir(context.mc, "restore-stop")
    gate = Path.join(dir, "gate")
    {_, 0} = System.cmd("mkfifo", [gate])
    script = Path.join(dir, "git")

    File.write!(script, """
    #!/bin/sh
    case " $* " in *" clean "*) mkdir #{sh(dir <> "/held")} 2>/dev/null; read _ < #{sh(gate)}; exit 1;; esac
    exec #{sh(System.find_executable("git"))} "$@"
    """)

    File.chmod!(script, 0o755)
    World.put_app_env(:git_command, script)
    id = World.thread_id(context, "t1")
    scope = Checkpoint.scope_id(id)

    command = %{
      "type" => "checkpoint.rollback",
      "threadId" => id,
      "scopeId" => scope,
      "checkpointId" => Checkpoint.checkpoint_id(scope, 1),
      "restoreFiles" => true
    }

    task = Task.async(fn -> HalC2.Orchestration.dispatch(command) end)
    await_file(Path.join(dir, "held"))
    refute tree(cwd) == before

    Map.merge(context, %{run_title: "t1", rewind_task: task, head_before: head})
  end

  # Stopping the rewind's effect kills the process running the restore where it
  # stands, the way an MC that stops does.
  step "the worker is stopped during the restore", context do
    id = World.thread_id(context, "t1")

    [effect] =
      for effect <- HalC2.Orchestration.Effects.effects(id),
          effect["type"] == "provider-thread.rollback" and effect["status"] == "running",
          do: effect

    test = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:hal_c2, :checkpoint, :restore_stopped],
        fn _event, _measurements, %{index: index}, _ -> send(test, {:restore_stopped, index}) end,
        nil
      )

    :ok = HalC2.Orchestration.Effects.cancel(effect["id"])
    assert {:error, _} = Task.await(context.rewind_task, 15_000)
    Map.put(context, :restore_stop_handler, handler)
  end

  step "temporary staging is cleared and HEAD remains unchanged", context do
    cwd = cwd(context, "t1")
    assert git(cwd, ~w(diff --cached --name-only)) == ""
    assert git(cwd, ~w(rev-parse HEAD)) == context.head_before

    # The stopped restore's own index goes with it.
    assert_receive {:restore_stopped, index}, 15_000
    :telemetry.detach(context.restore_stop_handler)
    refute File.exists?(index)
    refute File.exists?(index <> ".lock")
    git_dir = Path.dirname(index)
    assert Path.wildcard(Path.join(git_dir, "hal-c2-restore-index-*")) == []
    context
  end

  # --- a capture stopped part way ---------------------------------------------------------

  # Run 1 has finished, so run 2 starts from its checkpoint and takes no baseline of
  # its own; run 2's checkpoint is held at its `git add` into the capture's private
  # index. The held git says so down a fifo (a receipt, not a poll) and never goes on.
  step "a checkpoint of a finished run is being captured", context do
    context = complete(context, "t1", "write run-1.txt")
    cwd = cwd(context, "t1")
    File.write!(Path.join(cwd, "staged.txt"), "staged\n")
    git(cwd, ~w(add staged.txt))
    dir = HalC2.Test.Mc.tmp_dir(context.mc, "capture-stop")
    notify = Path.join(dir, "notify")
    gate = Path.join(dir, "gate")
    for fifo <- [notify, gate], do: {_, 0} = System.cmd("mkfifo", [fifo])
    script = Path.join(dir, "git")

    File.write!(script, """
    #!/bin/sh
    case "$GIT_INDEX_FILE" in *hal-c2-checkpoint-index-*)
      case " $* " in *" add "*) echo held > #{sh(notify)}; read _ < #{sh(gate)}; exit 1;; esac;;
    esac
    exec #{sh(System.find_executable("git"))} "$@"
    """)

    File.chmod!(script, 0o755)
    World.put_app_env(:git_command, script)

    cat = System.find_executable("cat")
    port = Port.open({:spawn_executable, cat}, [:binary, :exit_status, args: [notify]])
    context = World.send_turn(context, "t1", "write run-2.txt")
    assert_receive {^port, {:data, "held\n"}}, 15_000

    Map.merge(context, %{
      run_title: "t1",
      staged_before: git(cwd, ~w(diff --cached --name-only)),
      head_before: git(cwd, ~w(rev-parse HEAD))
    })
  end

  # Stopping the capture's effect kills the process running it where it stands, the
  # way an MC that stops does; its guard's receipt says the capture stopped.
  step "the worker is stopped during the capture", context do
    id = World.thread_id(context, "t1")

    [effect] =
      for effect <- HalC2.Orchestration.Effects.effects(id),
          effect["type"] == "checkpoint.capture" and effect["status"] == "running",
          do: effect

    test = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:hal_c2, :checkpoint, :capture_stopped],
        fn _event, _measurements, metadata, _ -> send(test, {:capture_stopped, metadata}) end,
        nil
      )

    :ok = HalC2.Orchestration.Effects.cancel(effect["id"])
    assert_receive {:capture_stopped, %{operation: :capture, index: index}}, 15_000
    :telemetry.detach(handler)
    refute File.exists?(index)
    refute File.exists?(index <> ".lock")
    context
  end

  # The other MCs are VMs of their own, each held in the `git add` of its capture.
  step "an MC was killed while it captured a checkpoint of the repository of {string}",
       %{args: [thread]} = context do
    indexes = private_indexes(context, thread)
    {folders, stored} = objects(context, thread)
    killed = OtherMc.capturing(cwd(context, thread), Mc.tmp_dir(context.mc, "killed-mc"))
    :ok = OtherMc.kill(killed)
    assert [index] = private_indexes(context, thread) -- indexes
    assert [folder] = elem(objects(context, thread), 0) -- folders
    Map.merge(context, %{left_index: index, left_folder: folder, stored: stored})
  end

  step "another MC is capturing a checkpoint of the repository of {string}",
       %{args: [thread]} = context do
    indexes = private_indexes(context, thread)
    {folders, _} = objects(context, thread)
    OtherMc.capturing(cwd(context, thread), Mc.tmp_dir(context.mc, "other-mc"))
    assert [live] = private_indexes(context, thread) -- indexes
    assert [live_folder] = elem(objects(context, thread), 0) -- folders
    test = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:hal_c2, :checkpoint, :swept],
        fn _event, _measurements, metadata, _ -> send(test, {:swept, metadata}) end,
        nil
      )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler) end)
    Map.merge(context, %{run_title: thread, live_index: live, live_folder: live_folder})
  end

  step "the repository's metadata folder holds only the running MC's temporary index", context do
    assert_receive {:swept, %{removed: removed}}, 15_000
    assert context.left_index in Enum.map(removed, &Path.basename/1)
    assert private_indexes(context, context.run_title) == [context.live_index]
    context
  end

  step "the repository's object store holds only the running MC's temporary folder", context do
    assert_receive {:swept, %{removed: removed}}, 15_000
    assert context.left_folder in Enum.map(removed, &Path.basename/1)
    assert {[folder], _} = objects(context, context.run_title)
    assert folder == context.live_folder
    context
  end

  step "the repository keeps its other objects", context do
    assert context.stored != []
    assert context.stored -- elem(objects(context, context.run_title), 1) == []
    git(cwd(context, context.run_title), ~w(fsck --full --no-progress))
    context
  end

  # The object folders of captures in a thread's repository, and the files of its own.
  defp objects(context, thread) do
    path = ~w(rev-parse --path-format=absolute --git-path objects)
    dir = cwd(context, thread) |> git(path) |> String.trim()

    {folders, own} =
      dir |> File.ls!() |> Enum.split_with(&String.starts_with?(&1, "hal-c2-checkpoint-objects-"))

    {folders, Enum.flat_map(own, &Path.wildcard(Path.join([dir, &1, "*"])))}
  end

  defp private_indexes(context, thread) do
    git(cwd(context, thread), ~w(rev-parse --path-format=absolute --git-common-dir))
    |> String.trim()
    |> File.ls!()
    |> Enum.filter(&(&1 =~ ~r/^hal-c2-(checkpoint|restore)-index-/))
  end

  step "the user's staged files and HEAD are as they were", context do
    cwd = cwd(context, "t1")
    assert git(cwd, ~w(diff --cached --name-only)) == context.staged_before
    assert context.staged_before == "staged.txt\n"
    assert git(cwd, ~w(rev-parse HEAD)) == context.head_before
    context
  end

  # --- turns in a checkout a rollback is restoring -----------------------------------

  # The rollback of "t1" restores run 1's files and then holds at the provider's
  # revert, which says so down a fifo (a receipt, not a poll) and waits on another.
  # The checkout has a folder "packages/app" that every checkpoint keeps.
  step "a thread is restoring checkpoint files while provider rollback is pending", context do
    context = World.providers(context)
    dir = Mc.tmp_dir(context.mc, "revert-hold")
    notify = Path.join(dir, "notify")
    gate = Path.join(dir, "gate")
    for fifo <- [notify, gate], do: {_, 0} = System.cmd("mkfifo", [fifo])
    ["env" | rest] = Application.get_env(:hal_c2, :codex_command)
    World.put_app_env(:codex_command, ["env", "FAKE_CODEX_HOLD_REVERT=" <> dir | rest])

    cwd = cwd(context, "t1")
    File.mkdir_p!(Path.join(cwd, "packages/app"))
    File.write!(Path.join(cwd, "packages/app/keep.txt"), "kept\n")
    git(cwd, ~w(add packages/app/keep.txt))
    git(cwd, ~w(-c user.name=t -c user.email=t@t commit -q -m app))
    context = complete_through(context, "t1", 2)

    id = World.thread_id(context, "t1")
    scope = Checkpoint.scope_id(id)

    command = %{
      "type" => "checkpoint.rollback",
      "threadId" => id,
      "scopeId" => scope,
      "checkpointId" => Checkpoint.checkpoint_id(scope, 1),
      "restoreFiles" => true
    }

    cat = System.find_executable("cat")
    port = Port.open({:spawn_executable, cat}, [:binary, :exit_status, args: [notify]])
    task = Task.async(fn -> HalC2.Orchestration.dispatch(command) end)
    assert_receive {^port, {:data, "held\n"}}, 15_000

    Map.merge(context, %{rewind_task: task, revert_gate: gate})
  end

  # Each turn's start says it waits with a receipt naming the real path it waits on.
  step "another turn starts in the same checkout through a symlink or an overlapping parent or child folder",
       context do
    worktree = cwd(context, "t1")
    link = Path.join(context.mc.home, "t1-link")
    File.ln_s!(worktree, link)

    overlapping = %{
      "through a symlink" => link,
      "inside it" => Path.join(worktree, "packages/app"),
      "around it" => Path.dirname(worktree)
    }

    test = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:hal_c2, :checkpoint, :restore_wait],
        fn _event, _measurements, %{path: path}, _ -> send(test, {:restore_wait, path}) end,
        nil
      )

    context =
      Enum.reduce(overlapping, context, fn {name, path}, context ->
        context = World.create_thread(context, name, "demo", %{"worktreePath" => path})
        command = World.message_command(context, name, "a turn #{name}")
        task = Task.async(fn -> HalC2.Orchestration.dispatch(command) end)
        Map.update(context, :turn_tasks, [task], &[task | &1])
      end)

    waiting =
      for _ <- overlapping do
        assert_receive {:restore_wait, path}, 15_000
        path
      end

    :telemetry.detach(handler)

    assert Enum.sort(waiting) ==
             overlapping
             |> Map.values()
             |> Enum.map(&HalC2.Checkpoint.Restores.real/1)
             |> Enum.sort()

    Map.put(context, :overlapping, Map.keys(overlapping))
  end

  step "provider work waits until the restore finishes", context do
    started = fn ->
      prompts = World.provider_prompts(context, "codex")
      for name <- context.overlapping, Enum.any?(prompts, &(&1 =~ "a turn #{name}")), do: name
    end

    # Every waiting turn is held before its provider starts.
    assert started.() == []
    File.write!(context.revert_gate, "go\n")
    assert {:ok, _} = Task.await(context.rewind_task, 15_000)
    for task <- context.turn_tasks, do: assert({:ok, _} = Task.await(task, 15_000))

    for name <- context.overlapping, do: World.await_runs(context, name, ["completed"], 15_000)
    assert Enum.sort(started.()) == Enum.sort(context.overlapping)
    context
  end

  # --- a capture stopped while writing a pack ------------------------------------------

  # Run 2's capture stages a large "a-media.bin" first, then "z-gate", whose clean
  # filter holds the capture's `git add` (a receipt down a fifo) part way. Git before
  # 2.5x streams files of at least `core.bigFileThreshold` into `pack/tmp_pack_*`; newer
  # git writes them loose. So the filter also leaves a temporary pack where git's own
  # goes (the object directory git hands its filters), the same on every git. Another
  # git's temporary pack and the repository's packs sit beside it. Stopping the
  # capture's effect is what a timeout does too.
  step "a checkpoint times out or is cancelled while writing a temporary Git pack", context do
    context = complete(context, "t1", "write run-1.txt")
    cwd = cwd(context, "t1")
    git(cwd, ~w(repack -a -d -q))
    objects = String.trim(git(cwd, ~w(rev-parse --path-format=absolute --git-path objects)))
    pack = Path.join(objects, "pack")
    others = Path.join(pack, "tmp_pack_another_git")
    File.write!(others, "another git's pack\n")
    packs = File.ls!(pack) |> Enum.sort()

    dir = Mc.tmp_dir(context.mc, "pack-stop")
    notify = Path.join(dir, "notify")
    gate = Path.join(dir, "gate")
    for fifo <- [notify, gate], do: {_, 0} = System.cmd("mkfifo", [fifo])
    filter = Path.join(dir, "barrier")

    File.write!(filter, """
    #!/bin/sh
    case "$GIT_INDEX_FILE" in *hal-c2-checkpoint-index-*)
      pack="$(git rev-parse --path-format=absolute --git-path objects)/pack"
      mkdir -p "$pack" && head -c 65536 /dev/zero > "$pack/tmp_pack_capture"
      echo held > #{sh(notify)}; read _ < #{sh(gate)};;
    esac
    exec cat
    """)

    File.chmod!(filter, 0o755)
    git(cwd, ["config", "core.bigFileThreshold", "1m"])
    git(cwd, ["config", "filter.barrier.clean", filter])
    File.write!(Path.join(cwd, ".gitattributes"), "z-gate filter=barrier\n")
    File.write!(Path.join(cwd, "a-media.bin"), :crypto.strong_rand_bytes(2 * 1024 * 1024))
    File.write!(Path.join(cwd, "z-gate"), "gate\n")

    cat = System.find_executable("cat")
    port = Port.open({:spawn_executable, cat}, [:binary, :exit_status, args: [notify]])
    context = World.send_turn(context, "t1", "write run-2.txt")
    assert_receive {^port, {:data, "held\n"}}, 15_000
    assert [_ | _] = Path.wildcard(Path.join(objects, "**/pack/tmp_pack_capture"))

    id = World.thread_id(context, "t1")

    [effect] =
      for effect <- HalC2.Orchestration.Effects.effects(id),
          effect["type"] == "checkpoint.capture" and effect["status"] == "running",
          do: effect

    test = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:hal_c2, :checkpoint, :capture_stopped],
        fn _event, _measurements, metadata, _ -> send(test, {:capture_stopped, metadata}) end,
        nil
      )

    :ok = HalC2.Orchestration.Effects.cancel(effect["id"])
    assert_receive {:capture_stopped, %{operation: :capture} = stopped}, 15_000
    :telemetry.detach(handler)

    Map.merge(context, %{
      run_title: "t1",
      objects: objects,
      packs: packs,
      other_pack: others,
      stopped: stopped
    })
  end

  step "the unfinished pack no longer takes up disk space", context do
    assert Path.wildcard(Path.join(context.objects, "pack/tmp_pack_*")) == [context.other_pack]
    assert Path.wildcard(Path.join(context.objects, "hal-c2-checkpoint-objects-*")) == []
    refute File.exists?(context.stopped.index)
    context
  end

  step "the repository keeps its other packs", context do
    assert File.read!(context.other_pack) == "another git's pack\n"
    assert File.ls!(Path.join(context.objects, "pack")) |> Enum.sort() == context.packs
    assert git(cwd(context, "t1"), ~w(fsck --connectivity-only --no-progress)) == ""
    context
  end

  # --- a message sent while a rewind runs ---------------------------------------------

  # The restore gate is installed with the runs, so the rewind a later step
  # starts can be held while a message is sent (see `held_rewind/3`).
  step "runs {int} and {int} of {string} completed",
       %{args: [_first, last, thread]} = context do
    context = complete_through(context, thread, last)
    dir = HalC2.Test.Mc.tmp_dir(context.mc, "rewind-hold")
    gate = Path.join(dir, "gate")
    {_, 0} = System.cmd("mkfifo", [gate])
    script = Path.join(dir, "git")

    File.write!(script, """
    #!/bin/sh
    case " $* " in *" restore "*) mkdir #{sh(dir <> "/held")} 2>/dev/null && read _ < #{sh(gate)};; esac
    exec #{sh(System.find_executable("git"))} "$@"
    """)

    File.chmod!(script, 0o755)
    World.put_app_env(:git_command, script)
    Map.merge(context, %{rewind_gate: %{dir: dir, gate: gate}, run_title: thread})
  end

  # Dispatches the rewind in a task; it stops at the restore gate until the
  # "before the rewind has finished" step releases it.
  defp held_rewind(context, thread, n) do
    id = World.thread_id(context, thread)
    scope = Checkpoint.scope_id(id)

    command = %{
      "type" => "checkpoint.rollback",
      "threadId" => id,
      "scopeId" => scope,
      "checkpointId" => Checkpoint.checkpoint_id(scope, n)
    }

    task = Task.async(fn -> HalC2.Orchestration.dispatch(command) end)
    await_file(Path.join(context.rewind_gate.dir, "held"))

    context
    |> Map.put(:rewind_task, task)
    |> Map.put(:run_title, thread)
  end

  step "the user sends {string} to {string} before the rewind has finished",
       %{args: [text, thread]} = context do
    # The command is dispatched from a task while the rewind is held at its
    # restore (World.send_turn/3 itself can only run in the test process, so
    # the command it would send is built here and dispatched directly).
    # Its run being decided before the gate opens is what makes the message
    # one sent during the rewind, not after it.
    command = World.message_command(context, thread, text)
    send_task = Task.async(fn -> HalC2.Orchestration.dispatch(command) end)

    World.await_state(context, thread, fn state ->
      length(StreamState.list(state, "run")) >= 3
    end)

    File.write!(context.rewind_gate.gate, "go\n")
    rewind_reply = Task.await(context.rewind_task, 15_000)
    assert {:ok, _} = rewind_reply
    assert {:ok, _} = Task.await(send_task, 15_000)

    context
    |> Map.merge(%{during_rewind: true, reply: {:ok, %{}}})
    |> Map.put(:run_title, thread)
  end

  step "run {int} is not replayed", %{args: [n]} = context do
    thread = context.run_title
    runs = runs_by_ordinal(World.state(context, thread))

    assert %{1 => "completed", 2 => "rolled_back", 3 => "completed"} =
             Map.new(runs, fn {ordinal, run} -> {ordinal, run["status"]} end)

    prompt = Enum.map_join(context.again["input"], "\n", &(&1["text"] || ""))
    refute prompt =~ "<conversation_history>"

    assert Enum.count(World.provider_prompts(context, "codex"), &(&1 =~ "write run-#{n}.txt")) ==
             1

    context
  end

  # --- Codex legacy history -------------------------------------------------------------

  step "a Codex thread created before Codex 0.151 with a run to rewind to", context do
    context = World.providers(context)
    ["env" | rest] = Application.get_env(:hal_c2, :codex_command)

    Application.put_env(:hal_c2, :codex_command, [
      "env",
      "FAKE_CODEX_LEGACY=1",
      "FAKE_CODEX_NO_ROLLBACK=1" | rest
    ])

    complete_through(context, "t1", 3)
  end

  step "the user rewinds it to that run", context do
    rewind(context, context.run_title, 1)
  end

  step "the command fails with Codex's reason for refusing the rollback", context do
    assert {:error, message, _} = context.reply
    assert message =~ "legacy history"
    # Refused by thread/revert; thread/rollback was never tried as a fallback.
    assert rewind_requests(context) == ["thread/revert"]
    context
  end

  # --- helpers -------------------------------------------------------------------

  # Waits until the fake CLI has been called `count` times with `fragment` in
  # its args (the call is logged before the fake answers, so the calls are
  # still waiting on it).
  defp await_cli_calls(context, fragment, count, tries \\ 1_000) do
    cond do
      length(World.cli_calls(context, fragment)) >= count ->
        :ok

      tries > 0 ->
        Process.sleep(10)
        await_cli_calls(context, fragment, count, tries - 1)

      true ->
        flunk("only #{length(World.cli_calls(context, fragment))} calls matching #{fragment}")
    end
  end

  # Waits for a gate file a held git command leaves when it reaches the gate.
  defp await_file(path, tries \\ 1_000) do
    cond do
      File.exists?(path) ->
        :ok

      tries > 0 ->
        Process.sleep(10)
        await_file(path, tries - 1)

      true ->
        flunk("the held git command never reached its gate")
    end
  end

  # Commits `src/a.ts` and `<folder>/guide.md` in the thread's worktree, ready
  # for a sparse checkout that leaves the folder out. Returns the worktree.
  defp sparse_fixture(context, thread, folder) do
    cwd = cwd(context, thread)
    File.mkdir_p!(Path.join(cwd, "src"))
    File.mkdir_p!(Path.join(cwd, folder))
    File.write!(Path.join(cwd, "src/a.ts"), "a\n")
    File.write!(Path.join(cwd, "#{folder}/guide.md"), "guide\n")
    World.git!(cwd, ["add", "src", folder])
    World.git!(cwd, ~w(commit -q -m sparse))
    cwd
  end

  # A git worktree of the project's repository on a branch named after the thread.
  # --- what a checkpoint takes, and how it fails --------------------------------

  step "the project's {string} has blank lines", %{args: [file]} = context do
    cwd = cwd(context, "t1")
    File.write!(Path.join(cwd, file), "\n*.log\n\n\nbuild/\n\n")
    World.git!(cwd, ["add", file])
    World.git!(cwd, ~w(commit -q -m ignore))
    Map.put(context, :run_title, "t1")
  end

  step "the agent creates {string} in a turn", %{args: [file]} = context do
    complete(context, "t1", "write #{file}") |> Map.put(:created, file)
  end

  step "the turn's checkpoint holds {string}", %{args: [file]} = context do
    checkpoint = last_checkpoint(context)
    assert checkpoint["status"] == "ready"
    assert git(cwd(context, "t1"), ["show", "#{checkpoint["ref"]}:#{file}"]) == "write #{file}\n"
    assert Enum.any?(checkpoint["files"], &(&1["path"] == file))
    context
  end

  step "rolling back the turn removes it", context do
    n = length(World.runs(context, "t1"))
    context = rewind(context, "t1", n - 1)
    assert {:ok, _} = context.reply
    refute File.exists?(Path.join(cwd(context, "t1"), context.created))
    context
  end

  # A config line git cannot parse fails every git command in the repository.
  step "the thread's project is a git repository whose config git cannot read", context do
    cwd = cwd(context, "t1")

    config =
      Path.join(
        String.trim(git(cwd, ~w(rev-parse --path-format=absolute --git-common-dir))),
        "config"
      )

    good = File.read!(config)
    File.write!(config, good <> "[broken\n")
    ExUnit.Callbacks.on_exit(fn -> File.write!(config, good) end)
    Map.put(context, :run_title, "t1")
  end

  step "a turn ends", context do
    complete(context, "t1", "write notes.txt")
  end

  step "the turn's checkpoint is not recorded as missing", context do
    assert %{"status" => "error"} = last_checkpoint(context)
    context
  end

  step "the thread says git failed and why", context do
    notices =
      for item <- StreamState.list(World.state(context, "t1"), "turn-item"),
          item["type"] == "system_notice",
          do: {item["message"], item["level"]}

    assert Enum.any?(notices, fn {message, level} ->
             message =~ "Git failed" and message =~ "bad config line" and level == "error"
           end),
           inspect(notices)

    context
  end

  # The baseline's git is held (one `git add`, until it is stopped), so it can only end
  # by the MC giving up on it. The give-up is shortened so the scenario takes no 5 s,
  # but left long enough for the baseline to reach that `git add` on a loaded machine.
  step "capturing the baseline git checkpoint takes longer than 5 seconds", context do
    assert Checkpoint.baseline_timeout_ms() == 5_000
    World.put_app_env(:checkpoint_baseline_timeout_ms, 2_000)
    context = fake_git(context)
    File.write!(Path.join(context.fake_git, "hold-add"), "")
    test = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:hal_c2, :checkpoint, :capture_stopped],
        fn _event, _measurements, metadata, _ -> send(test, {:capture_stopped, metadata}) end,
        nil
      )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler) end)
    Map.merge(context, %{run_title: "t1", message_to: "t1"})
  end

  step "baseline checkpoint capture gives up after 5 seconds and the turn proceeds", context do
    assert_receive {:capture_stopped, %{operation: :capture, index: index}}, 15_000
    # A hold the baseline never reached would stall the turn's own capture.
    refute File.rm(Path.join(context.fake_git, "hold-add")) == :ok,
           "the baseline was given up before it reached `git add`"

    assert File.exists?(Path.join(context.fake_git, "held-add"))
    refute File.exists?(index)
    World.await_runs(context, "t1", ["completed"])
    assert [[%{"text" => "Hi"} | _]] = World.provider_inputs(context)
    assert checkpoint(context, "t1", 0)["status"] == "missing"
    context
  end

  # t1 (deleted, nothing forked from it) loses its refs; t2 (deleted, but its fork
  # stands) and t3 (archived) keep theirs.
  step "a thread created checkpoints and is later deleted with no surviving active or archived fork depending on those refs",
       context do
    context =
      Enum.reduce(~w(t2 t3), context, fn thread, context ->
        {path, branch} = worktree(context, "demo", thread)

        World.create_thread(context, thread, "demo", %{"worktreePath" => path, "branch" => branch})
      end)

    context = context |> complete_through("t1", 2) |> complete_through("t3", 1)
    context = fork(context, "t2 fork", "t2", 1)
    id = fn thread -> World.thread_id(context, thread) end

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{"type" => "thread.archive", "threadId" => id.("t3")})

    for thread <- ~w(t1 t2) do
      {:ok, _} =
        HalC2.Orchestration.dispatch(%{"type" => "thread.delete", "threadId" => id.(thread)})

      World.await_row(id.(thread), & &1["deletedAt"])
    end

    root = World.project(context, "demo").root

    for {thread, n} <- [{"t1", 2}, {"t2", 1}, {"t3", 1}],
        do: assert(Checkpoint.exists?(root, Checkpoint.ref(Checkpoint.scope_id(id.(thread)), n)))

    context
  end

  step "storage cleanup runs", context do
    World.sweep_storage(context)
  end

  step "the MC prunes the checkpoint refs owned by the deleted thread while preserving refs needed by active, archived, or forked threads",
       context do
    root = World.project(context, "demo").root
    refs = fn thread -> checkpoint_refs(root, World.thread_id(context, thread)) end

    assert refs.("t1") == []
    assert length(refs.("t2")) == 2
    assert length(refs.("t3")) == 2
    context
  end

  step "a workspace contains a populated git submodule and a checkpoint is captured before a turn",
       context do
    source = Path.join(context.mc.home, "lib-source")
    File.mkdir_p!(source)
    World.git!(source, ~w(init -q -b main))
    File.write!(Path.join(source, "lib.txt"), "one\n")
    World.git!(source, ~w(add lib.txt))
    World.git!(source, ~w(-c user.name=t -c user.email=t@t commit -q -m lib))

    cwd = cwd(context, "t1")
    World.git!(cwd, ~w(-c protocol.file.allow=always submodule add -q) ++ [source, "vendor/lib"])
    World.git!(cwd, ~w(commit -q -m submodule))
    complete(context, "t1", "write run-1.txt")
  end

  step "the agent modifies files inside that git submodule", context do
    complete(context, "t1", "write-all vendor/lib/lib.txt vendor/lib/new.txt run-2.txt")
  end

  step "the user restores the checkpoint", context do
    rewind(context, "t1", 1)
  end

  step "both the superproject and the populated git submodule are reverted to their captured state",
       context do
    assert {:ok, _} = context.reply
    cwd = cwd(context, "t1")
    refute File.exists?(Path.join(cwd, "run-2.txt"))
    assert File.read!(Path.join(cwd, "vendor/lib/lib.txt")) == "one\n"
    refute File.exists?(Path.join(cwd, "vendor/lib/new.txt"))
    assert File.exists?(Path.join(cwd, "run-1.txt"))
    context
  end

  # --- rewinds without a checkout ----------------------------------------------------

  # A client offers to restore files where a checkpoint is ready, and the MC refuses it
  # anywhere else.
  step "restoring files is not offered", context do
    thread = context.run_title
    checkpoints = StreamState.list(World.state(context, thread), "checkpoint")
    assert checkpoints != []
    refute Enum.any?(checkpoints, &(&1["status"] == "ready"))
    before = files(cwd(context, thread))
    context = rewind(context, thread, 1, %{"restoreFiles" => true})
    assert {:error, message, _} = context.reply
    assert message =~ "cannot be restored."
    assert files(cwd(context, thread)) == before
    context
  end

  step ~r/^runs 1 and 2 of "(?<thread>[^"]+)" completed (?:with checkpoints )?in its isolated managed worktree$/,
       %{args: [thread]} = context do
    complete_through(context, thread, 2)
  end

  # Its runs come first, while the folder still has its checkout.
  step "thread {string} shares the managed worktree path of {string}",
       %{args: [other, thread]} = context do
    path = World.thread(context, thread)["worktreePath"]

    context
    |> complete_through(thread, 2)
    |> World.create_thread(other, "demo", %{"worktreePath" => path})
  end

  step "the worktree folder still exists on disk without its {string} checkout",
       %{args: [".git"]} = context do
    lose_checkout(context)
  end

  step ~r/^the worktree folder exists without "\.git" and holds an (?:unsaved|untracked) file$/,
       context do
    File.write!(Path.join(cwd(context, context.run_title), "mine.txt"), "unsaved\n")
    lose_checkout(context)
  end

  # A branch that is only gone is made again, so another stands where git would make it.
  step "recreating the worktree checkout fails because its branch is gone", context do
    root = World.project(context).root
    branch = World.thread(context, context.run_title)["branch"]
    git(root, ~w(worktree prune))
    git(root, ["branch", "-D", branch])
    git(root, ["branch", branch <> "/next"])
    context
  end

  step "the managed worktree checkout is recreated and restored to run {int}",
       %{args: [n]} = context do
    thread = World.thread(context, context.run_title)
    cwd = thread["worktreePath"]
    assert {:ok, _} = context.reply
    assert String.trim(git(cwd, ~w(rev-parse --show-toplevel))) == cwd
    assert String.trim(git(cwd, ~w(symbolic-ref --short HEAD))) == thread["branch"]
    assert File.exists?(Path.join(cwd, "run-#{n}.txt"))
    refute File.exists?(Path.join(cwd, "run-#{n + 1}.txt"))
    assert_worktree(context, checkpoint(context, context.run_title, n)["ref"])
  end

  step "the unsaved file in the leftover folder is left untouched", context do
    assert_left_as_it_was(context)
  end

  step "the rewind fails", context do
    assert {:error, message, _} = context.reply
    assert message =~ "The files were not restored: the worktree has no git checkout."
    runs = World.runs(context, context.run_title)
    assert Enum.map(runs, & &1["status"]) == ~w(completed completed)
    context
  end

  step "the leftover worktree folder and its untracked file are put back in place", context do
    assert_left_as_it_was(context)
  end

  # What a removal cut short leaves of a worktree.
  defp lose_checkout(context) do
    cwd = cwd(context, context.run_title)
    File.rm!(Path.join(cwd, ".git"))
    Map.put(context, :leftover, files(cwd))
  end

  defp assert_left_as_it_was(context) do
    cwd = cwd(context, context.run_title)
    assert %{"mine.txt" => "unsaved\n", "run-2.txt" => _} = context.leftover
    assert files(cwd) == context.leftover
    refute File.exists?(Path.join(cwd, ".git"))
    assert Path.wildcard(cwd <> ".*", match_dot: true) == []
    context
  end

  defp checkpoint_refs(root, thread_id) do
    [key | _] =
      thread_id
      |> Checkpoint.scope_id()
      |> Checkpoint.ref(0)
      |> String.split("/")
      |> Enum.take(-3)

    git(root, ["for-each-ref", "--format=%(refname)", "refs/hal-c2", "refs/t3"])
    |> String.split("\n", trim: true)
    |> Enum.filter(&String.contains?(&1, "/#{key}/"))
  end

  defp worktree(context, project, thread) do
    root = World.project(context, project).root
    path = Path.join(context.mc.home, "worktrees/#{thread}")
    World.git!(root, ["worktree", "add", "-q", "-b", thread, path])
    {path, thread}
  end

  defp cwd(context, thread) do
    entity = World.thread(context, thread)
    entity["worktreePath"] || World.project(context, "demo").root
  end

  defp complete(context, thread, text, timeout \\ 10_000) do
    assert %{"status" => "completed"} = World.finish_turn(context, thread, text, timeout)
    Map.put(context, :run_title, thread)
  end

  # Completes runs until the thread has `n`, each writing `run-<ordinal>.txt`.
  defp complete_through(context, thread, n) do
    done = length(World.runs(context, thread))

    Enum.reduce((done + 1)..n//1, Map.put(context, :run_title, thread), fn ordinal, context ->
      complete(context, thread, "write run-#{ordinal}.txt")
    end)
  end

  # Rewinding to run `n` needs a later run to rewind past.
  defp ensure_later_runs(context, thread, n) do
    if length(World.runs(context, thread)) > n,
      do: Map.put(context, :run_title, thread),
      else: complete_through(context, thread, n + 1)
  end

  defp checkpoint(context, thread, ordinal) do
    scope = Checkpoint.scope_id(World.thread_id(context, thread))

    StreamState.get(World.state(context, thread), "checkpoint")[
      Checkpoint.checkpoint_id(scope, ordinal)
    ]
  end

  defp last_checkpoint(context) do
    run = context |> World.runs(context.run_title) |> List.last()
    assert run["status"] == "completed"
    assert run["checkpointId"]
    StreamState.get(World.state(context, context.run_title), "checkpoint")[run["checkpointId"]]
  end

  defp runs_by_ordinal(state),
    do: state |> StreamState.list("run") |> Map.new(&{&1["ordinal"], &1})

  defp diff(context, thread, from, to, extra \\ %{}) do
    {reply, context} =
      World.call(
        context,
        "orchestration.getTurnDiff",
        Map.merge(
          %{
            "threadId" => World.thread_id(context, thread),
            "fromTurnCount" => from,
            "toTurnCount" => to
          },
          extra
        )
      )

    context |> Map.put(:reply, reply) |> Map.put(:run_title, thread)
  end

  defp patch(context) do
    assert {:ok, %{"diff" => patch}} = context.reply
    patch
  end

  # Rewinds as a client does. Clients watching the worktree's git status are
  # subscribed first; the worktree's tree before the rewind is kept to compare.
  defp rewind(context, thread, ordinal, extra \\ %{}) do
    id = World.thread_id(context, thread)
    cwd = cwd(context, thread)
    scope = context[:rewind_scope] || Checkpoint.scope_id(id)

    checkpoint =
      context[:rewind_checkpoint] || Checkpoint.checkpoint_id(Checkpoint.scope_id(id), ordinal)

    watch(cwd)
    before = if context[:unsaveable] || !Checkpoint.repo?(cwd), do: nil, else: tree(cwd)

    {reply, context} =
      World.dispatch(
        context,
        Map.merge(
          %{
            "type" => "checkpoint.rollback",
            "threadId" => id,
            "scopeId" => scope,
            "checkpointId" => checkpoint
          },
          extra
        )
      )

    Map.merge(context, %{reply: reply, run_title: thread, tree_before: before})
  end

  defp watch(cwd) do
    Mc.ensure(
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Vcs.Registry},
        id: HalC2.Vcs.Registry
      )
    )

    Mc.ensure(
      Supervisor.child_spec(
        {DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one},
        id: HalC2.Vcs.Supervisor
      )
    )

    HalC2.Vcs.Watch.subscribe(cwd, self())
  end

  # Every file under the worktree with its contents, git's own apart: what `tree/1` says
  # where git cannot capture it.
  defp files(cwd) do
    for path <- Path.wildcard(Path.join(cwd, "**"), match_dot: true),
        File.regular?(path),
        relative = Path.relative_to(path, cwd),
        relative != ".git" and not String.starts_with?(relative, ".git/"),
        into: %{},
        do: {relative, File.read!(path)}
  end

  # The tree of everything in the worktree (tracked and untracked, minus ignored),
  # captured the way checkpoints are.
  defp tree(cwd) do
    ref = "refs/hal-c2/test/now-#{System.unique_integer([:positive])}"
    :ok = Checkpoint.capture(cwd, ref)
    tree = git(cwd, ["rev-parse", "#{ref}^{tree}"])
    Checkpoint.delete_ref(cwd, ref)
    tree
  end

  defp assert_worktree(context, ref) do
    assert {:ok, _} = context.reply
    cwd = cwd(context, context.run_title)
    assert tree(cwd) == git(cwd, ["rev-parse", "#{ref}^{tree}"])
    context
  end

  # Sets fields of an entity in a thread's stream, creating it if need be.
  defp put(context, thread, kind, id, fields) do
    {:ok, _} =
      HalC2.Streams.commit(World.thread_id(context, thread), :thread, [
        {kind, id, %{"s" => fields}}
      ])

    context
  end

  defp rewind_requests(context),
    do: Enum.filter(World.codex_methods(context), &(&1 in ~w(thread/revert thread/rollback)))

  # Git in place of the MC's (`:git_command`), logging each call to `calls`. While
  # `hold-status` exists, `git status` waits. A refusal for a lock that exists lets go
  # of the lock `held-lock` names, as the other process finishing; while `chinese`
  # exists, failures read as a Chinese system language prints them, unless
  # `LANGUAGE=C`.
  defp fake_git(context) do
    dir = HalC2.Test.Mc.tmp_dir(context.mc, "fake-git")
    script = Path.join(dir, "git")
    real = System.find_executable("git")

    File.write!(script, """
    #!/bin/sh
    d=#{sh(dir)}
    printf '%s\\n' "$*" >> "$d/calls"
    case " $* " in *" status "*) while [ -f "$d/hold-status" ]; do sleep 0.05; done;; esac
    # "hold-add" holds the next `git add` alone, until it is stopped.
    case " $* " in *" add "*) if mv "$d/hold-add" "$d/held-add" 2>/dev/null; then
      while [ -f "$d/held-add" ]; do sleep 0.05; done; fi;; esac
    err="$d/err.$$"
    #{sh(real)} "$@" 2>"$err"
    s=$?
    if grep -q 'File exists' "$err" && [ -f "$d/held-lock" ]; then
      rm -f "$(cat "$d/held-lock")" "$d/held-lock"
    fi
    if [ $s -ne 0 ] && [ -f "$d/chinese" ] && [ "$LANGUAGE" != C ]; then
      sed -e 's/fatal: /致命错误：/' \\
          -e "s/cannot lock ref '\\([^']*\\)'/无法锁定引用 '\\1'/" \\
          -e "s/Unable to create '\\([^']*\\)': File exists\\./无法创建 '\\1'：文件已存在。/" \\
          -e 's/Another git process seems to be running in this repository.*/另一个 git 进程似乎正在这个仓库中运行。/' "$err" >&2
    else
      cat "$err" >&2
    fi
    rm -f "$err"
    exit $s
    """)

    File.chmod!(script, 0o755)
    World.put_app_env(:git_command, script)

    ExUnit.Callbacks.on_exit(fn ->
      File.rm(Path.join(dir, "hold-status"))
      File.rm(Path.join(dir, "held-add"))
    end)

    Map.put(context, :fake_git, dir)
  end

  defp git_calls(context) do
    case File.read(Path.join(context.fake_git, "calls")) do
      {:ok, calls} -> String.split(calls, "\n", trim: true)
      _ -> []
    end
  end

  # A folder as Cargo, pytest and others mark their caches (https://bford.info/cachedir/).
  defp build_cache(cwd, folder, content) do
    folder = Path.join(cwd, folder)
    File.mkdir_p!(folder)
    File.write!(Path.join(folder, "CACHEDIR.TAG"), "Signature: 8a477f597d28d172789f06886806bc55")
    File.write!(Path.join(folder, "app.o"), content)
  end

  # A sparse file, a byte over what a checkpoint takes in of an untracked one.
  defp over_bound(cwd, file) do
    {:ok, io} = :file.open(Path.join(cwd, file), [:write, :raw])
    {:ok, _} = :file.position(io, Checkpoint.LeftOut.max_file_bytes() + 1)
    :ok = :file.truncate(io)
    :ok = :file.close(io)
  end

  defp sizes_and_sums(cwd) do
    for {path, content} <- files(cwd), into: %{} do
      {path, {byte_size(content), :erlang.md5(content)}}
    end
  end

  defp git(cwd, args) do
    {:ok, out} = HalC2.Git.ok(cwd, args)
    out
  end
end
