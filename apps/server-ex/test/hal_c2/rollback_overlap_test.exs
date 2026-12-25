defmodule HalC2.RollbackOverlapTest do
  # A rewind that restores files must not write over what another thread is writing
  # (#3168, #3169): threads reach one checkout through a parent folder, a folder inside
  # it or a symlink, and a turn may be working there right now.
  use ExUnit.Case, async: false

  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Checkpoint
  alias HalC2.Checkpoint.Restores
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("demo")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.providers()

    root = World.project(context).root
    worktree = Path.join(context.mc.home, "worktrees/w")
    git(root, ["worktree", "add", "-q", "-b", "w", worktree])
    app = Path.join(worktree, "packages/app")
    File.mkdir_p!(app)
    File.write!(Path.join(app, "keep.txt"), "kept\n")
    commit(worktree)
    {:ok, context: context, root: root, worktree: worktree, app: app}
  end

  describe "while another thread's turn runs" do
    test "in a parent folder of the checkout", %{context: context, worktree: worktree, app: app} do
      context |> rewindable("t1", app) |> working("t2", worktree) |> assert_refused("t2")
    end

    test "in a folder inside the checkout", %{context: context, worktree: worktree, app: app} do
      context |> rewindable("t1", worktree) |> working("t2", app) |> assert_refused("t2")
    end

    test "in the same folder through a symlink", %{context: context, worktree: worktree} do
      link = Path.join(context.mc.home, "link")
      File.ln_s!(worktree, link)
      context |> rewindable("t1", worktree) |> working("t2", link) |> assert_refused("t2")
    end

    # `~/dev` holds the checkout but is no repository: git restores nothing there, but an
    # agent working there works on the checkout's files too.
    test "in a plain folder around the checkout", %{context: context, worktree: worktree} do
      context
      |> rewindable("t1", worktree)
      |> working("t2", Path.dirname(worktree))
      |> assert_refused("t2")
    end

    test "the conversation alone is rewound", %{context: context, worktree: worktree, app: app} do
      context = context |> rewindable("t1", worktree) |> working("t2", app)
      assert {:ok, _} = rewind(context, "t1", %{"restoreFiles" => false})
      assert File.exists?(Path.join(worktree, "run-2.txt"))
    end
  end

  describe "a turn that is over" do
    # The folder around the worktrees is shared with nobody once nothing runs there.
    setup %{context: context, worktree: worktree} do
      {:ok,
       context: context |> rewindable("t1", worktree) |> working("t2", Path.dirname(worktree))}
    end

    test "lets go when it is stopped", %{context: context, worktree: worktree} do
      stop_turn(context, "t2")
      assert {:ok, _} = rewind(context, "t1")
      refute File.exists?(Path.join(worktree, "run-2.txt"))
    end

    test "lets go when its provider crashes", %{context: context, worktree: worktree} do
      [{pid, _}] = Registry.lookup(HalC2.Codex.Registry, World.thread_id(context, "t2"))
      Process.exit(pid, :kill)
      World.await_runs(context, "t2", ["failed"])
      assert {:ok, _} = rewind(context, "t1")
      refute File.exists?(Path.join(worktree, "run-2.txt"))
    end
  end

  test "a turn running from before the registry restarted is still seen",
       %{context: context, worktree: worktree, app: app} do
    context = context |> rewindable("t1", worktree) |> working("t2", app)
    :ok = stop_supervised(Restores)
    Mc.ensure(Restores)
    assert_refused(context, "t2")
  end

  # The registry took the folder the thread's row names now, not the one its turn was
  # started in: a thread handed another worktree (or a project another root) as it worked
  # was not seen, and the restore went through.
  test "a turn whose thread moved on is still seen where it works after a restart",
       %{context: context, worktree: worktree, root: root} do
    context = context |> rewindable("t1", worktree) |> working("t2", Path.dirname(worktree))
    World.patch_thread(context, "t2", %{"worktreePath" => root})
    :ok = stop_supervised(Restores)
    Mc.ensure(Restores)
    assert_refused(context, "t2")
  end

  describe "another thread's folder" do
    test "around or inside the checkout shares it with no turn running",
         %{context: context, worktree: worktree, app: app} do
      context = context |> rewindable("t1", worktree) |> thread("t2", app)
      assert {:error, message} = rewind(context, "t1")
      assert message =~ "File restore requires an isolated worktree."

      World.patch_thread(context, "t2", %{"deletedAt" => World.iso_from_now(0)})
      context = context |> rewindable("t3", app) |> thread("t4", worktree)
      assert {:error, message} = rewind(context, "t3")
      assert message =~ "File restore requires an isolated worktree."
    end

    test "that is a linked worktree inside the checkout is its own, and keeps its files",
         %{context: context, worktree: worktree} do
      nested = nested_worktree(worktree)
      context = context |> rewindable("t1", worktree) |> working("t2", nested)
      File.write!(Path.join(nested, "keep.txt"), "being written\n")
      File.write!(Path.join(nested, "new.txt"), "new\n")

      assert {:ok, _} = rewind(context, "t1")
      refute File.exists?(Path.join(worktree, "run-2.txt"))
      assert File.read!(Path.join(nested, "keep.txt")) == "being written\n"
      assert File.read!(Path.join(nested, "new.txt")) == "new\n"
    end

    test "that holds the checkout as a linked worktree is its own",
         %{context: context, worktree: worktree} do
      nested = nested_worktree(worktree)
      context = context |> rewindable("t1", nested) |> working("t2", worktree)
      assert {:ok, _} = rewind(context, "t1")
      refute File.exists?(Path.join(nested, "run-2.txt"))
    end

    test "that is a plain folder around the checkout shares nothing while idle",
         %{context: context, worktree: worktree} do
      context = context |> rewindable("t1", worktree) |> thread("t2", Path.dirname(worktree))
      assert {:ok, _} = rewind(context, "t1")
    end

    test "that is gone does not share the checkout around it",
         %{context: context, worktree: worktree} do
      gone = Path.join(worktree, "packages/gone")
      context = context |> rewindable("t1", worktree) |> thread("t2", gone)
      assert {:ok, _} = rewind(context, "t1")
    end
  end

  # Whether a folder is a checkout was yes or no, so one git failed on, or ran past its
  # limit on, read as a plain folder, whose idle thread shares nothing.
  test "a folder around the checkout that git cannot tell of is shared",
       %{context: context, worktree: worktree, app: app} do
    context = context |> rewindable("t1", app) |> thread("t2", worktree)

    fake_git(context, """
    case "$PWD $*" in #{sh(worktree)}" "*--is-inside-work-tree*)
      echo "fatal: unable to read the repository" >&2
      exit 128;;
    esac
    """)

    assert {:error, message} = rewind(context, "t1")
    assert message =~ "File restore requires an isolated worktree."
    assert File.exists?(Path.join(app, "run-2.txt"))
  end

  describe "what git keeps apart" do
    setup %{worktree: worktree} do
      lib = Path.join(worktree, "vendor/lib")
      File.mkdir_p!(lib)
      git(lib, ~w(init -q -b main))
      File.write!(Path.join(lib, "lib.txt"), "lib\n")
      commit(lib)
      {:ok, lib: Restores.real(lib), outer: Restores.real(worktree)}
    end

    test "is a repository of its own, inside a checkout or a plain folder",
         %{outer: outer, lib: lib} do
      assert Checkpoint.separate?(outer, lib)
      assert Checkpoint.separate?(Path.dirname(outer), outer)
    end

    # The folder of a bare repository often holds the linked worktrees made from it.
    test "is a worktree inside the bare repository it was made from",
         %{context: context, root: root} do
      bare = Path.join(context.mc.home, "bare.git")
      git(root, ["clone", "-q", "--bare", root, bare])
      git(bare, ~w(worktree add -q -b in-bare main))
      assert Checkpoint.separate?(Restores.real(bare), Restores.real(Path.join(bare, "main")))
    end

    test "is nothing when git cannot say what is around it",
         %{context: context, outer: outer, lib: lib} do
      fake_git(context, """
      case "$PWD" in #{sh(outer)})
        echo "fatal: unable to read the repository" >&2
        exit 128;;
      esac
      """)

      refute Checkpoint.separate?(outer, lib)
    end

    # The submodule was found inside itself again and again, for as long as git answered,
    # with the checkout held. A git that fails after many ends that here.
    test "is not a submodule, which takes a few questions to tell",
         %{context: context, outer: outer, lib: lib} do
      git(outer, ~w(-c protocol.file.allow=always submodule add -q ./vendor/lib vendor/lib))
      commit(outer)
      asked = Path.join(context.mc.home, "asked")

      fake_git(context, """
      echo "$*" >> #{sh(asked)}
      [ "$(wc -l < #{sh(asked)})" -gt 40 ] && { echo "fatal: asked too often" >&2; exit 128; }
      """)

      refute Checkpoint.separate?(outer, lib)
      assert asked |> File.read!() |> String.split("\n", trim: true) |> length() < 20
    end
  end

  # Every git of the MC runs `script` first.
  defp fake_git(context, script) do
    path = Path.join(context.mc.home, "fake-git")
    File.write!(path, "#!/bin/sh\n#{script}\nexec #{sh(System.find_executable("git"))} \"$@\"\n")
    File.chmod!(path, 0o755)
    before = Application.fetch_env(:hal_c2, :git_command)
    Application.put_env(:hal_c2, :git_command, path)

    on_exit(fn ->
      case before do
        {:ok, command} -> Application.put_env(:hal_c2, :git_command, command)
        :error -> Application.delete_env(:hal_c2, :git_command)
      end
    end)
  end

  defp nested_worktree(worktree) do
    nested = Path.join(worktree, ".worktrees/n")
    File.write!(Path.join(worktree, "keep.txt"), "kept\n")
    commit(worktree)
    git(worktree, ["worktree", "add", "-q", "-b", "n", nested])
    nested
  end

  defp thread(context, name, path),
    do: World.create_thread(context, name, "demo", %{"worktreePath" => path})

  # Two finished turns, each with its file, so there is a turn to rewind past.
  defp rewindable(context, name, path) do
    context = thread(context, name, path)

    for n <- 1..2 do
      assert %{"status" => "completed"} =
               World.finish_turn(context, name, "write run-#{n}.txt", 15_000)
    end

    context
  end

  # The fake keeps a turn whose message says "wait" running until it is stopped.
  defp working(context, name, path) do
    context = thread(context, name, path)
    {:ok, _} = HalC2.Orchestration.dispatch(World.message_command(context, name, "wait for it"))
    World.await_runs(context, name, ["running"])
    context
  end

  defp stop_turn(context, name) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "commandId" => "cmd-#{System.unique_integer([:positive])}",
        "threadId" => World.thread_id(context, name)
      })

    World.await_runs(context, name, ["interrupted"])
  end

  # The running turn's folder is as it was, and the refusal says who is in the way.
  defp assert_refused(context, other) do
    cwd = World.thread(context, "t1")["worktreePath"]
    assert {:error, message} = rewind(context, "t1")
    assert message =~ ~s("#{other}")
    assert message =~ "without restoring files"
    assert File.exists?(Path.join(cwd, "run-2.txt"))
    assert World.runs(context, "t1") |> Enum.map(& &1["status"]) == ~w(completed completed)

    # Nothing stays held: the turn over, the same rewind gives the ordinary answer.
    assert %{holds: holds} = :sys.get_state(Restores)
    assert holds == %{}
  end

  defp rewind(context, name, extra \\ %{}) do
    id = World.thread_id(context, name)
    scope = Checkpoint.scope_id(id)

    HalC2.Orchestration.dispatch(
      Map.merge(
        %{
          "type" => "checkpoint.rollback",
          "threadId" => id,
          "scopeId" => scope,
          "checkpointId" => Checkpoint.checkpoint_id(scope, 1),
          "restoreFiles" => true
        },
        extra
      )
    )
  end

  defp commit(cwd) do
    git(cwd, ~w(add -A))
    git(cwd, ~w(-c user.name=t -c user.email=t@t commit -q -m files))
  end

  defp git(cwd, args) do
    {out, status} =
      System.cmd("git", args,
        cd: cwd,
        stderr_to_stdout: true,
        env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
      )

    assert status == 0, "git #{Enum.join(args, " ")}: #{out}"
    out
  end
end
