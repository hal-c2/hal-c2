defmodule HalC2.FolderWithSpacesTest do
  @moduledoc """
  A folder whose name begins or ends in a space, with the one of the trimmed name beside
  it (hal-c2#3971): everything done in the first is done there, and the second is neither
  read nor written.
  """
  use ExUnit.Case, async: false

  alias HalC2.{Checkpoint, Git, Projects, Review, Vcs}
  alias HalC2.Vcs.{CheckoutLock, Fetches}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = Application.fetch_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, Path.join(dir, "home"))

    on_exit(fn ->
      case previous do
        {:ok, home} -> Application.put_env(:hal_c2, :home, home)
        :error -> Application.delete_env(:hal_c2, :home)
      end
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    :ok = HalC2.Shell.subscribe(self())

    code = Path.join(dir, "code")
    %{code: code, notes: Path.join(code, "notes "), other: Path.join(code, "notes")}
  end

  test "a path git prints loses the newline git ends it with, and nothing else" do
    assert Git.path("/code/notes\n") == "/code/notes"
    assert Git.path("/code/notes \n") == "/code/notes "
    assert Git.path(" notes\t\n") == " notes\t"
    assert Git.path("/code/notes ") == "/code/notes "
  end

  describe "git in a folder whose name ends in a space" do
    setup %{notes: notes, other: other} do
      for {folder, text} <- [{notes, "ours\n"}, {other, "theirs\n"}] do
        File.mkdir_p!(folder)
        git!(folder, ~w(init -q -b main))
        git!(folder, ~w(config user.name t))
        git!(folder, ~w(config user.email t@example.com))
        File.write!(Path.join(folder, "a.txt"), text)
        git!(folder, ~w(add a.txt))
        git!(folder, ~w(commit -q -m first))
      end

      %{before: tree(other)}
    end

    test "its changes and its files' contents are its own", ctx do
      assert {:ok, _} = create("ours", ctx.notes)
      File.write!(Path.join(ctx.notes, "a.txt"), "ours\nmore\n")
      File.write!(Path.join(ctx.notes, "new.txt"), "fresh\n")

      assert {:ok, %{"sources" => [dirty | _]}} = Review.diff_preview(%{"cwd" => ctx.notes})
      assert Enum.map(dirty["files"], & &1["path"]) == ["a.txt", "new.txt"]
      assert dirty["diff"] =~ "+more"

      assert {:ok, %{"oldContents" => "ours\n", "newContents" => "ours\nmore\n"}} =
               Review.file_contents(%{
                 "cwd" => ctx.notes,
                 "sourceKind" => "working-tree",
                 "changeType" => "change",
                 "baseRef" => "HEAD",
                 "headRef" => nil,
                 "oldPath" => "a.txt",
                 "newPath" => "a.txt"
               })

      assert tree(ctx.other) == ctx.before
    end

    test "its branches name it as their checkout, and a worktree is made of it", ctx do
      assert {:ok, %{"refs" => [%{"name" => "main", "current" => true, "worktreePath" => path}]}} =
               Vcs.list_refs(%{"cwd" => ctx.notes})

      assert path == ctx.notes

      File.write!(Path.join(ctx.notes, "a.txt"), "changed\n")
      assert %{"isRepo" => true, "hasWorkingTreeChanges" => true} = Vcs.local_status(ctx.notes)
      assert %{"hasWorkingTreeChanges" => false} = Vcs.local_status(ctx.other)

      assert {:ok, %{"worktree" => %{"path" => worktree}}} =
               Vcs.create_worktree(%{
                 "cwd" => ctx.notes,
                 "refName" => "main",
                 "newRefName" => "feature"
               })

      assert File.read!(Path.join(worktree, "a.txt")) == "ours\n"
      assert git!(ctx.other, ~w(branch --list feature)) == ""
      assert tree(ctx.other) == ctx.before
    end

    test "its turns are captured and restored in it", ctx do
      scope = Checkpoint.scope_id("t")
      assert :ok = Checkpoint.baseline(ctx.notes, scope, 0)
      File.write!(Path.join(ctx.notes, "a.txt"), "ours\nturn\n")

      assert %{"status" => "ready", "files" => [%{"path" => "a.txt", "additions" => 1}]} =
               Checkpoint.capture_run(ctx.notes, scope, 1, "run-1", "node-1", "t", nil)

      assert :ok = Checkpoint.restore(ctx.notes, Checkpoint.ref(scope, 0))
      assert File.read!(Path.join(ctx.notes, "a.txt")) == "ours\n"
      assert git!(ctx.other, ~w(for-each-ref refs/hal-c2)) == ""
      assert tree(ctx.other) == ctx.before
    end

    test "it is locked apart from its neighbour", ctx do
      assert CheckoutLock.key(ctx.notes) == ctx.notes
      assert CheckoutLock.key(ctx.other) == ctx.other
    end

    # Git's own directory can be kept anywhere, under such a name too.
    test "a repository kept in a folder of such a name is fetched apart from its neighbour",
         ctx do
      for {checkout, store} <- [{"one", "store "}, {"two", "store"}] do
        store = Path.join(ctx.code, store)
        checkout = Path.join(ctx.code, checkout)
        git!(ctx.code, ["init", "-q", "--separate-git-dir", store, checkout])
        assert Fetches.key(checkout, "origin") == {store, "origin"}
      end
    end

    test "a project in it is named after its own repository", ctx do
      git!(ctx.notes, ~w(remote add origin https://example.com/acme/ours.git))
      git!(ctx.other, ~w(remote add origin https://example.com/acme/theirs.git))
      assert {:ok, %{"workspaceRoot" => root}} = create("ours", ctx.notes)
      assert root == ctx.notes

      identity = Projects.repository_identity(ctx.notes)
      assert identity["rootPath"] == ctx.notes
      assert identity["canonicalKey"] =~ "ours"
    end
  end

  describe "a folder a user typed" do
    test "is the one written when it is there, its neighbour's name or not", ctx do
      for folder <- [ctx.notes, ctx.other, Path.join(ctx.code, " draft")],
          do: File.mkdir_p!(folder)

      File.mkdir_p!(Path.join(ctx.code, "draft"))

      for {id, name} <- [{"a", "notes "}, {"b", "notes"}, {"c", " draft"}, {"d", "draft"}] do
        root = Path.join(ctx.code, name)
        title = String.trim(name)
        assert {:ok, %{"workspaceRoot" => ^root, "title" => ^title}} = create(id, root)
      end
    end

    test "loses the spaces and newlines around it only when there is no such folder", ctx do
      File.mkdir_p!(ctx.other)
      other = ctx.other

      for text <- [other <> " ", " " <> other, other <> "\n", "\t#{other} \r\n", other <> "/ "],
          do: assert(Projects.typed_folder(text) == other)

      assert {:ok, %{"workspaceRoot" => ^other}} = create("p", other <> " \n")
    end

    test "with a stray space finds the project already there", ctx do
      File.mkdir_p!(ctx.other)
      assert {:ok, _} = create("p", ctx.other)

      assert {:error, %{"_tag" => "WorkspaceInUse", "projectId" => "p"}} =
               Projects.mutate_for_client(creation("again", ctx.other <> " "))
    end

    test "is made without the spaces when neither is there", ctx do
      assert {:ok, %{"workspaceRoot" => root}} =
               Projects.mutate(
                 Map.put(creation("p", ctx.notes), "createWorkspaceRootIfMissing", true)
               )

      assert root == ctx.other
      refute File.exists?(ctx.notes)
    end

    test "is refused when it is blank, and when its name is", ctx do
      assert {:error, "a workspace folder is required"} = create("p", "")
      assert {:error, blank} = create("p", "   ")
      assert blank =~ "is not an absolute path"

      File.mkdir_p!(Path.join(ctx.code, "  "))
      nameless = "A folder named only with spaces cannot be a project."
      assert {:error, ^nameless} = create("p", Path.join(ctx.code, "  "))

      File.mkdir_p!(ctx.other)
      assert {:ok, _} = create("p", ctx.other)
      assert {:error, ^nameless} = move("p", Path.join(ctx.code, "  "))
      assert root("p") == ctx.other
    end

    test "is a project's new folder by the same rule", ctx do
      for folder <- [ctx.notes, ctx.other], do: File.mkdir_p!(folder)
      assert {:ok, _} = create("p", ctx.other)

      notes = ctx.notes
      assert {:ok, %{"workspaceRoot" => ^notes}} = move("p", notes)

      # Its folder is gone: saving it again must not move it to the neighbour.
      File.rm_rf!(notes)
      assert {:ok, %{"workspaceRoot" => ^notes}} = move("p", notes)
    end

    # What is imported was read from another install, not typed.
    test "is not guessed at for an import", ctx do
      File.mkdir_p!(ctx.other)
      result = Projects.mutate(creation("p", ctx.notes), imported: true)
      refute match?({:ok, %{"workspaceRoot" => root}} when root == ctx.other, result)
    end
  end

  test "browsing offers the folders of the name typed, else of the trimmed one", ctx do
    for name <- ["notes ", "notes", "   "], do: File.mkdir_p!(Path.join(ctx.code, name))
    File.mkdir_p!(Path.join(ctx.notes, "ours"))
    File.mkdir_p!(Path.join(ctx.other, "theirs"))
    File.mkdir_p!(Path.join(ctx.code, "shop/web"))

    # A folder named only with spaces cannot be a project.
    assert browse(ctx.code <> "/") == ["notes", "notes ", "shop"]
    assert browse(ctx.notes) == ["notes "]
    assert browse(ctx.notes <> "/") == ["ours"]
    assert browse(ctx.other <> "/") == ["theirs"]
    assert browse(Path.join(ctx.code, "sho ")) == ["shop"]
    assert browse(" " <> Path.join(ctx.code, "shop") <> "/\n") == ["web"]
  end

  defp browse(partial) do
    assert {:ok, %{"entries" => entries}} = Projects.browse(%{"partialPath" => partial})
    Enum.map(entries, & &1["name"])
  end

  defp creation(id, root),
    do: %{"type" => "project.create", "projectId" => id, "workspaceRoot" => root}

  defp create(id, root) do
    result = Projects.mutate(creation(id, root))
    # The folder's owner is read from the sidebar's rows.
    with {:ok, _} <- result,
         do: assert_receive({:hal_c2_shell, {:rows, _, [{^id, _}]}}, HalC2.Test.Wait.ms())

    result
  end

  defp move(id, root),
    do: Projects.mutate(%{"type" => "project.update", "projectId" => id, "workspaceRoot" => root})

  defp root(id) do
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
    HalC2.StreamState.get(state, "project")[id]["workspaceRoot"]
  end

  # Every file under `folder` with its contents, its repository's included.
  defp tree(folder) do
    for path <- Path.wildcard(Path.join(folder, "**"), match_dot: true),
        File.regular?(path),
        into: %{},
        do: {path, File.read!(path)}
  end

  defp git!(cwd, args) do
    {out, 0} =
      System.cmd("git", args,
        cd: cwd,
        stderr_to_stdout: true,
        env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
      )

    out
  end
end
