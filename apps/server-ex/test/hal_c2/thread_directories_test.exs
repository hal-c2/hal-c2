defmodule HalC2.ThreadDirectoriesTest do
  @moduledoc """
  What `HalC2.ThreadDirectories` keeps and what its sweep deletes, on directories each
  test makes under the system's temporary folder: the MC's home is inside the checkout,
  and nothing in a HAL-C2 folder may be registered.
  """
  use ExUnit.Case, async: false

  alias HalC2.Mcp.Tools.Directories, as: Tools
  alias HalC2.ThreadDirectories, as: Directories

  @moduletag :tmp_dir

  setup %{tmp_dir: home} do
    HalC2.Test.Env.put_app(:home, home)
    HalC2.Test.Env.put_app(:thread_directories_mounts, [])

    start_supervised!({HalC2.Store, path: Path.join(home, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Settings)
    start_supervised!(HalC2.WorkspaceLease)

    {:ok, tmp} = HalC2.Paths.real(System.tmp_dir!())
    outside = Path.join(tmp, "hal-c2-directories-#{System.unique_integer([:positive])}")
    File.mkdir!(outside)

    on_exit(fn ->
      System.cmd("chmod", ["-R", "u+rwx", outside], stderr_to_stdout: true)
      File.rm_rf!(outside)
    end)

    thread("t", %{"pullRequests" => [link(1, "merged")]})
    rule(true)
    %{outside: outside, dir: registered(outside, "target")}
  end

  test "a finished thread's directory is deleted, read-only folders and all", %{dir: dir} do
    write(dir, "deps/pkg/a.o")
    File.chmod!(Path.join(dir, "deps/pkg"), 0o500)

    assert {bytes, nil} = judge(dir)
    assert bytes >= 4
    Directories.sweep()
    assert File.lstat(dir) == {:error, :enoent}
    assert Directories.all() == []
  end

  test "a file linked into many places takes its bytes once", %{outside: outside} do
    dir = registered(outside, "linked")
    write(dir, "a.o", String.duplicate("x", 5_000))
    {before, _} = judge(dir)
    File.ln!(Path.join(dir, "a.o"), Path.join(dir, "b.o"))
    assert {^before, nil} = judge(dir)
  end

  test "a drive mounted in it keeps it", %{dir: dir} do
    mounted = Path.join(dir, "disk")
    write(mounted, "photo.jpg")
    Application.put_env(:hal_c2, :thread_directories_mounts, [mounted])
    assert_kept(dir, "another drive is mounted in it")
    assert File.exists?(Path.join(mounted, "photo.jpg"))
  end

  test "a folder that cannot be read keeps it", %{dir: dir} do
    write(dir, "locked/a")
    File.chmod!(Path.join(dir, "locked"), 0o000)
    assert_kept(dir, "part of it cannot be read")
  end

  test "one too big to look through in time stays", %{dir: dir} do
    [record] = Directories.all()
    late = System.monotonic_time(:millisecond)
    assert {nil, "it is too big to look through in time"} = Directories.judge(record, late)
    assert File.dir?(dir)
  end

  test "a HAL-C2 home put in it keeps it", %{dir: dir} do
    write(dir, "app/" <> HalC2.HomeMarker.name())
    assert_kept(dir, "it holds a folder of HAL-C2")
  end

  describe "git work in it" do
    test "a checkout whose commits are all on its remote does not keep it", context do
      clone(context, Path.join(context.dir, "clone"))
      Directories.sweep()
      refute File.exists?(context.dir)
    end

    test "a change git was told to overlook keeps it", %{dir: dir} = context do
      clone = clone(context, Path.join(dir, "clone"))
      git(clone, ~w(update-index --assume-unchanged a.txt))
      File.write!(Path.join(clone, "a.txt"), "local\n")
      assert_kept(dir, "a git checkout in it has changes")
    end

    test "a stash keeps it", %{dir: dir} = context do
      clone = clone(context, Path.join(dir, "clone"))
      File.write!(Path.join(clone, "a.txt"), "local\n")
      git(clone, ~w(-c user.name=t -c user.email=t@t stash))
      assert_kept(dir, "a git checkout in it has unpushed commits")
    end

    test "a bare repository with commits of its own keeps it", %{dir: dir, outside: outside} do
      source = repository(Path.join(outside, "source"))
      git(outside, ["clone", "-q", "--bare", source, Path.join(dir, "mirror.git")])
      assert_kept(dir, "a git checkout in it has unpushed commits")
    end

    test "a repository whose worktree is elsewhere keeps it", %{dir: dir} = context do
      clone = clone(context, Path.join(dir, "clone"))
      git(clone, ["worktree", "add", "-q", "-b", "wt", Path.join(context.outside, "wt")])
      assert_kept(dir, "a git repository in it has worktrees elsewhere")
    end

    test "a broken checkout keeps it", %{dir: dir} do
      write(dir, "broken/.git", "gitdir: /nowhere/at/all\n")
      assert_kept(dir, "a git checkout in it could not be inspected")
    end

    test "in a checkout, only what git ignores there goes", %{outside: outside} do
      repo = repository(Path.join(outside, "code"))
      File.write!(Path.join(repo, ".gitignore"), "target/\n")
      ignored = registered(repo, "target")
      new = registered(repo, "notes")
      assert {_, nil} = judge(ignored)
      assert_kept(new, "it holds files of the git checkout around it")
      refute File.exists?(ignored)
    end
  end

  describe "the thread's work" do
    test "a subagent's pull requests are read where they went", %{outside: outside} do
      handed = %{link(7, "open") | "source" => "stack-dismissed"}
      thread("parent", %{"pullRequests" => [link(7, "open")]})
      lineage = %{"relationshipToParent" => "subagent", "parentThreadId" => "parent"}
      thread("child", %{"pullRequests" => [handed], "lineage" => lineage})
      dir = registered(outside, "childs", "child")
      assert_kept(dir, "a linked pull request is not merged or closed")

      thread("parent", %{"pullRequests" => [link(7, "merged"), link(8, "open")]})
      Directories.sweep()
      refute File.exists?(dir)
    end

    test "links that cannot be read keep it", %{dir: dir} do
      thread("t", %{"pullRequests" => ["garbled"]})
      assert_kept(dir, "the thread's pull requests cannot be read")
    end

    test "a subagent's subagent and a side chat at work keep it", %{dir: dir} do
      line = &%{"lineage" => Map.put(&2, "parentThreadId", &1)}
      thread("sub", line.("t", %{"relationshipToParent" => "subagent"}))
      thread("subsub", line.("sub", %{"relationshipToParent" => "subagent"}))
      run("subsub", "running")
      assert_kept(dir, "the thread still has work")
      run("subsub", "completed")
      thread("side", line.("t", %{"sideChat" => true}))
      run("side", "queued")
      assert_kept(dir, "the thread still has work")
      run("side", "cancelled")
      assert {_, nil} = judge(dir)
    end

    test "a thread this MC does not have keeps it", %{outside: outside} do
      assert_kept(registered(outside, "other", "gone"), "its thread is not on this machine")
    end

    test "that starts while the directory is looked through keeps it", %{dir: dir} do
      judged([dir], fn -> run("t", "running") end)
      Directories.sweep()
      assert File.dir?(dir)
    end
  end

  describe "a registration" do
    test "whose directory is gone is forgotten, one on an absent drive is not", %{dir: dir} do
      File.rm_rf!(dir)
      [{key, json}] = Enum.to_list(HalC2.Store.metas(HalC2.Store.path(), "thread_directory:"))
      elsewhere = json |> JSON.decode!() |> Map.put("device", -1) |> JSON.encode!()
      HalC2.Store.put_meta(key, elsewhere)
      Directories.sweep()
      assert [record] = Directories.all()
      assert judge(record) == {0, "there is no directory there now"}

      HalC2.Store.put_meta(key, json)
      Directories.sweep()
      assert Directories.all() == []
    end

    test "taken back while the sweep is at another directory is not deleted", context do
      %{dir: dir, outside: outside} = context
      later = registered(outside, "x-later")
      judged([dir], fn -> {:ok, _} = Directories.unregister("t", later) end)
      Directories.sweep()
      refute File.exists?(dir)
      assert File.dir?(later)
    end

    test "stays when the user turns the rule off while it is looked through", %{dir: dir} do
      judged([dir], fn -> rule(false) end)
      Directories.sweep()
      assert File.dir?(dir)
    end

    test "is not taken back by another thread", %{dir: dir} do
      thread("u")
      assert {:error, "this thread has not registered it"} = Directories.unregister("u", dir)
      assert [%{thread_id: "t"}] = Directories.all()
    end

    test "stays registered when the store takes no write", %{dir: dir} do
      query_only = fn on ->
        :sys.replace_state(HalC2.Store, fn state ->
          :ok = Exqlite.Sqlite3.execute(state.db, "PRAGMA query_only = #{on}")
          state
        end)
      end

      query_only.("ON")
      assert {:error, "it could not be saved"} = Directories.unregister("t", dir)
      query_only.("OFF")
      assert [%{path: ^dir}] = Directories.all()
      assert {:ok, ^dir} = Directories.unregister("t", dir)
    end

    test "can be taken back once a link is in its place", %{dir: dir, outside: outside} do
      File.rename!(dir, Path.join(outside, "moved"))
      File.ln_s!(Path.join(outside, "moved"), dir)
      assert {:ok, ^dir} = Directories.unregister("t", dir)
      assert Directories.all() == []
    end

    test "is refused in the thread's own folders and over its worktree", %{outside: outside} do
      worktree = Path.join(outside, "trees/v")
      File.mkdir_p!(Path.join(worktree, "target"))
      thread("v", %{"worktreePath" => worktree})
      mine = "it is already one of the thread's directories"
      assert {:error, ^mine} = Directories.register("v", Path.join(worktree, "target"))
      over = "it holds the thread's own worktree"
      assert {:error, ^over} = Directories.register("v", Path.dirname(worktree))
    end

    test "is refused inside a git repository's own files", %{outside: outside} do
      repo = repository(Path.join(outside, "code"))

      assert {:error, "it is part of a git repository"} =
               Directories.register("t", repo <> "/.git")

      assert {:error, "it is part of a git repository"} =
               Directories.register("t", repo <> "/.git/objects")
    end

    test "holds nothing from another thread once its own is deleted", %{dir: dir} do
      thread("u")
      overlap = "it overlaps a directory of another thread"
      assert {:error, ^overlap} = Directories.register("u", dir)
      thread("t", %{"deletedAt" => "2026-01-01T00:00:00.000Z"})
      assert {:ok, ^dir} = Directories.register("u", dir)
      assert [%{thread_id: "u"}] = Directories.all()
    end
  end

  describe "the tools" do
    test "register for a full-access agent at work only, and not one in a sandbox", context do
      File.mkdir_p!(path = Path.join(context.outside, "mine"))
      thread("u", %{"runtimeMode" => "full-access", "interactionMode" => "default"})
      register = &Tools.run("hal_c2_directory_register", %{"path" => path}, caller("u", &1))

      assert {:error, "parent_not_active", _} = register.(%{})
      run("u", "running")
      assert {:error, "capability_denied", _} = register.(%{"runtimeMode" => "auto"})
      assert {:error, "capability_denied", _} = register.(%{"plugin" => %{"sandboxed" => true}})
      assert length(Directories.all()) == 1
      assert {:ok, %{"path" => ^path}} = register.(%{})
    end

    test "tell whose a folder in a known directory is", %{dir: dir, outside: outside} do
      worktree = Path.join(outside, "tree")
      write(worktree, "src/a")
      write(dir, "deps/a")
      thread("u", %{"worktreePath" => worktree})
      temporary = Path.join(HalC2.Scratch.thread_dir("u"), "build")
      asked = [Path.join(dir, "deps"), Path.join(worktree, "src"), temporary, outside]

      assert {:ok, %{"directories" => [registered, tree, scratch, unknown]}} =
               Tools.run("hal_c2_directory_list", %{"paths" => asked}, caller("t"))

      assert %{"kind" => "registered", "threadId" => "t", "path" => ^dir} = registered
      assert %{"kind" => "worktree", "threadId" => "u", "path" => ^worktree} = tree
      assert %{"kind" => "temporary", "threadId" => "u"} = scratch
      assert %{"kind" => "unknown", "path" => ^outside, "willGo" => false} = unknown
    end

    test "list what every thread registered, one deleted since too", %{dir: dir} do
      thread("t", %{"deletedAt" => "2026-01-01T00:00:00.000Z"})
      thread("u")

      assert {:ok, %{"directories" => [%{"path" => ^dir, "threadId" => "t"}]}} =
               Tools.run("hal_c2_directory_list", %{"allThreads" => true}, caller("u"))
    end

    test "name no thread of another project to an agent kept to its own", context do
      %{dir: dir, outside: outside} = context
      worktree = Path.join(outside, "tree")
      write(worktree, "src/a")
      thread("t", %{"projectId" => "theirs", "worktreePath" => worktree})
      thread("mine", %{"projectId" => "own"})
      thread("kept", %{"projectId" => "own", "plugin" => %{"sandboxed" => true}})
      lineage = %{"relationshipToParent" => "subagent", "parentThreadId" => "kept"}
      thread("worker", %{"projectId" => "own", "lineage" => lineage})
      mine = registered(outside, "mine", "mine")
      thread("gone", %{"projectId" => "theirs", "deletedAt" => "2026-01-01T00:00:00.000Z"})
      gone = registered(outside, "gone", "gone")
      folders = [Path.join(dir, "deps"), Path.join(worktree, "src")]

      list = fn id, args ->
        with {:ok, %{"directories" => listed}} <-
               Tools.run("hal_c2_directory_list", args, caller(id)),
             do: listed
      end

      for id <- ["kept", "worker"] do
        assert [%{"path" => ^mine, "threadId" => "mine"}] = list.(id, %{"allThreads" => true})
        assert {:error, "thread_not_found", _} = list.(id, %{"threadId" => "t"})
        assert [registered, tree] = list.(id, %{"paths" => folders})

        assert %{"kind" => "registered", "heldBy" => "a thread of another project" <> _} =
                 registered

        assert %{"kind" => "worktree", "heldBy" => "a thread of another project" <> _} = tree
        # What was asked, and nothing of whose it is or how that stands.
        assert Enum.map([registered, tree], & &1["path"]) == folders
        for entry <- [registered, tree], do: refute(entry["threadId"] || entry["willGo"])
      end

      everyone = list.("mine", %{"allThreads" => true})
      assert Enum.sort(Enum.map(everyone, & &1["path"])) == Enum.sort([dir, mine, gone])
      assert [%{"threadId" => "t"}, %{"threadId" => "t"}] = list.("mine", %{"paths" => folders})
    end
  end

  # --- helpers ---------------------------------------------------------------------------

  defp judge(dir) when is_binary(dir),
    do: Directories.all() |> Enum.find(&(&1.path == dir)) |> judge()

  defp judge(record),
    do: Directories.judge(record, System.monotonic_time(:millisecond) + 60_000)

  # The list says so, and the sweep does so.
  defp assert_kept(dir, reason) do
    assert {_, ^reason} = judge(dir)
    Directories.sweep()
    assert File.dir?(dir)
    assert Enum.any?(Directories.all(), &(&1.path == dir))
  end

  # Runs `change` in the sweep, between its look through one of `dirs` and the delete.
  defp judged(dirs, change) do
    id = {__MODULE__, make_ref()}
    event = [:hal_c2, :thread_directories, :judged]

    :ok =
      :telemetry.attach(
        id,
        event,
        fn _, _, %{path: path}, _ -> path in dirs && change.() end,
        nil
      )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp rule(on) do
    {settings, version} = HalC2.Settings.get()
    storage = Map.put(settings["storageCleanup"] || %{}, "threadDirectoriesOnMerge", on)
    {:ok, _} = HalC2.Settings.put(Map.put(settings, "storageCleanup", storage), version)
  end

  defp thread(id, fields \\ %{}), do: commit(id, "thread", id, Map.put(fields, "id", id))
  defp run(id, status), do: commit(id, "run", "r-#{id}", %{"id" => "r-#{id}", "status" => status})

  # The flushed row is the receipt that the sidebar has it.
  defp commit(id, kind, entity, fields) do
    {:ok, _} = HalC2.Streams.commit(id, :thread, [{kind, entity, %{"s" => fields}}])
    :ok = HalC2.Streams.flush_shell(id)
    :ok = GenServer.call(HalC2.Shell, :sync)
  end

  defp caller(id, fields \\ %{}) do
    {"thread", row} = HalC2.Shell.row(node(), id)
    %{row: row |> Map.put("id", id) |> Map.merge(fields), instance: "codex"}
  end

  defp link(number, state) do
    %{
      "host" => "github.com",
      "repository" => "acme/api",
      "number" => number,
      "source" => "manual",
      "snapshot" => %{"state" => state}
    }
  end

  defp registered(parent, name, thread \\ "t") do
    dir = Path.join(parent, name)
    write(dir, "a.o")
    assert {:ok, ^dir} = Directories.register(thread, dir)
    dir
  end

  defp write(dir, name, content \\ "a.o\n") do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp repository(dir) do
    write(dir, "a.txt")
    git(dir, ~w(init -q -b main))
    git(dir, ~w(add .))
    git(dir, ~w(-c user.name=t -c user.email=t@t commit -q -m first))
    dir
  end

  defp clone(context, dir) do
    source = repository(Path.join(context.outside, "source"))
    git(context.outside, ["clone", "-q", source, dir])
    dir
  end

  defp git(cwd, args) do
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
    {_, 0} = System.cmd("git", args, cd: cwd, env: env, stderr_to_stdout: true)
  end
end
