defmodule HalC2.RollbackWorktreeTest do
  # Rewinds where git cannot restore files as things stand: a thread outside git, and one
  # whose worktree lost its checkout or is gone (upstream #18379, #35194, #35291).
  use ExUnit.Case, async: false

  alias HalC2.Checkpoint
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("demo")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.providers()

    {:ok, context: context, root: World.project(context).root}
  end

  describe "a thread outside git" do
    setup %{context: context} do
      folder = Path.join(context.mc.home, "plain")
      File.mkdir_p!(folder)
      {:ok, folder: folder, context: rewindable(context, %{"worktreePath" => folder}, 3)}
    end

    test "rewinds its conversation to a run and to the start", %{context: context, folder: folder} do
      assert {:ok, _} = rewind(context, 2, false)
      assert statuses(context) == ~w(completed completed rolled_back)
      assert {:ok, _} = rewind(context, 0, false)
      assert statuses(context) == ~w(rolled_back rolled_back rolled_back)
      assert Enum.sort(File.ls!(folder)) == ~w(run-1.txt run-2.txt run-3.txt)
    end

    # The checkpoint of a run rolled back stays as it was, as there is no ref to delete.
    test "does not rewind to a run that was rolled back", %{context: context} do
      assert {:ok, _} = rewind(context, 1, false)
      write(context, 4)
      assert {:error, "Checkpoint " <> rest} = rewind(context, 2, false)
      assert rest =~ "cannot be restored."
      assert statuses(context) == ~w(completed rolled_back rolled_back completed)
      assert {:ok, _} = rewind(context, 1, false)
      assert statuses(context) == ~w(completed rolled_back rolled_back rolled_back)
    end

    test "is refused its files", %{context: context} do
      assert {:error, message} = rewind(context, 1, true)
      assert message =~ "cannot be restored."
      assert statuses(context) == ~w(completed completed completed)
    end
  end

  test "a thread outside git whose first message was cancelled rewinds to its start",
       %{context: context} do
    folder = Path.join(context.mc.home, "plain")
    File.mkdir_p!(folder)
    context = World.create_thread(context, "t1", "demo", %{"worktreePath" => folder})
    context = World.numbered_run(context, "t1", 1, "cancelled")
    for n <- 2..3, do: write(context, n)

    assert {:ok, _} = rewind(context, 1, false)
    assert statuses(context) == ~w(cancelled rolled_back rolled_back)
  end

  # The checkpoint a fork starts from has the place of the last run it was forked with.
  describe "a fork outside git" do
    setup %{context: context} do
      folder = Path.join(context.mc.home, "plain")
      File.mkdir_p!(folder)
      context = rewindable(context, %{"worktreePath" => folder}, 2)
      context = World.fork_thread(context, "t1", "fork")
      for n <- 3..5, do: write(context, n, "fork")
      {:ok, context: context}
    end

    test "rewinds its conversation to a run of its own", %{context: context} do
      assert {:ok, _} = rewind(context, 3, false, "fork")
      done = "completed"
      assert statuses(context, "fork") == [done, done, done, "rolled_back", "rolled_back"]
      assert statuses(context) == [done, done]
    end

    test "rewinds its conversation to its start", %{context: context} do
      assert {:ok, _} = rewind(context, 2, false, "fork")
      assert statuses(context, "fork") == List.duplicate("rolled_back", 5)
      assert statuses(context) == ~w(completed completed)
    end
  end

  describe "a worktree folder left without its checkout" do
    setup :worktree

    test "gets it again, with the files of the run", %{context: context, path: path} do
      lose_checkout(path)
      assert {:ok, _} = rewind(context, 1, true)
      assert_checkout(path, "w")
      assert files(path) == ~w(README.md a.txt run-1.txt)
      assert statuses(context) == ~w(completed rolled_back)
    end

    test "keeps what git ignores", %{context: context, path: path, root: root} do
      File.write!(Path.join(root, ".git/info/exclude"), "build/\n")
      File.mkdir_p!(Path.join(path, "build"))
      File.write!(Path.join(path, "build/out.o"), "built\n")
      lose_checkout(path)
      assert {:ok, _} = rewind(context, 1, true)
      assert File.read!(Path.join(path, "build/out.o")) == "built\n"
    end

    test "is left alone by a rewind of the conversation", %{context: context, path: path} do
      lose_checkout(path)
      before = files(path)
      assert {:ok, _} = rewind(context, 1, false)
      assert files(path) == before
      refute File.exists?(Path.join(path, ".git"))
    end

    @tag :refuse_rewinds
    test "gets its files back when the provider does not rewind", %{context: context, path: path} do
      File.write!(Path.join(path, "mine.txt"), "unsaved\n")
      lose_checkout(path)
      before = files(path)
      assert {:error, message} = rewind(context, 1, true)
      assert message =~ "legacy history"
      assert files(path) == before
      assert File.read!(Path.join(path, "mine.txt")) == "unsaved\n"
      assert statuses(context) == ~w(completed completed)
    end

    test "is made again when it is wholly gone", %{context: context, path: path} do
      File.rm_rf!(path)
      assert {:ok, _} = rewind(context, 1, true)
      assert_checkout(path, "w")
      assert files(path) == ~w(README.md a.txt run-1.txt)
    end

    # Which nothing could tell while there was no folder.
    test "is not restored under another thread working inside it",
         %{context: context, path: path} do
      File.mkdir!(Path.join(path, "sub"))
      File.write!(Path.join(path, "sub/b.txt"), "b\n")
      World.git!(path, ~w(add sub))
      World.git!(path, ~w(commit -q -m sub))
      fields = %{"worktreePath" => Path.join(path, "sub"), "branch" => "w"}
      context = World.create_thread(context, "t2", "demo", fields)
      File.rm_rf!(path)
      assert {:error, message} = rewind(context, 1, true)
      assert message =~ "isolated worktree"
      assert files(path) == ~w(README.md a.txt sub)
      assert statuses(context) == ~w(completed completed)
    end
  end

  # Upstream #34894.
  describe "a turn in a worktree folder left without its checkout" do
    setup :worktree

    test "has the branch's files there again, and the user's as they were",
         %{context: context, path: path} do
      File.write!(Path.join(path, "a.txt"), "edited\n")
      File.rm!(Path.join(path, "README.md"))
      lose_checkout(path)
      write(context, 3)
      assert_checkout(path, "w")
      assert files(path) == ~w(README.md a.txt run-1.txt run-2.txt run-3.txt)
      assert File.read!(Path.join(path, "a.txt")) == "edited\n"
    end

    test "does not run when the branch is checked out elsewhere, and the folder stays",
         %{context: context, path: path, root: root} do
      lose_checkout(path)
      World.git!(root, ~w(worktree prune))
      World.git!(root, ["worktree", "add", "-q", Path.join(context.mc.home, "taken"), "w"])
      before = files(path)
      assert %{"status" => "failed"} = World.finish_turn(context, "t1", "write run-3.txt", 15_000)
      assert files(path) == before
      refute File.exists?(Path.join(path, ".git"))
      assert length(prompts_sent(context)) == 2
    end

    # A folder of the user's that a thread works in, on a branch it once was on.
    test "makes no checkout in a folder that was never a worktree",
         %{context: context, root: root} do
      folder = Path.join(root, "build")
      File.mkdir_p!(folder)
      fields = %{"worktreePath" => folder, "branch" => "w"}
      context = World.create_thread(context, "t2", "demo", fields)
      write(context, 1, "t2")
      assert files(folder) == ~w(run-1.txt)
      refute File.exists?(Path.join(folder, ".git"))
    end
  end

  # The next run's baseline is recorded over the checkpoint that failed, and names no run.
  describe "a run whose own checkpoint failed, once the next run has completed" do
    setup [:worktree, :failed_checkpoint]

    test "is rewound to with the files the next run began with",
         %{context: context, path: path} do
      assert {:ok, _} = rewind(context, 3, true)
      assert statuses(context) == ~w(completed completed completed rolled_back)
      assert files(path) == ~w(README.md a.txt mine.txt run-1.txt run-2.txt run-3.txt)
      assert File.read!(Path.join(path, "mine.txt")) == "the user's\n"

      assert prompts(context) == for(n <- 1..3, do: "write run-#{n}.txt")
      assert [%{"beforeTurnId" => "native-turn-4"}] = reverts(context)
      write(context, 5)
      assert %{"threadId" => native} = List.last(World.codex_requests(context, "turn/start"))
      assert native == "native-thread-1-before-native-turn-4"
    end

    test "is rewound to without its files", %{context: context, path: path} do
      before = files(path)
      assert {:ok, _} = rewind(context, 3, false)
      assert statuses(context) == ~w(completed completed completed rolled_back)
      assert files(path) == before
      assert [%{"beforeTurnId" => "native-turn-4"}] = reverts(context)
    end

    test "loses that checkpoint to a rewind to a run before it", %{context: context, path: path} do
      assert {:ok, _} = rewind(context, 2, true)
      assert statuses(context) == ~w(completed completed rolled_back rolled_back)
      assert files(path) == ~w(README.md a.txt run-1.txt run-2.txt)
      assert prompts(context) == for(n <- 1..2, do: "write run-#{n}.txt")
      assert [%{"beforeTurnId" => "native-turn-3"}] = reverts(context)

      places = for n <- 0..4, do: {checkpoint(context, n)["status"], ref?(context, path, n)}
      assert places == List.duplicate({"ready", true}, 3) ++ List.duplicate({"stale", false}, 2)
    end
  end

  # Git answers for the project's checkout there, in which the checkpoint has nothing at that
  # path: the restore deleted every file in the folder, and said it had restored them.
  test "a worktree inside the project's checkout that lost its own is restored too",
       %{context: context, root: root} do
    path = Path.join(root, ".worktrees/w")
    World.git!(root, ["worktree", "add", "-q", "-b", "w", path])
    context = rewindable(context, %{"worktreePath" => path, "branch" => "w"}, 2)
    File.write!(Path.join(root, "outside.txt"), "the project's\n")
    lose_checkout(path)
    assert {:ok, _} = rewind(context, 1, true)
    assert_checkout(path, "w")
    assert files(path) == ~w(README.md run-1.txt)
    assert File.read!(Path.join(root, "outside.txt")) == "the project's\n"
  end

  defp worktree(%{context: context, root: root} = tags) do
    if tags[:refuse_rewinds], do: refuse_rewinds()
    path = Path.join(context.mc.home, "worktrees/w")
    World.git!(root, ["worktree", "add", "-q", "-b", "w", path])
    File.write!(Path.join(path, "a.txt"), "a\n")
    World.git!(path, ~w(add a.txt))
    World.git!(path, ~w(commit -q -m a))
    context = rewindable(context, %{"worktreePath" => path, "branch" => "w"}, 2)
    {:ok, context: context, path: path}
  end

  # Run 3's checkpoint fails, as git finds its ref locked. Once it is not, the user adds a
  # file and run 4 completes.
  defp failed_checkpoint(%{context: context, path: path, root: root}) do
    lock = Path.join([root, ".git", checkpoint_ref(context, 3) <> ".lock"])
    File.write!(lock, "")
    write(context, 3)
    assert %{"status" => "error", "appRunOrdinal" => 3} = checkpoint(context, 3)
    refute ref?(context, path, 3)
    File.rm!(lock)
    File.write!(Path.join(path, "mine.txt"), "the user's\n")
    write(context, 4)
    assert %{"status" => "ready", "appRunOrdinal" => nil, "runId" => nil} = checkpoint(context, 3)
    assert ref?(context, path, 3)
    :ok
  end

  # What a sweep cut short leaves: git's record of the worktree gone with its `.git`.
  defp lose_checkout(path), do: File.rm!(Path.join(path, ".git"))

  # Codex refuses to rewind a thread of its older versions.
  defp refuse_rewinds do
    before = Application.fetch_env!(:hal_c2, :codex_command)
    refusing = ~w(env FAKE_CODEX_LEGACY=1 FAKE_CODEX_NO_ROLLBACK=1) ++ before
    Application.put_env(:hal_c2, :codex_command, refusing)
    on_exit(fn -> Application.put_env(:hal_c2, :codex_command, before) end)
  end

  defp rewindable(context, fields, runs) do
    context = World.create_thread(context, "t1", "demo", fields)
    for n <- 1..runs, do: write(context, n)
    context
  end

  defp write(context, n, thread \\ "t1") do
    assert %{"status" => "completed"} =
             World.finish_turn(context, thread, "write run-#{n}.txt", 15_000)
  end

  defp rewind(context, ordinal, files?, thread \\ "t1") do
    id = World.thread_id(context, thread)
    scope = Checkpoint.scope_id(id)

    HalC2.Orchestration.dispatch(%{
      "type" => "checkpoint.rollback",
      "threadId" => id,
      "scopeId" => scope,
      "checkpointId" => Checkpoint.checkpoint_id(scope, ordinal),
      "restoreFiles" => files?
    })
  end

  defp checkpoint(context, n) do
    id = Checkpoint.checkpoint_id(Checkpoint.scope_id(World.thread_id(context, "t1")), n)
    StreamState.get(World.state(context, "t1"), "checkpoint")[id]
  end

  defp checkpoint_ref(context, n),
    do: Checkpoint.ref(Checkpoint.scope_id(World.thread_id(context, "t1")), n)

  defp ref?(context, path, n),
    do: World.git!(path, ["for-each-ref", checkpoint_ref(context, n)]) != ""

  # What the user sees of what they sent.
  defp prompts(context) do
    {items, _} = World.timeline(context, "t1")
    for %{"type" => "user_message", "text" => text} <- items, do: text
  end

  defp prompts_sent(context), do: World.codex_requests(context, "turn/start")

  defp reverts(context), do: World.codex_requests(context, "thread/revert")

  defp statuses(context, thread \\ "t1") do
    World.state(context, thread)
    |> StreamState.list("run")
    |> Enum.sort_by(& &1["ordinal"])
    |> Enum.map(& &1["status"])
  end

  defp files(path), do: path |> File.ls!() |> Enum.sort() |> List.delete(".git")

  defp assert_checkout(path, branch) do
    assert World.git!(path, ~w(rev-parse --show-toplevel)) |> String.trim() == path
    assert World.git!(path, ~w(symbolic-ref --short HEAD)) |> String.trim() == branch
    refute File.exists?(path <> ".hal-c2-checkout")
    refute World.git!(path, ~w(worktree list --porcelain)) =~ ~r/^(locked|prunable)/m
  end
end
