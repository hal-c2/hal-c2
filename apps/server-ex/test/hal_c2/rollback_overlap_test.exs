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

  describe "beside a side chat" do
    setup %{context: context, worktree: worktree} do
      context = context |> rewindable("t1", worktree)
      %{context: World.fork_thread(context, "t1", "Aside", %{"sideChat" => true})}
    end

    test "that only talked, the files are restored", %{context: context, worktree: worktree} do
      World.finish_turn(context, "Aside", "say hello", 15_000)
      assert {:ok, _} = rewind(context, "t1")

      World.await_state(context, "t1", fn state ->
        Enum.any?(HalC2.StreamState.list(state, "run"), &(&1["status"] == "rolled_back"))
      end)

      refute File.exists?(Path.join(worktree, "run-2.txt"))
    end

    # Its rewind puts no file back, so what the turn did is still there.
    test "that rewound the turn it acted in, they are not", %{context: context} do
      World.finish_turn(context, "Aside", "write aside.txt", 15_000)

      assert %{reply: {:ok, _}} =
               World.rollback(context, "Aside", 2, %{"restoreFiles" => false})

      World.await_state(context, "Aside", fn state ->
        Enum.any?(HalC2.StreamState.list(state, "run"), &(&1["status"] == "rolled_back"))
      end)

      assert {:error, message} = rewind(context, "t1")
      assert message =~ "a side chat of this thread"
      assert {:ok, _} = rewind(context, "t1", %{"restoreFiles" => false})
    end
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

  describe "a registry upgraded in place from the version that wrote no turns down" do
    # It took the folder the thread's row names, as the streams cannot be asked during the
    # upgrade: a thread handed another worktree as it worked was not seen.
    test "sees a turn where it went to work, not where its thread is now",
         %{context: context, worktree: worktree, root: root} do
      context = context |> rewindable("t1", worktree) |> working("t2", Path.dirname(worktree))
      World.patch_thread(context, "t2", %{"worktreePath" => root})
      upgrade([HalC2.Orchestration.TurnWatch, stream(context, "t2")])
      assert_refused(context, "t2")
    end

    # The guess was the folder the thread's row names now, and was kept: with the stream
    # answering again, the turn at work here was not seen (#4080).
    test "asks again for a turn whose stream did not answer in time",
         %{context: context, worktree: worktree, root: root} do
      context = context |> rewindable("t1", worktree) |> working("t2", Path.dirname(worktree))
      World.patch_thread(context, "t2", %{"worktreePath" => root})
      stream = stream(context, "t2")
      upgrade([])
      :ok = :sys.suspend(stream)
      claimed = Restores.claim(worktree, & &1)
      :ok = :sys.resume(stream)
      assert_refused(context, "t2")
      assert claimed.unplaced == [World.thread_id(context, "t2")]

      # It is over: nothing stands in the way once that can be read.
      stop_turn(context, "t2")
      assert {:ok, _} = rewind(context, "t1")
    end

    test "restores no files while a stream does not answer",
         %{context: context, worktree: worktree} do
      context = context |> rewindable("t1", worktree) |> working("t2", Path.dirname(worktree))
      stream = stream(context, "t2")
      upgrade([])
      assert_unplaced(context, stream, ~s("t2"))

      # Its folder is known by now, whether its turn still runs is not.
      assert_refused(context, "t2")
      assert_unplaced(context, stream, ~s("t2"))
    end

    test "restores no files while the turn watch does not answer",
         %{context: context, worktree: worktree} do
      context = context |> rewindable("t1", worktree) |> working("t2", Path.dirname(worktree))
      upgrade([])
      assert_unplaced(context, HalC2.Orchestration.TurnWatch, "which turns are running")
      assert_refused(context, "t2")
    end

    test "keeps no other turn waiting while a stream does not answer",
         %{context: context, worktree: worktree, root: root} do
      context = working(context, "t2", worktree)
      stream = stream(context, "t2")
      upgrade([])
      :ok = :sys.suspend(stream)
      hook = {__MODULE__, :asked, [self(), World.thread_id(context, "t2")]}
      Application.put_env(:hal_c2, :streams_hook, hook)
      on_exit(fn -> Application.delete_env(:hal_c2, :streams_hook) end)
      claim = Task.async(fn -> Restores.claim(worktree, & &1) end)
      assert_receive :asked, HalC2.Test.Wait.ms()
      :ok = Restores.await(root, {"other", "r"})
      still_asking = Task.yield(claim, 0) == nil
      :ok = :sys.resume(stream)
      assert still_asking, "the turn waited for the claim"
      Task.await(claim)
    end

    test "keeps a turn that began since over the one it reads",
         %{context: context, worktree: worktree, root: root} do
      context = working(context, "t2", worktree)
      id = World.thread_id(context, "t2")
      upgrade([])
      :ok = Restores.await(root, {id, "run-new"})
      assert Restores.claim(worktree, & &1.turns) == []
      assert [%{thread: ^id, run: "run-new"}] = Restores.claim(root, & &1.turns)
    end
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

  # The checkpoint has a file or a link where another thread's repository now stands: git
  # removed the repository, its `.git` included, to write that back.
  describe "a repository that stands where the checkpoint has" do
    test "a file is not restored over", %{context: context, worktree: worktree} do
      File.write!(Path.join(worktree, "nest"), "a file\n")
      assert_kept(context, worktree, "nest", "nest")
    end

    test "a file at a folder above it is not restored over",
         %{context: context, worktree: worktree} do
      File.write!(Path.join(worktree, "above"), "a file\n")
      assert_kept(context, worktree, "above", "above/in/nest")
    end

    test "a symlink is not restored over", %{context: context, worktree: worktree} do
      File.ln_s!("packages", Path.join(worktree, "nest"))
      assert_kept(context, worktree, "nest", "nest")
    end
  end

  # A folder walk ends by itself only once it has seen every file, however many: past a git's
  # limit the restore is refused, before anything is written.
  test "a look for repositories that takes too long refuses the restore",
       %{context: context, worktree: worktree} do
    File.write!(Path.join(worktree, "0way"), "a file\n")
    context = rewindable(context, "t1", worktree)
    File.rm!(Path.join(worktree, "0way"))
    File.mkdir_p!(Path.join(worktree, "0way/many"))
    File.write!(Path.join(worktree, "0way/many/file.txt"), "the user's\n")
    no_time_to_look()

    assert {:error, message} = rewind(context, "t1")
    assert message =~ "looking for git repositories in 0way took longer than 0 ms"
    assert message =~ "Move 0way out of the workspace and try again"
    assert File.read!(Path.join(worktree, "0way/many/file.txt")) == "the user's\n"
    assert File.exists?(Path.join(worktree, "run-2.txt"))
  end

  # Git takes the link away and nothing behind it, a repository there neither.
  test "a folder a link leads to is not looked through",
       %{context: context, worktree: worktree} do
    File.mkdir_p!(Path.join(worktree, "src"))
    File.write!(Path.join(worktree, "src/way"), "a file\n")
    context = rewindable(context, "t1", worktree)
    File.rm_rf!(Path.join(worktree, "src"))
    elsewhere = Path.join(context.mc.home, "elsewhere")
    File.mkdir_p!(Path.join(elsewhere, "way"))
    World.git!(Path.join(elsewhere, "way"), ~w(init -q))
    File.ln_s!(elsewhere, Path.join(worktree, "src"))

    assert {:ok, _} = rewind(context, "t1")
    assert File.read!(Path.join(worktree, "src/way")) == "a file\n"
    assert File.exists?(Path.join(elsewhere, "way/.git/HEAD"))
  end

  # The checkpoint has a bare repository as plain files, a fixture. The restore writes it, and
  # the undo took it for a repository to protect: the user's files stayed away.
  test "a rewind the provider fails puts back a file where the checkpoint has a bare repository",
       %{context: context, worktree: worktree, root: root} do
    {context, _bare} = failing_over_fixture(context, worktree, root)

    assert {:error, message} = rewind(context, "t1")
    assert message =~ "legacy history"
    refute message =~ "Your files may not all be back"
    assert File.read!(Path.join(worktree, "fixtures")) == "the user's\n"
    assert File.exists?(Path.join(worktree, "run-2.txt"))
  end

  # Told of git's own command alone, the user deleted with it the repository the undo had
  # just kept.
  test "a rewind that keeps a repository in its files' way says how to get them back",
       %{context: context, worktree: worktree, root: root} do
    {context, bare} = failing_over_fixture(context, worktree, root)
    since = Path.join(bare, "objects/since")
    # A commit made in the repository as soon as the rewind has written it.
    fake_git(context, """
    [ ! -d #{sh(Path.join(bare, "objects"))} ] || echo made > #{sh(since)}
    """)

    assert {:error, message} = rewind(context, "t1")
    assert message =~ "Your files may not all be back as they were."
    assert message =~ "restoring would delete the git repository in fixtures/bare.git, "
    assert message =~ "Move fixtures/bare.git out of the workspace first."
    refute message =~ "try again"
    [command, ref] = Regex.run(~r/`git restore --source=(\S+) -- \.` in /, message)
    [_, after_command] = String.split(message, command)
    assert after_command =~ "deletes a git repository standing where one of those files was"
    assert after_command =~ "Files the rewind added stay."
    assert File.read!(since) == "made\n"
    assert File.exists?(Path.join(bare, "HEAD"))
    assert git(worktree, ["show", "#{ref}:fixtures"]) == "the user's\n"
  end

  # Which files the checkpoint has is what a restore asks to keep the repositories inside the
  # checkout (`HalC2.Checkpoint.restorable/2`): with no answer, nothing is restored.
  test "is not restored when git cannot list the checkpoint's files",
       %{context: context, worktree: worktree} do
    context = rewindable(context, "t1", worktree)

    fake_git(context, """
    case "$*" in *"ls-tree -r -z "*)
      echo "fatal: unable to read tree" >&2
      exit 128;;
    esac
    """)

    assert {:error, message} = rewind(context, "t1")
    assert message =~ "unable to read tree"
    assert File.exists?(Path.join(worktree, "run-2.txt"))
  end

  # Cleaning up what came after the checkpoint removes a repository's folder that is not
  # named `.git`, and then every linked worktree of it.
  test "a worktree of a bare repository inside the checkout is not cleaned away",
       %{context: context, worktree: worktree, root: root} do
    context = rewindable(context, "t1", worktree)
    bare = Path.join(worktree, "bare.git")
    git(root, ["clone", "-q", "--bare", root, bare])
    git(bare, ~w(worktree add -q -b in-bare main))
    context = working(context, "t2", Path.join(bare, "main"))
    result = rewind(context, "t1")
    assert File.exists?(Path.join(bare, "main/.git"))
    assert File.exists?(Path.join(bare, "HEAD"))
    assert {:error, _} = result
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
      repository(lib)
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

    # Asked for from a folder inside the checkout, as a thread may work in one.
    test "is not one where the checkpoint has a file, whatever its name", %{outer: outer} do
      app = Path.join(outer, "packages/app")

      for {name, n} <- Enum.with_index(["a b", "a\nb", "a\tb", "þ", "[ab]*?", ":(top)c", "\"q\""]) do
        nest = Path.join([app, name, "nest"])
        File.write!(Path.join(app, name), "a file\n")
        commit(outer)
        File.rm!(Path.join(app, name))
        repository(nest)
        refute Checkpoint.separate?(app, nest), inspect(name)
        refute Checkpoint.separate?(outer, nest), inspect(name)

        # One beside it, which a glob would take for it.
        beside = Path.join(app, "a#{n}")
        repository(beside)
        assert Checkpoint.separate?(app, beside), inspect(name)
      end
    end

    # Git cleans such a folder away as it does any other.
    test "is not a worktree whose repository is gone", %{outer: outer, lib: lib} do
      File.rm_rf!(Path.join(lib, ".git"))
      File.write!(Path.join(lib, ".git"), "gitdir: #{outer}/gone/.git/worktrees/lib\n")
      refute Checkpoint.separate?(outer, lib)
    end

    test "is not one whose git folder lies elsewhere in the checkout", %{outer: outer} do
      nest = Path.join(outer, "nest")
      git(outer, ["init", "-q", "--separate-git-dir=" <> Path.join(outer, "git-folder"), nest])
      refute Checkpoint.separate?(outer, nest)
    end

    test "is a worktree of a repository beside it, unless the checkpoint has a file there",
         %{outer: outer, lib: lib} do
      beside = Path.join(outer, "beside")
      git(lib, ["worktree", "add", "-q", "-b", "beside", beside])
      assert Checkpoint.separate?(outer, beside)

      moved = Path.join(outer, "moved")
      File.write!(moved, "a file\n")
      git(outer, ~w(add moved))
      git(outer, ~w(-c user.name=t -c user.email=t@t commit -q -m moved))
      File.rm!(moved)
      File.rename!(lib, moved)
      git(moved, ["worktree", "repair", beside])
      refute Checkpoint.separate?(outer, beside)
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

  # `entry`, in the checkpoint, makes way for a repository at `nest`, where another
  # thread's turn works.
  defp assert_kept(context, worktree, entry, nest) do
    context = rewindable(context, "t1", worktree)
    nest = Path.join(worktree, nest)
    File.rm!(Path.join(worktree, entry))
    repository(nest)
    context = working(context, "t2", nest)
    result = rewind(context, "t1")
    assert File.exists?(Path.join(nest, ".git")), "the repository is gone"
    assert {:error, message} = result
    assert message =~ ~s("t2")
  end

  defp repository(path) do
    File.mkdir_p!(path)
    git(path, ~w(init -q -b main))
    File.write!(Path.join(path, "file.txt"), "a file\n")
    commit(path)
  end

  # The registry as the version before had it, upgraded while `others` are suspended by
  # the same upgrade.
  defp upgrade(others) do
    :sys.replace_state(Restores, &%{holds: &1.holds, waiters: []})
    for pid <- [Restores | others], do: :ok = :sys.suspend(pid)
    :ok = :sys.change_code(Restores, Restores, "1", [])
    for pid <- [Restores | others], do: :ok = :sys.resume(pid)
  end

  # `:streams_hook`: tells `test` that the stream `id` is being asked.
  def asked(test, id, :ensured, id), do: send(test, :asked)
  def asked(_test, _id, _stage, _stream), do: :ok

  # A rewind of "t1" while `process` does not answer is refused saying `reason`, and
  # changes nothing.
  defp assert_unplaced(context, process, reason) do
    :ok = :sys.suspend(process)
    # The rewind has to come back while the process is still suspended.
    result = Task.async(fn -> rewind(context, "t1") end) |> Task.yield(20_000)
    :ok = :sys.resume(process)
    assert {:ok, {:error, message}} = result
    assert message =~ reason
    assert message =~ "try again"
    assert File.exists?(Path.join(World.thread(context, "t1")["worktreePath"], "run-2.txt"))
  end

  defp stream(context, name) do
    [{pid, _}] = Registry.lookup(HalC2.Streams.Registry, World.thread_id(context, name))
    pid
  end

  # Past its time a look for repositories refuses the first folder it is to go through.
  defp no_time_to_look do
    Application.put_env(:hal_c2, :checkpoint_look_timeout_ms, 0)
    on_exit(fn -> Application.delete_env(:hal_c2, :checkpoint_look_timeout_ms) end)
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

  # A thread whose checkpoint has a bare repository as plain files where the user now has a
  # file, and whose provider refuses to rewind.
  defp failing_over_fixture(context, worktree, root) do
    # Codex refuses to rewind a thread of its older versions.
    before = Application.fetch_env!(:hal_c2, :codex_command)
    refusing = ~w(env FAKE_CODEX_LEGACY=1 FAKE_CODEX_NO_ROLLBACK=1) ++ before
    Application.put_env(:hal_c2, :codex_command, refusing)
    on_exit(fn -> Application.put_env(:hal_c2, :codex_command, before) end)
    bare = Path.join(worktree, "fixtures/bare.git")
    git(root, ["clone", "-q", "--bare", root, bare])
    # A ref in a file of its own, so that the checkpoint has the folder `refs`.
    git(bare, ~w(--git-dir=. update-ref refs/heads/own HEAD))
    context = rewindable(context, "t1", worktree)
    File.rm_rf!(Path.join(worktree, "fixtures"))
    File.write!(Path.join(worktree, "fixtures"), "the user's\n")
    {context, bare}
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
